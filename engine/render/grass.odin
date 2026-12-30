package render

import "../gpu"
import "../planet"
import "../profile"
import "core:math"
import "core:math/linalg"
import "core:mem"

// Grass around the camera, blade by blade.
//
// Nothing of it is kept. In every frame the GPU looks through the patches of ground that are drawn near the camera and makes the
// blades that can be seen, from nothing but where they stand. So they stand exactly on the triangles of the ground, follow whoever
// shapes or paints it, and are the same ones whenever somebody comes back. What grows where, the layers of the ground say; see
// "grass" in the file of the material.

// These match shaders/grass_common.slang.
@(private)
GRASS_LEVELS :: 3
@(private)
GRASS_STATE :: 16
@(private)
GRASS_PATCH_LEVEL :: 16 // of the quadtree: coarser patches are too far away to have any
@(private)
BLADE_SIZE :: 28
@(private)
MOST_BLADES :: [GRASS_LEVELS]int{65_536, 196_608, 393_216}
@(private)
MOST_BATCHES :: 32_768 // of 64 blades
@(private)
MOST_GRASS_PATCHES :: 512

// Must match Grass_Kind in shaders/grass_common.slang.
Grass_Kind :: struct {
	shape, tip, root: [4]f32,
}

// How grass looks; may change from frame to frame.
Grass_Look :: struct {
	reach:   f64, // metres
	full:    f64, // up to here nothing is left out
	density: f64, // 1 as the material says
	height:  f64,
	hidden:  bool, // blades behind hills are made as well; they cost as much as those that are seen
}

DEFAULT_GRASS :: Grass_Look{reach = 110, full = 9, density = 1, height = 1}

// Must match Grass_Numbers in shaders/grass_common.slang.
@(private)
Grass_Numbers :: struct {
	planes: [5][4]f32,
	look:   [4]f32,
	most:   [4]f32,
	steps:  [4]f32,
	hills:  [4]f32,
	kinds:  [MAX_LAYERS]Grass_Kind,
}

@(private)
Grass_Draw :: struct {
	first, rows: u32,
	unused:      [2]u32,
}

@(private)
Grass :: struct {
	state, batches, blades, arguments, indices, draws: gpu.Buffer,
	start, find, limit, make, arrange: gpu.Compute_Pipeline,
	draw:    gpu.Render_Pipeline,
	numbers: gpu.Buffer_Slice, // of this frame
	any:     bool, // something may grow in this frame
}

@(private)
with_grass :: proc(s: Settings) -> bool {
	return s.grass && s.terrain && s.material != nil && s.material.grows
}

@(private)
grass_init :: proc(g: ^Grass, settings: Settings) -> bool {
	most := MOST_BLADES
	g.state = gpu.create_buffer("grass", GRASS_STATE * 4, false)
	g.batches = gpu.create_buffer("grass", MOST_BATCHES * 4, false)
	g.blades = gpu.create_buffer("grass", (most[0] + most[1] + most[2]) * BLADE_SIZE, false)
	g.arguments = gpu.create_buffer("grass", GRASS_LEVELS * size_of(gpu.Draw_Arguments), false)

	// Strips of 7, 3 and 1 rows, each ending in one point.
	ROWS :: [GRASS_LEVELS]u32{7, 3, 1}
	indices := make([dynamic]u32, context.temp_allocator)
	draws: [GRASS_LEVELS]Grass_Draw
	first := 0
	for rows, level in ROWS {
		for row in 0 ..< rows {
			a := row * 2
			if row + 1 < rows do append(&indices, a, a + 1, a + 2, a + 1, a + 3, a + 2)
			else do append(&indices, a, a + 1, a + 2)
		}
		draws[level] = {first = u32(first), rows = rows}
		first += most[level]
	}
	g.indices = filled("grass", mem.slice_to_bytes(indices[:]))
	g.draws = filled("grass", mem.slice_to_bytes(draws[:]))

	g.start = gpu.create_compute_pipeline("grass_make", "start", {16, 1, 1}) or_return
	g.find = gpu.create_compute_pipeline("grass_make", "find_cells", {8, 8, 1}) or_return
	g.limit = gpu.create_compute_pipeline("grass_make", "limit", {1, 1, 1}) or_return
	g.make = gpu.create_compute_pipeline("grass_make", "make_blades", {64, 1, 1}) or_return
	g.arrange = gpu.create_compute_pipeline("grass_make", "arrange", {1, 1, 1}) or_return
	return grass_pipelines(g, settings)
}

// Depends on whether movement is recorded.
@(private)
grass_pipelines :: proc(g: ^Grass, settings: Settings) -> bool {
	gpu.destroy_render_pipeline(&g.draw)
	targets := [2]gpu.Format{GBUFFER_NORMALS, MOVED}
	moving := with_moving(settings)
	g.draw = gpu.create_render_pipeline({
		shader = moving ? "grass_moving" : "grass", vertex = "vertex_main", fragment = "fragment_main",
		color = GBUFFER_COLORS, more_colors = targets[:moving ? 2 : 1], depth = .D32F, depth_write = true,
	}) or_return
	return true
}

