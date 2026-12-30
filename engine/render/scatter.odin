package render

import "../gpu"
import "../planet"
import "../profile"
import "core:math/linalg"
import "core:mem"

// Spreads models over the ground: trees, shrubs, herbs and stones.
//
// The ground around the camera is cut into cells. The GPU fills a cell once, when
// it comes near, with the same function that shapes the terrain. Every frame it
// then looks for what is in view and writes its own draws, so the CPU only
// handles whole cells.

// These match shaders/scatter_common.slang.
CELL_SPOTS :: 256
@(private)
MAX_FOUND :: 262_144
@(private)
STATE :: 3 * MAX_BUCKETS + 4
@(private)
INSTANCE_SIZE :: 32

@(private)
CELL_SLOTS :: 3072
@(private)
CELLS_PER_FRAME :: 48

Grid_Info :: struct {
	level: i32, // of the planet's quadtree; a cell has 16 x 16 places
	reach: f64, // metres
	full:  f64, // from here on fewer are drawn
}

@(private)
GRIDS := [Grid]Grid_Info {
	.Trees  = {17, 1500, 420},
	.Shrubs = {18, 320, 120},
	.Herbs  = {19, 100, 60},
	.Grass  = {21, 45, 12},
}

@(private)
Cell_Key :: struct {
	node: planet.Node,
	grid: Grid,
}

@(private)
Cell :: struct {
	key:    Cell_Key,
	patch:  planet.Patch,
	base:   [3]f64, // its middle at height zero, planet-centred
	middle: [3]f64, // on the ground
	radius: f64,
	used:   u64,  // last search that wanted it; 0 is a free slot
	ready:  bool, // the GPU has filled it
}

// What is in view, on the GPU.
@(private)
Selection :: struct {
	state, list, arguments: gpu.Buffer, // what draws read
}

@(private)
Scatter :: struct {
	models:    ^Models, // owned by the caller
	sampler:   gpu.Sampler,
	instances: gpu.Buffer,
	// One set for each frame in flight, so choosing does not have to wait until an older frame has read its own. Shadows and mirrors have
	// a single one each: with millions of plants every set takes tens of megabytes.
	selections: [gpu.FRAMES_IN_FLIGHT]Selection,
	view:      ^Selection, // of the picture, in this frame
	found:     [2]gpu.Buffer, // only used while choosing; the second for what is chosen early
	frame:     int,
	still:     int, // frames since plants were set
	late:      bool, // never choose early, to compare
	cells:     []Cell,
	lookup:    map[Cell_Key]int,
	free:      [dynamic]int,
	waiting:   [dynamic]int, // slots to fill
	centers:   gpu.Buffer_Slice, // of this frame
	grids:     gpu.Buffer_Slice,
	search:    u64,
	searched:  [3]f64, // where the camera was then
	missing:   bool, // some cells found no free slot
	version:   int,  // counts changes of what stands where
	plant, start, select, arrange, sort: gpu.Compute_Pipeline,
	holes, solid: gpu.Render_Pipeline,
}

@(private)
selection_init :: proc(v: ^Selection, models: ^Models) {
	v.state = gpu.create_buffer("scatter view", STATE * 4, false)
	v.list = gpu.create_buffer("scatter view", models.most * 8, false)
	v.arguments = gpu.create_buffer("scatter view", models.draw_count * size_of(gpu.Draw_Arguments), false)
}

@(private)
selection_destroy :: proc(v: ^Selection) {
	for b in ([]^gpu.Buffer{&v.state, &v.list, &v.arguments}) do gpu.destroy_buffer(b)
}

