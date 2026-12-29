package render

import "../gpu"
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Models from files, made by tools/models.py, and rules that say where they
// stand on the ground. The rules are in NAME.json, the models in the folder NAME
// next to it.

@(private)
MODEL_TEXTURE :: 2048

// These match shaders/scatter_common.slang.
MAX_BUCKETS :: 256
MAX_LEVELS  :: 4
@(private)
MAX_SPREADS :: 64

// Areas of equal cells. Small things are only near the camera.
Grid :: enum {
	Trees,  // places 5 m apart
	Shrubs, // 2.4 m
	Herbs,  // 1.2 m
}

// Must match Spread in shaders/scatter_common.slang.
@(private)
Spread :: struct {
	size, chance, steps: [4]f32,
	levels:              [4]i32,
	ramps:               [8][2]f32,
}

// Must match Draw in shaders/scatter_common.slang.
@(private)
Model_Draw :: struct {
	bucket:                   u32,
	layer, second:            i32,
	cutoff:                   f32,
	first_index, index_count: u32,
	count:                    u32, // of all draws, in the first
	unused:                   u32,
}

// Outlives the renderer, like the maps and the material.
Models :: struct {
	vertices, indices: gpu.Buffer,
	spreads, draws:    gpu.Buffer,
	colors, details:   gpu.Texture,
	draw_count:        int,
	tallest:           [Grid]f64, // metres
}