@(private)
grass_destroy :: proc(g: ^Grass) {
	for b in ([]^gpu.Buffer{&g.state, &g.batches, &g.blades, &g.arguments, &g.indices, &g.draws}) do gpu.destroy_buffer(b)
	for p in ([]^gpu.Compute_Pipeline{&g.start, &g.find, &g.limit, &g.make, &g.arrange}) do gpu.destroy_compute_pipeline(p)
	gpu.destroy_render_pipeline(&g.draw)
	g^ = {}
}

// After the ground to draw was chosen and its new tiles were made.
@(private)
grass_make :: proc(r: ^Renderer, planes: [5][3]f64, frame: gpu.Buffer_Slice) {
	profile.zone("grass")
	g, t, look := &r.grass, &r.terrain, r.grass_look
	g.any = false
	patches := make([dynamic]planet.Patch, context.temp_allocator)
	nodes := make([dynamic][4]i32, context.temp_allocator)
	for p in t.planet.draws {
		node := planet.tile_node(&t.planet, int(p.info.y))
		if node.level < GRASS_PATCH_LEVEL || len(patches) >= MOST_GRASS_PATCHES do continue
		half := f64(p.angles.z) * EARTH_RADIUS * math.SQRT_TWO
		if f64(linalg.length(p.center.xyz + p.dir.xyz * f32(planet.tile_middle(&t.planet, int(p.info.y))))) - half - 30 > look.reach do continue
		append(&patches, p)
		append(&nodes, [4]i32{node.x, node.y, node.level, 0})
	}
	profile.counter("grass patches", f64(len(patches)))
	if len(patches) == 0 do return
	g.any = true

	most := MOST_BLADES
	k := Grass_Numbers {
		look  = {f32(max(look.reach, 1)), f32(clamp(look.full, 0.5, look.reach)), f32(max(look.density, 0)), f32(max(look.height, 0.01))},
		most  = {f32(most[0]), f32(most[1]), f32(most[2]), MOST_BATCHES},
		steps = {7, 26, 0, f32(len(patches))},
		hills = {look.hidden ? 0 : 1, 0, 0, 0},
		kinds = t.material.grass,
	}
	for p, i in planes do k.planes[i] = vec4(p, 0)
	for kind in k.kinds do k.steps.z = max(k.steps.z, kind.shape.x)
	g.numbers = gpu.upload(&k)
	b := gpu.Bindings {
		buffers = {frame, g.numbers, gpu.upload_slice(patches[:]), gpu.upload_slice(nodes[:]), whole(g.state), whole(g.batches), whole(g.blades), whole(g.arguments)},
		textures = {t.heights, t.normals, t.albedos, t.weights[0], t.weights[1]},
		samplers = {r.sampler},
	}
	gpu.begin_compute("grass made")
	gpu.dispatch(g.start, b, {1, 1, 1})
	gpu.dispatch(g.find, b, {4, 4, len(patches)})
	gpu.dispatch(g.limit, b, {1, 1, 1})
	gpu.dispatch_indirect(g.make, b, whole(g.state))
	gpu.dispatch(g.arrange, b, {1, 1, 1})
	gpu.end_compute()
}

@(private)
grass_draw :: proc(r: ^Renderer, frame: gpu.Buffer_Slice) {
	g := &r.grass
	if !g.any do return
	profile.zone("grass draw")
	gpu.draw_indirect(g.draw, {buffers = {frame, g.numbers, whole(g.blades), whole(g.draws)}}, g.indices, g.arguments, 0, GRASS_LEVELS, size_of(Grass_Draw))
}

// What the last frame made. Waits for the GPU, so it is not for every frame.
Grass_Count :: struct {
	cells, batches: int,
	hidden:         int, // cells behind the ground, of which nothing was made
	blades:         [GRASS_LEVELS]int, // of each level of detail
	lost:           int, // there was no room for these
	triangles:      int,
}

grass_count :: proc(r: ^Renderer) -> (n: Grass_Count) {
	if !with_grass(r.settings) || !r.grass.any do return
	gpu.wait_idle()
	bytes := gpu.fetch_buffer(r.grass.state, r.grass.state.size)
	defer delete(bytes)
	state := mem.slice_data_cast([]u32, bytes)
	n.batches, n.cells, n.hidden = int(state[0]), int(state[8]), int(state[9])
	most, triangles := MOST_BLADES, [GRASS_LEVELS]int{13, 5, 1}
	for i in 0 ..< GRASS_LEVELS {
		made := int(state[4 + i])
		n.blades[i] = min(made, most[i])
		n.lost += made - n.blades[i]
		n.triangles += n.blades[i] * triangles[i]
	}
	return
}