@(private)
scatter_init :: proc(s: ^Scatter, settings: Settings) -> bool {
	s.models = settings.models
	s.sampler = gpu.create_tiling_sampler()
	s.instances = gpu.create_buffer("scatter instances", s.models.slots * CELL_SPOTS * INSTANCE_SIZE, false)
	s.cells = make([]Cell, s.models.slots)
	for i in 0 ..< s.models.slots do append(&s.free, s.models.slots - 1 - i)

	with_maps := settings.maps != nil && len(settings.maps.list) > 0
	s.plant = gpu.create_compute_pipeline(with_maps ? "scatter_plant_maps" : "scatter_plant", "plant", {8, 8, 1}) or_return
	s.start = gpu.create_compute_pipeline("scatter_select", "start", {64, 1, 1}) or_return
	s.select = gpu.create_compute_pipeline("scatter_select", "select_visible", {64, 1, 1}) or_return
	s.arrange = gpu.create_compute_pipeline("scatter_select", "arrange", {1, 1, 1}) or_return
	s.sort = gpu.create_compute_pipeline("scatter_select", "sort", {64, 1, 1}) or_return
	return scatter_pipelines(s, settings)
}

// What draws the models. Depends on whether movement is recorded.
@(private)
scatter_pipelines :: proc(s: ^Scatter, settings: Settings) -> bool {
	gpu.destroy_render_pipeline(&s.holes)
	gpu.destroy_render_pipeline(&s.solid)
	desc := gpu.Render_Pipeline_Desc {
		shader = "scatter_holes", vertex = "vertex_main", fragment = "fragment_main",
		color = GBUFFER_COLORS, more_colors = {GBUFFER_NORMALS}, depth = .D32F, depth_write = true,
	}
	moving := with_moving(settings)
	if moving do desc.more_colors, desc.untouched = {GBUFFER_NORMALS, MOVED}, 1
	s.holes = gpu.create_render_pipeline(desc) or_return
	desc.shader = moving ? "scatter_moving" : "scatter"
	desc.untouched = 0
	desc.depth_write = false
	desc.depth_equal = true
	s.solid = gpu.create_render_pipeline(desc) or_return
	return true
}

@(private)
scatter_destroy :: proc(s: ^Scatter) {
	if s.sampler.native != nil do gpu.destroy_sampler(&s.sampler)
	gpu.destroy_buffer(&s.instances)
	for &v in s.selections do selection_destroy(&v)
	for &b in s.found do gpu.destroy_buffer(&b)
	for p in ([]^gpu.Compute_Pipeline{&s.plant, &s.start, &s.select, &s.arrange, &s.sort}) do gpu.destroy_compute_pipeline(p)
	for p in ([]^gpu.Render_Pipeline{&s.holes, &s.solid}) do gpu.destroy_render_pipeline(p)
	delete(s.cells)
	delete(s.lookup)
	delete(s.free)
	delete(s.waiting)
	s^ = {}
}

// Cells that are still to be filled.
scatter_pending :: proc(r: ^Renderer) -> int {
	return len(r.scatter.waiting) + int(r.scatter.missing)
}

