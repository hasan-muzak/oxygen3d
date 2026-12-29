package render

import "../gpu"
import "../heightmap"
import "../planet"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"

// A height map file and where to put it.
Map_File :: struct {
	path:      string,
	placement: planet.Placement,
	layers:    [planet.Layer]string, // files, see planet.Layer; empty for none
	falls:     []Map_Fall,
}

// A waterfall on a map: its edge from 0 to 1 east and south, the way it falls,
// and its size in metres.
Map_Fall :: struct {
	x, y, east, south, width, top, bottom: f64,
}

// Height maps in memory that the CPU and the GPU share. Outlives the renderer,
// so switching features does not read the files again.
Maps :: struct {
	list:   [dynamic; planet.MAX_MAPS]planet.Height_Map,
	values: gpu.Buffer,
	falls:  [dynamic]Waterfall,
}

// Reads the description of a world: how large and high it is, and the files that
// lie next to it. See worlds/convert.py. Lives in the temporary allocator.
load_world :: proc(path: string, center: [3]f64) -> (file: Map_File, problem: string) {
	World :: struct {
		size, low, high:            f64,
		height, level, cover, water: string,
		falls:                       []Map_Fall,
	}
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return {}, fmt.tprintf("cannot read %s (%v)", path, err)
	w: World
	if wrong := json.unmarshal(text, &w, allocator = context.temp_allocator); wrong != nil {
		return {}, fmt.tprintf("%s: %v", path, wrong)
	}
	if w.height == "" do return {}, fmt.tprintf("%s names no height map", path)
	beside :: proc(path, name: string) -> string {
		if name == "" do return ""
		joined, _ := filepath.join({filepath.dir(path), name}, context.temp_allocator)
		return joined
	}
	return {
		path = beside(path, w.height),
		placement = {center = center, size = w.size, low = w.low, high = w.high, fade = 0.05, detail = 1},
		layers = {.Level = beside(path, w.level), .Cover = beside(path, w.cover), .Flow = beside(path, w.water)},
		falls = w.falls,
	}, ""
}

// `problem` is empty on success and lives in the temporary allocator.
load_maps :: proc(files: []Map_File) -> (maps: Maps, problem: string) {
	if len(files) > planet.MAX_MAPS do return {}, fmt.tprintf("at most %d height maps fit", planet.MAX_MAPS)
	images := make([]heightmap.Image, len(files))
	levels := make([]heightmap.Image, len(files))
	bytes := make([][2][]byte, len(files)) // cover and flow
	defer {
		for &image in images do heightmap.destroy(&image)
		for &image in levels do heightmap.destroy(&image)
		for pair in bytes do for b in pair do delete(b)
		delete(images)
		delete(levels)
		delete(bytes)
	}
	words := 0
	for file, i in files {
		images[i], problem = heightmap.load(file.path)
		if problem != "" do return {}, problem
		image := images[i]
		bits := image.whole != nil ? 16 : 32
		m, wrong := planet.place_map(EARTH_RADIUS, file.placement, image.width, image.height, bits, words)
		if wrong != "" do return {}, fmt.tprintf("%s: %s", file.path, wrong)
		if image.real != nil {
			// Real numbers need not stay between 0 and 1.
			low, high, _ := slice.min_max(image.real)
			a, b := m.scale.x + low * m.scale.y, m.scale.x + high * m.scale.y
			if max(a, b) > planet.MAX_HEIGHT || min(a, b) < -11_000 {
				return {}, fmt.tprintf("%s: reaches from %.0f m to %.0f m; its values run from %g to %g", file.path, min(a, b), max(a, b), low, high)
			}
		}
		size, _ := planet.map_words(image.width, image.height, bits)
		words += size
		if name := file.layers[.Level]; name != "" {
			levels[i], problem = heightmap.load(name)
			if problem != "" do return {}, problem
			if levels[i].width != image.width || levels[i].height != image.height || (levels[i].whole == nil) != (image.whole == nil) {
				return {}, fmt.tprintf("%s must have the size and the type of %s", name, file.path)
			}
			m.layers.x = i32(words)
			words += size
		}
		for layer, k in ([2]planet.Layer{.Cover, .Flow}) {
			name := file.layers[layer]
			if name == "" do continue
			err: os.Error
			bytes[i][k], err = os.read_entire_file(name, context.allocator)
			if err != nil do return {}, fmt.tprintf("cannot read %s (%v)", name, err)
			w, h := image.width / 2, image.height / 2
			if len(bytes[i][k]) != w * h * 4 do return {}, fmt.tprintf("%s must hold %d x %d values of 4 bytes", name, w, h)
			m.layers[1 + k] = i32(words)
			size, _ = planet.map_words(w, h, 8)
			words += size
		}
		append(&maps.list, m)
		for f in file.falls do append(&maps.falls, place_fall(m, f))
		if words > int(max(i32)) do return {}, "the height maps are too large together"
	}
	if len(files) == 0 do return
	maps.values = gpu.create_buffer("height maps", words * 4, true)
	values := map_values(&maps)
	for m, i in maps.list {
		put :: proc(target: []u32, image: heightmap.Image) {
			if image.whole != nil do mem.copy(raw_data(target), raw_data(image.whole), slice.size(image.whole))
			else do mem.copy(raw_data(target), raw_data(image.real), slice.size(image.real))
		}
		put(values[m.origin.w:], images[i])
		if m.layers.x > 0 do put(values[m.layers.x:], levels[i])
		for b, k in bytes[i] do if b != nil do mem.copy(&values[m.layers[1 + k]], raw_data(b), len(b))
		planet.build_map_mips(m, values)
	}
	return
}

destroy_maps :: proc(maps: ^Maps) {
	gpu.wait_idle()
	gpu.destroy_buffer(&maps.values)
	delete(maps.falls)
	maps^ = {}
}

@(private)
map_values :: proc(maps: ^Maps) -> []u32 {
	return ([^]u32)(maps.values.mapped)[:maps.values.size / 4]
}

// The ground these settings show, for collision and scripts. Valid as long as
// the maps in the settings are.
make_ground :: proc(settings: Settings) -> (g: planet.Ground) {
	g = {radius = EARTH_RADIUS, procedural = settings.procedural, water = settings.water}
	if settings.maps != nil && len(settings.maps.list) > 0 {
		g.maps = settings.maps.list[:]
		g.values = map_values(settings.maps)
	}
	return
}

// Must match Map_Set in shaders/planet.slang.
@(private)
Map_Set :: struct {
	info: [4]i32,
	maps: [planet.MAX_MAPS]planet.Height_Map,
}

// For this frame; what the terrain_gen_maps shader binds first.
upload_map_set :: proc(g: ^planet.Ground) -> gpu.Buffer_Slice {
	set := Map_Set{info = {i32(len(g.maps)), i32(g.procedural), 0, 0}}
	copy(set.maps[:], g.maps)
	return gpu.upload(&set)
}
