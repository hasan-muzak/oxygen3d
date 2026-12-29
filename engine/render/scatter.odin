package render

import "../gpu"
import "../planet"
import "../profile"
import "core:math"
import "core:math/linalg"

// Spreads models over the ground: trees, shrubs, herbs and stones.
//
// The ground around the camera is cut into cells. The GPU fills a cell once, when
// it comes near, with the same function that shapes the terrain. Every frame it
// then looks for what is in view and writes its own draws, so the CPU only
// handles whole cells.

// These match shaders/scatter_common.slang.
@(private)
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
// Only the nearest cascades can show single trees.
@(private)
SCATTER_CASCADES :: 3

@(private)
Grid_Info :: struct {
	level: i32, // of the planet's quadtree
	reach: f64, // metres
	full:  f64, // from here on fewer are drawn
}

@(private)
GRIDS := [Grid]Grid_Info {
	.Trees  = {17, 1500, 420},
	.Shrubs = {18, 320, 120},
	.Herbs  = {19, 100, 60},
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

// What one view found, on the GPU.
@(private)
Selection :: struct {
	state, found, list, arguments: gpu.Buffer,
}

@(private)
Scatter :: struct {
	models:    ^Models, // owned by the caller
	sampler:   gpu.Sampler,
	instances: gpu.Buffer,
	views:     [2]Selection, // the camera's and the shadows', one after the other
	cells:     []Cell,
	lookup:    map[Cell_Key]int,
	free:      [dynamic]int,
	waiting:   [dynamic]int, // slots to fill
	centers:   gpu.Buffer_Slice, // of this frame
	grids:     gpu.Buffer_Slice,
	search:    u64,
	searched:  [3]f64, // where the camera was then
	missing:   bool, // some cells found no free slot
	version:   [CASCADES]u64, // goes up when something new can shadow a cascade
	plant, start, select, arrange, sort: gpu.Compute_Pipeline,
	holes, solid, shadow: gpu.Render_Pipeline,
}

@(private)
scatter_init :: proc(s: ^Scatter, settings: Settings) -> bool {
	s.models = settings.models
	s.sampler = gpu.create_tiling_sampler()
	s.instances = gpu.create_buffer("scatter instances", CELL_SLOTS * CELL_SPOTS * INSTANCE_SIZE, false)
	for &v, i in s.views {
		if i == 1 && !settings.shadows do break
		v.state = gpu.create_buffer("scatter views", STATE * 4, false)
		v.found = gpu.create_buffer("scatter views", MAX_FOUND * 8, false)
		v.list = gpu.create_buffer("scatter views", MAX_FOUND * 8, false)
		v.arguments = gpu.create_buffer("scatter views", s.models.draw_count * size_of(gpu.Draw_Arguments), false)
	}
	s.cells = make([]Cell, CELL_SLOTS)
	for i in 0 ..< CELL_SLOTS do append(&s.free, CELL_SLOTS - 1 - i)

	with_maps := settings.maps != nil && len(settings.maps.list) > 0
	s.plant = gpu.create_compute_pipeline(with_maps ? "scatter_plant_maps" : "scatter_plant", "plant", {8, 8, 1}) or_return
	s.start = gpu.create_compute_pipeline("scatter_select", "start", {64, 1, 1}) or_return
	s.select = gpu.create_compute_pipeline("scatter_select", "select_visible", {64, 1, 1}) or_return
	s.arrange = gpu.create_compute_pipeline("scatter_select", "arrange", {1, 1, 1}) or_return
	s.sort = gpu.create_compute_pipeline("scatter_select", "sort", {64, 1, 1}) or_return
	desc := gpu.Render_Pipeline_Desc {
		shader = "scatter_holes", vertex = "vertex_main", fragment = "fragment_main",
		color = .RGBA16F, depth = .D32F, depth_write = true,
	}
	s.holes = gpu.create_render_pipeline(desc) or_return
	desc.shader = settings.atmosphere ? (settings.shadows ? "scatter_a1_s1" : "scatter_a1_s0") : (settings.shadows ? "scatter_a0_s1" : "scatter_a0_s0")
	desc.depth_write = false
	desc.depth_equal = true
	s.solid = gpu.create_render_pipeline(desc) or_return
	if settings.shadows {
		s.shadow = gpu.create_render_pipeline({
			shader = "scatter_shadow", vertex = "vertex_main", fragment = "fragment_main",
			depth = .D32F, depth_write = true,
		}) or_return
	}
	return true
}

@(private)
scatter_destroy :: proc(s: ^Scatter) {
	if s.sampler.native != nil do gpu.destroy_sampler(&s.sampler)
	gpu.destroy_buffer(&s.instances)
	for &v in s.views {
		gpu.destroy_buffer(&v.state)
		gpu.destroy_buffer(&v.found)
		gpu.destroy_buffer(&v.list)
		gpu.destroy_buffer(&v.arguments)
	}
	for p in ([]^gpu.Compute_Pipeline{&s.plant, &s.start, &s.select, &s.arrange, &s.sort}) do gpu.destroy_compute_pipeline(p)
	for p in ([]^gpu.Render_Pipeline{&s.holes, &s.solid, &s.shadow}) do gpu.destroy_render_pipeline(p)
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
	ground := &t.planet.ground
	if s.search == 0 || s.missing || linalg.length(camera - s.searched) > 6 {
		s.search += 1
		s.searched = camera
		s.missing = false
		for grid in Grid {
			if linalg.length(camera) - ground.radius - ground_height > GRIDS[grid].reach do continue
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
	for g, i in GRIDS do info[int(i)] = {f32(g.reach), f32(g.full), 0, 0}
	s.grids = gpu.upload(&info)

	count := min(len(s.waiting), CELLS_PER_FRAME)
	if count > 0 {
		patches: [CELLS_PER_FRAME]planet.Patch
		for slot, i in s.waiting[:count] {
			c := &s.cells[slot]
			c.ready = true
			patches[i] = c.patch
			distance := linalg.length(c.middle - camera) - c.radius
			for &v, level in s.version do if distance < cascade_range(level) do v += 1
		}
		remove_range(&s.waiting, 0, count)
		buffers: [dynamic; 5]gpu.Buffer_Slice
		if len(ground.maps) > 0 do append(&buffers, upload_map_set(ground), gpu.Buffer_Slice{buffer = t.map_values})
		append(&buffers, gpu.upload_slice(patches[:count]), gpu.Buffer_Slice{buffer = s.models.spreads}, gpu.Buffer_Slice{buffer = s.instances})
		gpu.begin_compute("scatter plant")
		gpu.dispatch(s.plant, {buffers = buffers[:]}, {2, 2, count})
		gpu.end_compute()
	}

	centers := make([][4]f32, CELL_SLOTS, context.temp_allocator)
	for c, i in s.cells do if c.ready do centers[i] = vec4(c.base - camera, 0)
	s.centers = gpu.upload_slice(centers)
}

// Walks down to the cells of a grid that are near enough.
@(private)
search :: proc(s: ^Scatter, ground: ^planet.Ground, node: planet.Node, grid: Grid, camera: [3]f64, ground_height: f64) {
	info := GRIDS[grid]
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
	planes: [6][4]f32,
	info:   [4]f32,
}

// Lets the GPU find what lies inside the planes, given relative to the camera.
@(private)
scatter_select :: proc(s: ^Scatter, v: ^Selection, name: string, planes: [][4]f64, camera: [3]f64, size: f64, first_level: int, soft: bool) {
	look: Look
	for &p, i in look.planes do p = i < len(planes) ? {f32(planes[i].x), f32(planes[i].y), f32(planes[i].z), f32(planes[i].w)} : {0, 0, 0, 1e30}
	slots := make([dynamic]u32, 0, CELL_SLOTS, context.temp_allocator)
	next: for c, i in s.cells {
		if !c.ready do continue
		d := c.middle - camera
		for p in planes do if linalg.dot(p.xyz, d) + p.w < -c.radius do continue next
		append(&slots, u32(i))
	}
	if len(slots) == 0 do append(&slots, 0)
	look.info = {f32(size), f32(len(slots)), f32(first_level), soft ? 1 : 0}
	whole :: proc(b: gpu.Buffer) -> gpu.Buffer_Slice {
		return {buffer = b}
	}
	b := gpu.Bindings {
		buffers = {
			gpu.upload(&look), s.grids, gpu.upload_slice(slots[:]), s.centers, whole(s.instances), whole(s.models.spreads),
			whole(s.models.draws), whole(v.state), whole(v.found), whole(v.list), whole(v.arguments),
		},
	}
	gpu.begin_compute(name)
	gpu.dispatch(s.start, b, {(STATE + 63) / 64, 1, 1})
	gpu.dispatch(s.select, b, {len(slots) * CELL_SPOTS / 64, 1, 1})
	gpu.dispatch(s.arrange, b, {1, 1, 1})
	gpu.dispatch_indirect(s.sort, b, {v.state, (3 * MAX_BUCKETS + 1) * 4})
	gpu.end_compute()
}

// Chooses for the picture. `planes` go through the camera, `size` is the share of
// the screen's height that one metre covers at a distance of one metre.
@(private)
scatter_look :: proc(s: ^Scatter, planes: [5][3]f64, camera: [3]f64, size: f64) {
	profile.zone("scatter look")
	sides: [5][4]f64
	for p, i in planes do sides[i] = {p.x, p.y, p.z, 0}
	scatter_select(s, &s.views[0], "scatter look", sides[:], camera, size, 0, true)
}

@(private)
scatter_draw :: proc(r: ^Renderer, frame: gpu.Buffer_Slice, holes: bool) {
	profile.zone("scatter draw")
	s := &r.scatter
	v := &s.views[0]
	buffers: [dynamic; 9]gpu.Buffer_Slice
	textures: [dynamic; 6]gpu.Texture
	append(&buffers, frame)
	append(&textures, s.models.colors)
	if !holes {
		append(&textures, s.models.details)
		if r.settings.shadows {
			append(&buffers, gpu.upload(&r.shadows.cascades))
			append(&textures, r.shadows.map_, r.shadows.range)
		}
		if r.settings.atmosphere do append(&textures, r.atmosphere.transmittance, r.atmosphere.multi)
	}
	append(&buffers, s.centers)
	for b in ([]gpu.Buffer{s.instances, s.models.spreads, v.state, v.list, s.models.vertices, s.models.draws}) do append(&buffers, gpu.Buffer_Slice{buffer = b})
	samplers := [2]gpu.Sampler{s.sampler, r.sampler}
	gpu.draw_indirect(holes ? s.holes : s.solid, {
		buffers = buffers[:], textures = textures[:], samplers = samplers[:holes ? 1 : 2],
	}, s.models.indices, v.arguments, 0, s.models.draw_count, size_of(Model_Draw))
}

// Chooses for a shadow cascade, before its pass.
@(private)
scatter_look_cascade :: proc(s: ^Scatter, fit: Fit, camera: [3]f64, level: int, size: f64) {
	c := fit.center - camera
	side :: proc(axis, center: [3]f64, half: f64) -> [4]f64 {
		return {axis.x, axis.y, axis.z, half - linalg.dot(axis, center)}
	}
	planes := [4][4]f64{side(fit.x, c, fit.half), side(-fit.x, c, fit.half), side(fit.y, c, fit.half), side(-fit.y, c, fit.half)}
	// Leaves are far smaller than a shadow's soft edge, so rougher models do.
	scatter_select(s, &s.views[1], "scatter shadows", planes[:], camera, size * 0.5, level + 1, false)
}

@(private)
scatter_draw_cascade :: proc(s: ^Scatter, frame: gpu.Buffer_Slice, cascade: Cascade) {
	cascade := cascade
	v := &s.views[1]
	whole :: proc(b: gpu.Buffer) -> gpu.Buffer_Slice {
		return {buffer = b}
	}
	gpu.draw_indirect(s.shadow, {
		buffers = {
			frame, gpu.upload(&cascade), s.centers, whole(s.instances), whole(s.models.spreads), whole(v.state),
			whole(v.list), whole(s.models.vertices), whole(s.models.draws),
		},
		textures = {s.models.colors},
		samplers = {s.sampler},
	}, s.models.indices, v.arguments, 0, s.models.draw_count, size_of(Model_Draw))
}

// Share of the screen's height that one metre covers at a distance of one metre.
@(private)
screen_size :: proc(fov_y: f64) -> f64 {
	return 0.5 / math.tan(fov_y / 2)
}