// Keeps the cells around the camera filled.
@(private)
scatter_update :: proc(s: ^Scatter, t: ^Terrain, camera: [3]f64, ground_height: f64) {
	profile.zone("scatter update")
	s.frame += 1
	s.still += 1
	ground := &t.planet.ground
	if s.search == 0 || s.missing || linalg.length(camera - s.searched) > 6 {
		s.search += 1
		s.searched = camera
		s.missing = false
		for grid in Grid {
			if s.models.tallest[grid] <= 0 do continue // no rule plants anything there
			if linalg.length(camera) - ground.radius - ground_height > s.models.grids[grid].reach do continue
			for face in 0 ..< i32(6) do search(s, ground, {face = face}, grid, camera, ground_height)
		}
		#reverse for slot, i in s.waiting {
			if s.cells[slot].used != s.search do ordered_remove(&s.waiting, i)
		}
		for &c, slot in s.cells {
			if c.used == 0 || c.used == s.search do continue
			delete_key(&s.lookup, c.key)
			c = {}
			append(&s.free, slot)
		}
	}

	info: [4][4]f32
	for g, i in s.models.grids do info[int(i)] = {f32(g.reach), f32(g.full), 0, 0}
	s.grids = gpu.upload(&info)

	count := min(len(s.waiting), CELLS_PER_FRAME)
	if count > 0 {
		s.version += 1
		s.still = 0
		patches: [CELLS_PER_FRAME]planet.Patch
		for slot, i in s.waiting[:count] {
			c := &s.cells[slot]
			c.ready = true
			patches[i] = c.patch
		}
		remove_range(&s.waiting, 0, count)
		buffers: [dynamic; 5]gpu.Buffer_Slice
		if len(ground.maps) > 0 do append(&buffers, upload_map_set(ground), gpu.Buffer_Slice{buffer = t.map_values})
		append(&buffers, gpu.upload_slice(patches[:count]), gpu.Buffer_Slice{buffer = s.models.spreads}, gpu.Buffer_Slice{buffer = s.instances})
		gpu.begin_compute("scatter plant")
		gpu.dispatch(s.plant, {buffers = buffers[:]}, {2, 2, count})
		gpu.end_compute()
	}

	centers := make([][4]f32, s.models.slots, context.temp_allocator)
	for c, i in s.cells do if c.ready do centers[i] = vec4(c.base - camera, 0)
	s.centers = gpu.upload_slice(centers)
}

// Walks down to the cells of a grid that are near enough.
@(private)
search :: proc(s: ^Scatter, ground: ^planet.Ground, node: planet.Node, grid: Grid, camera: [3]f64, ground_height: f64) {
	info := s.models.grids[grid]
	patch, dir, half_diag := planet.make_patch(ground.radius, node, 0)
	distance := linalg.length(dir * (ground.radius + ground_height) - camera) - half_diag
	// Cells stay a little longer than they are wanted, so none comes and goes.
	if distance > info.reach * 1.06 do return
	if node.level < info.level {
		for i in 0 ..< i32(4) {
			search(s, ground, {face = node.face, level = node.level + 1, x = node.x * 2 + (i & 1), y = node.y * 2 + (i >> 1)}, grid, camera, ground_height)
		}
		return
	}
	key := Cell_Key{node, grid}
	if slot, known := s.lookup[key]; known {
		s.cells[slot].used = s.search
		return
	}
	if distance > info.reach do return
	if len(s.free) == 0 {
		s.missing = true
		return
	}
	slot := pop(&s.free)
	patch.info.y = i32(slot)
	patch.info.w = i32(grid)
	base := dir * ground.radius
	s.cells[slot] = {
		key = key, patch = patch, base = base, used = s.search,
		middle = base + dir * planet.ground_height(ground, base),
		// Steep ground reaches farther up and down than the cell is wide.
		radius = half_diag * 1.5 + s.models.tallest[grid],
	}
	s.lookup[key] = slot
	append(&s.waiting, slot)
}

// Must match Look in shaders/scatter_select.slang.
@(private)
Look :: struct {
	planes: [5][4]f32,
	info:   [4]f32,
	most:   [4]f32, // x: instances there is room for
}

@(private)
whole :: proc(b: gpu.Buffer) -> gpu.Buffer_Slice {
	return {buffer = b}
}

// Lets the GPU find what is in view and choose levels of detail. `planes` go
// through the camera and point inwards. `scale` is the share of the screen's height
// that one metre covers at a distance of one metre.
@(private)
scatter_look :: proc(s: ^Scatter, planes: [5][3]f64, camera: [3]f64, scale: f64) {
	profile.zone("scatter look")
	through: [6][4]f64
	for p, i in planes do through[i] = {p.x, p.y, p.z, 0}
	through[5].w = 1
	s.view = &s.selections[s.frame % len(s.selections)]
	if s.view.state.native == nil do selection_init(s.view, s.models)
	scatter_look_from(s, s.view, through, camera, camera, scale, 0, 0, early = s.still > gpu.FRAMES_IN_FLIGHT && !s.late)
}

