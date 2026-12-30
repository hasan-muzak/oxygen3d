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
	Grass,  // 0.3 m, for tufts that together cover the ground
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
	tiles:                    u32, // of a picture from all sides, along its side; 0 for a mesh. See impostor.odin
}

// Outlives the renderer, like the maps and the material. Must not move once a renderer has started, since a thread reads its
// pictures.
Models :: struct {
	vertices, indices: gpu.Buffer,
	spreads, draws:    gpu.Buffer,
	mips:              Mips, // the pictures
	draw_count:        int,
	tallest:           [Grid]f64, // metres
	// How far and how densely; may be changed until a renderer starts.
	grids:             [Grid]Grid_Info,
	slots:             int, // cells of all grids together
	most:              int, // instances one view can show
}

// Where models stand. The limits are pairs: where a kind begins to grow, and from where it grows fully.
Model_Rule :: struct {
	model, grid: string,
	share:       f32, // of the places it takes
	scale:       Maybe([2]f32),
	sink:        f32, // metres below the ground
	tilt:        f32, // 0: upright, 1: follows the slope
	clump:       i32, // percent
	slope, height, forest, moisture, cold, sand: Maybe([2]f32),
}

Model_Part :: struct {
	first, count:  u32, // indices
	layer, second: i32, // pictures; `second` lies over the first where its alpha says so, or -1
	cutoff:        f32,
	tiles:         i32, // see Model_Draw
}

Model_Level :: struct {
	height: f32, // on the screen, down to which it is used
	parts:  []Model_Part,
}

Model :: struct {
	name:          string,
	height, width: f32,
	levels:        []Model_Level,
}

Model_Set :: struct {
	size, layers, vertices, indices: int,
	models: []Model,
}

@(private)
VERTEX_SIZE :: 32

// `problem` is empty on success and lives in the temporary allocator.
load_models :: proc(path: string, whole := false) -> (m: Models, problem: string) {
	Rules :: struct {
		spread: []Model_Rule,
	}
	folder := strings.trim_suffix(path, ".json")
	rules: Rules
	if problem = read_json(path, &rules); problem != "" do return {}, problem
	set: Model_Set
	if problem = read_json(fmt.tprintf("%s/models.json", folder), &set); problem != "" do return {}, problem

	file :: proc(folder, name: string, size: int) -> (data: []byte, problem: string) {
		path, _ := filepath.join({folder, name}, context.temp_allocator)
		err: os.Error
		data, err = os.read_entire_file(path, context.allocator)
		if err != nil do return nil, fmt.tprintf("cannot read %s (%v)", path, err)
		if len(data) != size do return nil, fmt.tprintf("%s must hold %d bytes", path, size)
		return
	}
	// Wrong rules are found before the large files are read.
	if _, problem = plan_models(path, set, rules.spread); problem != "" do return {}, problem
	// These are too large for the temporary allocator.
	context.allocator = runtime.default_allocator()
	mesh: []byte
	defer delete(mesh)
	if mesh, problem = file(folder, "mesh.bin", set.vertices * VERTEX_SIZE + set.indices * 4); problem != "" do return {}, problem
	return finish_models(path, set, rules.spread, mesh, {fmt.tprintf("%s/colors.bc3", folder), fmt.tprintf("%s/details.bc3", folder)}, whole)
}

// Bytes of one picture with all its smaller copies.
model_layer_bytes :: proc() -> (bytes: int) {
	for mip := 0; MODEL_TEXTURE >> uint(mip) > 0; mip += 1 do bytes += compressed_size(mip)
	return
}

// The same from memory: `mesh` holds the vertices, then the indices, and the pictures are laid out as in the files of
// tools/models.py. `name` is for messages. The pictures are written to build/models, to be read again as they are seen.
make_models :: proc(name: string, set: Model_Set, rules: []Model_Rule, mesh, colors, details: []byte, whole := false) -> (m: Models, problem: string) {
	files := keep_pictures(colors, details)
	if files[1] == "" do return {}, fmt.tprintf("%s: cannot write its pictures to build/models", name)
	return finish_models(name, set, rules, mesh, files, whole)
}

@(private)
finish_models :: proc(name: string, set: Model_Set, rules: []Model_Rule, mesh: []byte, files: [2]string, whole: bool) -> (m: Models, problem: string) {
	plan: Model_Plan
	if plan, problem = plan_models(name, set, rules); problem != "" do return
	split := set.vertices * VERTEX_SIZE
	numbers := mem.slice_data_cast([]u32, mesh[split:])
	for number in numbers do if int(number) >= set.vertices do return {}, fmt.tprintf("%s: a mesh points outside its vertices", name)

	m.vertices = filled("model vertices", mesh[:split])
	m.indices = filled("model indices", mesh[split:])
	m.spreads = filled("model rules", mem.slice_to_bytes(plan.spreads[:]))
	m.draws = filled("model draws", mem.slice_to_bytes(plan.draws))
	m.draw_count = len(plan.draws)
	m.tallest = plan.tallest
	m.grids, m.slots, m.most = GRIDS, CELL_SLOTS, MAX_FOUND
	m.mips.whole = whole
	if problem = open_mips(&m.mips, set.layers, files, mip_users(set, mesh)); problem != "" do destroy_models(&m)
	return
}