// `problem` is empty on success and lives in the temporary allocator.
load_models :: proc(path: string) -> (m: Models, problem: string) {
	Rules :: struct {
		spread: []struct {
			model, grid: string,
			share:       f32, // of the places it takes
			scale:       Maybe([2]f32),
			sink:        f32, // metres below the ground
			tilt:        f32, // 0: upright, 1: follows the slope
			clump:       i32, // percent
			slope, height, shore, forest, moisture, cold, sand: Maybe([2]f32),
		},
	}
	Set :: struct {
		size, layers, vertices, indices: int,
		models: []struct {
			name:          string,
			height, width: f32,
			levels:        []struct {
				height: f32,
				parts:  []struct {
					first, count:  u32,
					layer, second: i32,
					cutoff:        f32,
				},
			},
		},
	}
	VERTEX :: 32

	context.allocator = context.temp_allocator
	folder := strings.trim_suffix(path, ".json")
	rules: Rules
	if problem = read_json(path, &rules); problem != "" do return {}, problem
	set: Set
	if problem = read_json(fmt.tprintf("%s/models.json", folder), &set); problem != "" do return {}, problem
	if set.size != MODEL_TEXTURE do return {}, fmt.tprintf("%s has pictures of %d pixels instead of %d; run tools/models.py again", folder, set.size, MODEL_TEXTURE)
	if len(rules.spread) == 0 || len(rules.spread) > MAX_SPREADS do return {}, fmt.tprintf("%s must have 1 to %d entries in \"spread\"", path, MAX_SPREADS)

	draws: [dynamic]Model_Draw
	first_bucket := make([]i32, len(set.models))
	buckets: i32
	for model, i in set.models {
		first_bucket[i] = buckets
		if len(model.levels) == 0 || len(model.levels) > MAX_LEVELS do return {}, fmt.tprintf("%s: \"%s\" must have 1 to %d levels of detail", folder, model.name, MAX_LEVELS)
		for level in model.levels {
			for part in level.parts {
				if int(part.first) + int(part.count) > set.indices || int(part.layer) >= set.layers || int(part.second) >= set.layers {
					return {}, fmt.tprintf("%s: \"%s\" points outside its files", folder, model.name)
				}
				append(&draws, Model_Draw{u32(buckets), part.layer, part.second, part.cutoff, part.first, part.count, 0, 0})
			}
			buckets += 1
		}
	}
	if buckets > MAX_BUCKETS do return {}, fmt.tprintf("%s: more than %d levels of detail together", folder, MAX_BUCKETS)
	if len(draws) == 0 do return {}, fmt.tprintf("%s has nothing to draw", folder)
	draws[0].count = u32(len(draws))

	spreads: [MAX_SPREADS]Spread
	tallest: [Grid]f64
	for rule, i in rules.spread {
		at := -1
		for model, k in set.models do if model.name == rule.model do at = k
		if at < 0 do return {}, fmt.tprintf("%s: \"spread\" names the unknown model \"%s\"", path, rule.model)
		grid: Grid
		switch rule.grid {
		case "trees":  grid = .Trees
		case "shrubs": grid = .Shrubs
		case "herbs":  grid = .Herbs
		case: return {}, fmt.tprintf("%s: the grid of \"%s\" must be trees, shrubs or herbs", path, rule.model)
		}
		model := set.models[at]
		scale := rule.scale.? or_else {1, 1}
		if scale[0] <= 0 || scale[1] < scale[0] do return {}, fmt.tprintf("%s: the scale of \"%s\" must go from small to large", path, rule.model)
		s := &spreads[i]
		s.size = {model.height, model.width, rule.sink, rule.tilt}
		s.chance = {rule.share, f32(grid), scale[0], scale[1]}
		s.levels = {first_bucket[at], i32(len(model.levels)), rule.clump, 0}
		for level, k in model.levels do s.steps[k] = level.height
		inputs := [Input]Maybe([2]f32) {
			.Slope = rule.slope, .Height = rule.height, .Shore = rule.shore,
			.Forest = rule.forest, .Moisture = rule.moisture, .Cold = rule.cold, .Sand = rule.sand,
		}
		for input, k in inputs {
			s.ramps[k] = {-1e9, 1}
			if r, limited := input.?; limited {
				if r[0] == r[1] do return {}, fmt.tprintf("%s: the two ends of %v for \"%s\" are the same", path, k, rule.model)
				s.ramps[k] = {r[0], 1 / (r[1] - r[0])}
			}
		}
		tallest[grid] = max(tallest[grid], f64(max(model.height, model.width) * scale[1]))
	}
	spreads[0].levels.w = i32(len(rules.spread))

	file :: proc(folder, name: string, size: int) -> (data: []byte, problem: string) {
		path, _ := filepath.join({folder, name}, context.temp_allocator)
		err: os.Error
		data, err = os.read_entire_file(path, context.allocator)
		if err != nil do return nil, fmt.tprintf("cannot read %s (%v)", path, err)
		if len(data) != size do return nil, fmt.tprintf("%s must hold %d bytes", path, size)
		return
	}
	layer_bytes := 0
	for mip := 0; MODEL_TEXTURE >> uint(mip) > 0; mip += 1 do layer_bytes += compressed_size(mip)
	// These are too large for the temporary allocator.
	context.allocator = runtime.default_allocator()
	mesh, colors, details: []byte
	defer {
		delete(mesh)
		delete(colors)
		delete(details)
	}
	if mesh, problem = file(folder, "mesh.bin", set.vertices * VERTEX + set.indices * 4); problem != "" do return {}, problem
	if colors, problem = file(folder, "colors.bc3", set.layers * layer_bytes); problem != "" do return {}, problem
	if details, problem = file(folder, "details.bc3", set.layers * layer_bytes); problem != "" do return {}, problem
	split := set.vertices * VERTEX
	numbers := mem.slice_data_cast([]u32, mesh[split:])
	for number in numbers do if int(number) >= set.vertices do return {}, fmt.tprintf("%s/mesh.bin points outside its vertices", folder)

	m.vertices = filled("model vertices", mesh[:split])
	m.indices = filled("model indices", mesh[split:])
	m.spreads = filled("model rules", mem.slice_to_bytes(spreads[:]))
	m.draws = filled("model draws", mem.slice_to_bytes(draws[:]))
	m.draw_count = len(draws)
	m.tallest = tallest
	pictures :: proc(label: string, layers: int, data: []byte) -> gpu.Texture {
		t := gpu.create_texture({
			label = label, width = MODEL_TEXTURE, height = MODEL_TEXTURE, layers = layers,
			format = .BC3, usage = {.Sampled}, cpu_read = true, mips = true,
		})
		rest := data
		for layer in 0 ..< layers {
			for mip := 0; MODEL_TEXTURE >> uint(mip) > 0; mip += 1 {
				gpu.write_compressed(t, rest, layer, mip)
				rest = rest[compressed_size(mip):]
			}
		}
		return t
	}
	m.colors = pictures("model colors", set.layers, colors)
	m.details = pictures("model details", set.layers, details)
	return
}

destroy_models :: proc(m: ^Models) {
	gpu.wait_idle()
	gpu.destroy_buffer(&m.vertices)
	gpu.destroy_buffer(&m.indices)
	gpu.destroy_buffer(&m.spreads)
	gpu.destroy_buffer(&m.draws)
	gpu.destroy_texture(&m.colors)
	gpu.destroy_texture(&m.details)
	m^ = {}
}

@(private)
compressed_size :: proc(mip: int) -> int {
	blocks := max(1, (MODEL_TEXTURE >> uint(mip)) / 4)
	return blocks * blocks * 16
}

@(private)
filled :: proc(label: string, data: []byte) -> gpu.Buffer {
	b := gpu.create_buffer(label, len(data), true)
	mem.copy(b.mapped, raw_data(data), len(data))
	return b
}

@(private)
read_json :: proc(path: string, out: ^$T) -> (problem: string) {
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return fmt.tprintf("cannot read %s (%v)", path, err)
	if wrong := json.unmarshal(text, out, allocator = context.temp_allocator); wrong != nil do return fmt.tprintf("%s: %v", path, wrong)
	return ""
}