// From another place than that of the camera, which still says how fine things have to be. The planes lie around `eye`.
@(private)
scatter_look_from :: proc(s: ^Scatter, v: ^Selection, planes: [6][4]f64, eye, camera: [3]f64, scale: f64, finest: int, smallest: f64, early := false) {
	look := Look{info = {f32(scale), 0, f32(finest), f32(smallest)}}
	// The GPU looks at five; the one that is left out only spares work.
	for i in 0 ..< 5 {
		p := planes[i == 4 && planes[5].xyz != {} ? 5 : i]
		look.planes[i] = vec4(p.xyz, p.w + linalg.dot(p.xyz, camera - eye))
	}
	slots := make([dynamic]u32, 0, s.models.slots, context.temp_allocator)
	next: for c, i in s.cells {
		if !c.ready || s.models.tallest[c.key.grid] < smallest do continue
		d := c.middle - eye
		for p in planes do if linalg.dot(p.xyz, d) + p.w < -c.radius do continue next
		append(&slots, u32(i))
	}
	choose(s, v, look, slots, "scatter look", early, picture = v == s.view)
}

// The same for a shadow map. Nothing finer than level `finest` is used, and
// things smaller than `smallest` metres are left out.
@(private)
scatter_look_from_sun :: proc(s: ^Scatter, v: ^Selection, c: ^Cascade, camera: [3]f64, scale: f64, finest: int, smallest: f64) {
	profile.zone("scatter look")
	look := Look{info = {f32(scale), 0, f32(finest), f32(smallest)}}
	d := camera - c.center
	look.planes = {
		vec4(c.right, c.radius + linalg.dot(d, c.right)), vec4(-c.right, c.radius - linalg.dot(d, c.right)),
		vec4(c.up, c.radius + linalg.dot(d, c.up)), vec4(-c.up, c.radius - linalg.dot(d, c.up)),
		{0, 0, 0, 1},
	}
	slots := make([dynamic]u32, 0, s.models.slots, context.temp_allocator)
	for cell, i in s.cells {
		if !cell.ready || s.models.tallest[cell.key.grid] < smallest do continue
		m := cell.middle - c.center
		if abs(linalg.dot(m, c.right)) > c.radius + cell.radius || abs(linalg.dot(m, c.up)) > c.radius + cell.radius do continue
		append(&slots, u32(i))
	}
	choose(s, v, look, slots, "shadow look")
}

@(private)
choose :: proc(s: ^Scatter, v: ^Selection, look: Look, slots: [dynamic]u32, name: string, early := false, picture := false) {
	look, slots := look, slots
	if len(slots) == 0 do append(&slots, 0)
	look.info.y, look.most.x = f32(len(slots)), f32(s.models.most)
	found := &s.found[int(early)]
	if found.native == nil do found^ = gpu.create_buffer("scatter view", s.models.most * 8, false)
	b := gpu.Bindings {
		buffers = {
			gpu.upload(&look), s.grids, gpu.upload_slice(slots[:]), s.centers, whole(s.instances), whole(s.models.spreads),
			whole(s.models.draws), whole(v.state), whole(found^), whole(v.list), whole(v.arguments),
			whole(picture ? s.models.mips.seen[s.models.mips.now] : s.models.mips.ignored),
		},
	}
	if early do gpu.begin_early()
	defer if early do gpu.end_early()
	gpu.begin_compute(name)
	gpu.dispatch(s.start, b, {(STATE + 63) / 64, 1, 1})
	gpu.dispatch(s.select, b, {len(slots) * CELL_SPOTS / 64, 1, 1})
	gpu.dispatch(s.arrange, b, {1, 1, 1})
	gpu.dispatch_indirect(s.sort, b, {v.state, (3 * MAX_BUCKETS + 1) * 4})
	gpu.end_compute()
}

