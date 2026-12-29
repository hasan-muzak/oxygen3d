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
	cover:     string, // file, see planet.Height_Map; empty for none
}

// Height maps in memory that the CPU and the GPU share. Outlives the renderer,
// so switching features does not read the files again.
Maps :: struct {
	list:   [dynamic; planet.MAX_MAPS]planet.Height_Map,
	values: gpu.Buffer,
}

// Reads the description of a world: how large and high it is, and the files that
// lie next to it. See worlds/convert.py. Lives in the temporary allocator.
load_world :: proc(path: string, center: [3]f64) -> (file: Map_File, problem: string) {
	World :: struct {
		size, low, high: f64,
		height, cover:   string,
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
		cover = beside(path, w.cover),
	}, ""
}

// `problem` is empty on success and lives in the temporary allocator.
load_maps :: proc(files: []Map_File) -> (maps: Maps, problem: string) {
	if len(files) > planet.MAX_MAPS do return {}, fmt.tprintf("at most %d height maps fit", planet.MAX_MAPS)
	images := make([]heightmap.Image, len(files))
	covers := make([][]byte, len(files))
	defer {
		for &image in images do heightmap.destroy(&image)
		for c in covers do delete(c)
		delete(images)
		delete(covers)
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
		if file.cover != "" {
			err: os.Error
			covers[i], err = os.read_entire_file(file.cover, context.allocator)
			if err != nil do return {}, fmt.tprintf("cannot read %s (%v)", file.cover, err)
			w, h := image.width / 2, image.height / 2
			if len(covers[i]) != w * h * 4 do return {}, fmt.tprintf("%s must hold %d x %d values of 4 bytes", file.cover, w, h)
			m.cover.x = i32(words)
			size, _ = planet.map_words(w, h, 8)
			words += size
		}
		append(&maps.list, m)
		if words > int(max(i32)) do return {}, "the height maps are too large together"
	}
	if len(files) == 0 do return
	maps.values = gpu.create_buffer("height maps", words * 4, true)
	values := map_values(&maps)
	for m, i in maps.list {
		at := raw_data(values[m.origin.w:])
		if whole := images[i].whole; whole != nil do mem.copy(at, raw_data(whole), slice.size(whole))
		else do mem.copy(at, raw_data(images[i].real), slice.size(images[i].real))
		if m.cover.x > 0 do mem.copy(&values[m.cover.x], raw_data(covers[i]), len(covers[i]))
		planet.build_map_mips(m, values)
	}
	return
}

destroy_maps :: proc(maps: ^Maps) {
	gpu.wait_idle()
	gpu.destroy_buffer(&maps.values)
	maps^ = {}
}

@(private)
map_values :: proc(maps: ^Maps) -> []u32 {
	return ([^]u32)(maps.values.mapped)[:maps.values.size / 4]
}

// The ground these settings show, for collision and scripts. Valid as long as
// the maps in the settings are.
make_ground :: proc(settings: Settings) -> (g: planet.Ground) {
	g = {radius = EARTH_RADIUS, procedural = settings.procedural}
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