@(private)
Model_Plan :: struct {
	spreads: [MAX_SPREADS]Spread,
	draws:   []Model_Draw, // in the temporary allocator
	tallest: [Grid]f64,
}

// Checks everything and lays out what the GPU reads.
@(private)
plan_models :: proc(name: string, set: Model_Set, rules: []Model_Rule) -> (p: Model_Plan, problem: string) {
	context.allocator = context.temp_allocator
	if set.size != MODEL_TEXTURE do return {}, fmt.tprintf("%s has pictures of %d pixels instead of %d; run tools/models.py again", name, set.size, MODEL_TEXTURE)
	if len(rules) == 0 || len(rules) > MAX_SPREADS do return {}, fmt.tprintf("%s must have 1 to %d entries in \"spread\"", name, MAX_SPREADS)

	draws := make([dynamic]Model_Draw)
	first_bucket := make([]i32, len(set.models))
	buckets: i32
	for model, i in set.models {
		first_bucket[i] = buckets
		if len(model.levels) == 0 || len(model.levels) > MAX_LEVELS do return {}, fmt.tprintf("%s: \"%s\" must have 1 to %d levels of detail", name, model.name, MAX_LEVELS)
		for level in model.levels {
			for part in level.parts {
				if int(part.first) + int(part.count) > set.indices || int(part.layer) >= set.layers || int(part.second) >= set.layers {
					return {}, fmt.tprintf("%s: \"%s\" points outside its files", name, model.name)
				}
				append(&draws, Model_Draw{u32(buckets), part.layer, part.second, part.cutoff, part.first, part.count, 0, u32(max(part.tiles, 0))})
			}
			buckets += 1
		}
	}
	if buckets > MAX_BUCKETS do return {}, fmt.tprintf("%s: more than %d levels of detail together", name, MAX_BUCKETS)
	if len(draws) == 0 do return {}, fmt.tprintf("%s has nothing to draw", name)
	draws[0].count = u32(len(draws))

	for rule, i in rules {
		at := -1
		for model, k in set.models do if model.name == rule.model do at = k
		if at < 0 do return {}, fmt.tprintf("%s: \"spread\" names the unknown model \"%s\"", name, rule.model)
		grid: Grid
		switch rule.grid {
		case "trees":  grid = .Trees
		case "shrubs": grid = .Shrubs
		case "herbs":  grid = .Herbs
		case "grass":  grid = .Grass
		case: return {}, fmt.tprintf("%s: the grid of \"%s\" must be trees, shrubs, herbs or grass", name, rule.model)
		}
		model := set.models[at]
		scale := rule.scale.? or_else {1, 1}
		if scale[0] <= 0 || scale[1] < scale[0] do return {}, fmt.tprintf("%s: the scale of \"%s\" must go from small to large", name, rule.model)
		s := &p.spreads[i]
		s.size = {model.height, model.width, rule.sink, rule.tilt}
		s.chance = {rule.share, f32(grid), scale[0], scale[1]}
		s.levels = {first_bucket[at], i32(len(model.levels)), rule.clump, 0}
		for level, k in model.levels do s.steps[k] = level.height
		// Plants know these only; the others belong to the ground.
		inputs := #partial [Input]Maybe([2]f32) {
			.Slope = rule.slope, .Height = rule.height,
			.Forest = rule.forest, .Moisture = rule.moisture, .Cold = rule.cold, .Sand = rule.sand,
		}
		for input, k in inputs {
			if k > .Sand do break
			s.ramps[k] = {-1e9, 1}
			if r, limited := input.?; limited {
				if r[0] == r[1] do return {}, fmt.tprintf("%s: the two ends of %v for \"%s\" are the same", name, k, rule.model)
				s.ramps[k] = {r[0], 1 / (r[1] - r[0])}
			}
		}
		p.tallest[grid] = max(p.tallest[grid], f64(max(model.height, model.width) * scale[1]))
	}
	p.spreads[0].levels.w = i32(len(rules))
	p.draws = draws[:]
	return
}

destroy_models :: proc(m: ^Models) {
	gpu.wait_idle()
	gpu.destroy_buffer(&m.vertices)
	gpu.destroy_buffer(&m.indices)
	gpu.destroy_buffer(&m.spreads)
	gpu.destroy_buffer(&m.draws)
	close_mips(&m.mips)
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