@(private)
scatter_draw :: proc(r: ^Renderer, v: ^Selection, pipeline: gpu.Render_Pipeline, frame: gpu.Buffer_Slice) {
	profile.zone("scatter draw")
	s := &r.scatter
	gpu.draw_indirect(pipeline, {
		buffers = {frame, s.centers, whole(s.instances), whole(v.state), whole(v.list), whole(s.models.vertices), whole(s.models.spreads), s.models.mips.table, whole(s.models.draws)},
		textures = model_pictures(s.models),
		samplers = {s.sampler},
	}, s.models.indices, v.arguments, 0, s.models.draw_count, size_of(Model_Draw))
}

// In the order of shaders/scatter.slang. In the temporary allocator.
@(private)
model_pictures :: proc(m: ^Models) -> []gpu.Texture {
	all := make([]gpu.Texture, 2 * len(MIP_SIZES), context.temp_allocator)
	for a, i in m.mips.arrays do all[i * 2], all[i * 2 + 1] = a[0], a[1]
	return all
}

@(private)
scatter_draw_shadow :: proc(s: ^Scatter, v: ^Selection, pipeline: gpu.Render_Pipeline, frame, view: gpu.Buffer_Slice) {
	gpu.draw_indirect(pipeline, {
		buffers = {frame, view, s.centers, whole(s.instances), whole(v.state), whole(v.list), whole(s.models.vertices), whole(s.models.spreads), s.models.mips.table, whole(s.models.draws)},
		textures = model_pictures(s.models),
		samplers = {s.sampler},
	}, s.models.indices, v.arguments, 0, s.models.draw_count, size_of(Model_Draw))
}

// How many stand around the camera, and how many of them the last picture drew.
Scatter_Count :: struct {
	standing:  [Grid]int, // within the reach of the camera
	drawn:     int, // things change over between two levels of detail, so some count twice
	triangles: int,
	lost:      int, // there was no room for these
}

// Waits for the GPU and copies, so it is not for every frame. Call between frames.
scatter_count :: proc(r: ^Renderer, camera: [3]f64) -> (n: Scatter_Count) {
	s := &r.scatter
	if s.models == nil do return
	gpu.wait_idle()
	instances := gpu.fetch_buffer(s.instances, s.instances.size)
	defer delete(instances)
	places := mem.slice_data_cast([][2][4]f32, instances)
	for c, slot in s.cells {
		if !c.ready do continue
		reach := s.models.grids[c.key.grid].reach
		offset := vec4(c.base - camera, 0).xyz
		for p in places[slot * CELL_SPOTS:][:CELL_SPOTS] do if p[0].w > 0 && linalg.length(offset + p[0].xyz) < f32(reach) do n.standing[c.key.grid] += 1
	}
	arguments := gpu.fetch_buffer(s.view.arguments, s.view.arguments.size)
	defer delete(arguments)
	for a in mem.slice_data_cast([]gpu.Draw_Arguments, arguments) do n.triangles += int(a.indices) / 3 * int(a.instances)
	state := gpu.fetch_buffer(s.view.state, s.view.state.size)
	defer delete(state)
	total := int(mem.slice_data_cast([]u32, state)[3 * MAX_BUCKETS])
	n.drawn, n.lost = min(total, s.models.most), max(0, total - s.models.most)
	return
}

// The ground has changed around a place: what grows there is planted again.
@(private)
scatter_refresh :: proc(s: ^Scatter, t: ^Terrain, dir: [3]f64, radius: f64, data: rawptr = nil, differs: proc(data: rawptr, dir: [3]f64, half_diag: f64) -> bool = nil) {
	ground := &t.planet.ground
	waiting := make([]bool, len(s.cells), context.temp_allocator)
	for slot in s.waiting do waiting[slot] = true
	for &c, slot in s.cells {
		if c.used == 0 || waiting[slot] || linalg.length(c.base - dir * ground.radius) > radius + c.radius do continue
		if differs != nil && !differs(data, linalg.normalize(c.base), c.radius) do continue
		c.middle = c.base + linalg.normalize(c.base) * planet.ground_height(ground, c.base)
		append(&s.waiting, slot)
	}
}
