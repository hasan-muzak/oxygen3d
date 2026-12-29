package render

import "../gpu"
import "../planet"
import "../profile"
import "core:fmt"

TEXELS :: 128 // surface texels along a tile edge; matches shaders/planet.slang
WEIGHT_TEXELS :: 64
BORDER :: TEXELS + 2
// Tiles generated per frame, plus the six cube faces on the first frame.
MAX_BATCH :: planet.TILES_PER_FRAME + 6

@(private)
Terrain :: struct {
	planet:             planet.Planet,
	heights:            gpu.Texture,
	normals:            gpu.Texture,
	albedos:            gpu.Texture,
	weights:            [2]gpu.Texture, // shares of the material's layers, only with a material
	material:           ^Material, // owned by the caller
	sampler:            gpu.Sampler, // for the material
	plane:              [3][3]f64, // east, north and up of the material's textures
	layers:             gpu.Buffer_Slice, // of this frame
	scratch:            gpu.Buffer,
	map_values:         gpu.Buffer, // owned by the maps in the settings; empty without them
	indices:            gpu.Buffer,
	index_count:        int,
	gen_height:         gpu.Compute_Pipeline,
	gen_surface_height: gpu.Compute_Pipeline,
	gen_surface:        gpu.Compute_Pipeline,
	pipeline:           gpu.Render_Pipeline,
	shadow_pipeline:    gpu.Render_Pipeline, // only with shadows on
}

@(private)
terrain_init :: proc(t: ^Terrain, settings: Settings) -> bool {
	planet.init(&t.planet, make_ground(settings))
	with_maps := len(t.planet.ground.maps) > 0
	if with_maps do t.map_values = settings.maps.values
	generator := with_maps ? "terrain_gen_maps" : settings.procedural ? "terrain_gen" : "terrain_gen_sea"
	if settings.water do generator = fmt.tprintf("%s_water", generator)
	if settings.material != nil do generator = fmt.tprintf("%s_layers", generator)

	tiles :: proc(label: string, size: int, format: gpu.Format) -> gpu.Texture {
		return gpu.create_texture({
			label = label, width = size, height = size, layers = planet.TILE_COUNT,
			format = format, usage = {.Sampled, .Storage},
		})
	}
	t.heights = tiles("terrain heights", planet.QUADS + 1, .RG32F)
	t.normals = tiles("terrain normals", TEXELS, .RGB10A2)
	t.albedos = tiles("terrain albedo", TEXELS, .RGBA8)
	if settings.material != nil {
		t.material = settings.material
		t.sampler = gpu.create_tiling_sampler()
		for &w in t.weights do w = tiles("terrain layers", WEIGHT_TEXELS, .RGBA8)
	}
	t.scratch = gpu.create_buffer("terrain scratch", BORDER * BORDER * size_of(f32) * MAX_BATCH, false)

	Q :: planet.QUADS
	t.index_count = Q * Q * 6 + 4 * Q * 6
	t.indices = gpu.create_buffer("terrain indices", t.index_count * size_of(u16), true)
	out := ([^]u16)(t.indices.mapped)
	n := 0
	for y in 0 ..< Q {
		for x in 0 ..< Q {
			a := u16(y * (Q + 1) + x)
			b, c, d := a + 1, a + Q + 1, a + Q + 2
			// The b-c diagonal must match the parent edges in terrain_gen.slang.
			for i in ([6]u16{a, b, c, b, d, c}) {
				out[n] = i
				n += 1
			}
		}
	}

	// Skirts: walk the edge counter-clockwise, facing outwards.
	for k in 0 ..< 4 * Q {
		edge :: proc(k: int) -> u16 {
			along := k % Q
			switch (k / Q) % 4 {
			case 0: return u16(along)
			case 1: return u16(along * (Q + 1) + Q)
			case 2: return u16(Q * (Q + 1) + Q - along)
			}
			return u16((Q - along) * (Q + 1))
		}
		a, b := edge(k), edge(k + 1)
		sa, sb := u16((Q + 1) * (Q + 1) + k), u16((Q + 1) * (Q + 1) + (k + 1) % (4 * Q))
		for i in ([6]u16{b, a, sa, b, sa, sb}) {
			out[n] = i
			n += 1
		}
	}
	assert(n == t.index_count)

	t.gen_height = gpu.create_compute_pipeline(generator, "gen_height", {11, 11, 1}) or_return
	t.gen_surface_height = gpu.create_compute_pipeline(generator, "gen_surface_height", {8, 8, 1}) or_return
	t.gen_surface = gpu.create_compute_pipeline(generator, "gen_surface", {8, 8, 1}) or_return
	t.pipeline = gpu.create_render_pipeline({
		shader      = fmt.tprintf("terrain_a%d_s%d_m%d", int(settings.atmosphere), int(settings.shadows), int(settings.material != nil)),
		vertex      = "vertex_main",
		fragment    = "fragment_main",
		color       = .RGBA16F,
		depth       = .D32F,
		depth_write = true,
		cull        = .Back,
	}) or_return
	if settings.shadows {
		t.shadow_pipeline = gpu.create_render_pipeline({
			shader      = "terrain_shadow",
			vertex      = "vertex_main",
			depth       = .D32F,
			depth_write = true,
		}) or_return
	}
	return true
}

@(private)
terrain_destroy :: proc(t: ^Terrain) {
	planet.destroy(&t.planet)
	gpu.destroy_texture(&t.heights)
	gpu.destroy_texture(&t.normals)
	gpu.destroy_texture(&t.albedos)
	for &w in t.weights do gpu.destroy_texture(&w)
	if t.sampler.native != nil do gpu.destroy_sampler(&t.sampler)
	gpu.destroy_buffer(&t.scratch)
	gpu.destroy_buffer(&t.indices)
	gpu.destroy_compute_pipeline(&t.gen_height)
	gpu.destroy_compute_pipeline(&t.gen_surface_height)
	gpu.destroy_compute_pipeline(&t.gen_surface)
	gpu.destroy_render_pipeline(&t.pipeline)
	gpu.destroy_render_pipeline(&t.shadow_pipeline)
	t^ = {}
}

@(private)
terrain_update :: proc(t: ^Terrain, w: ^Water, view: ^planet.View) {
	planet.update(&t.planet, view)
	count := len(t.planet.new_tiles)
	if count == 0 do return
	// Same order as the declarations in shaders/terrain_gen.slang.
	buffers: [dynamic; 5]gpu.Buffer_Slice
	if len(t.planet.ground.maps) > 0 do append(&buffers, upload_map_set(&t.planet.ground), gpu.Buffer_Slice{buffer = t.map_values})
	append(&buffers, gpu.upload_slice(t.planet.new_tiles[:]), gpu.Buffer_Slice{buffer = t.scratch})
	textures: [dynamic; 7]gpu.Texture
	append(&textures, t.heights, t.normals, t.albedos)
	if w.levels.native != nil do append(&textures, w.levels, w.flows)
	if t.material != nil {
		append(&buffers, gpu.Buffer_Slice{buffer = t.material.rules})
		append(&textures, t.weights[0], t.weights[1])
	}
	b := gpu.Bindings {
		buffers  = buffers[:],
		textures = textures[:],
	}
	gpu.begin_compute("terrain tiles")
	gpu.dispatch(t.gen_height, b, {3, 3, count})
	gpu.dispatch(t.gen_surface_height, b, {(BORDER + 7) / 8, (BORDER + 7) / 8, count})
	gpu.dispatch(t.gen_surface, b, {(TEXELS + 7) / 8, (TEXELS + 7) / 8, count})
	gpu.end_compute()
}

// Draws the terrain that can shadow cascade `i` into the open shadow pass.
@(private)
terrain_draw_cascade :: proc(t: ^Terrain, frame: gpu.Buffer_Slice, cascade: Cascade, i: int) {
	cascade := cascade
	casters := t.planet.casters[i][:]
	if len(casters) == 0 do return
	gpu.draw_indexed_u16(t.shadow_pipeline, {
		buffers  = {frame, gpu.upload_slice(casters), gpu.upload(&cascade)},
		textures = {t.heights},
	}, t.indices, t.index_count, len(casters))
}

@(private)
terrain_draw :: proc(r: ^Renderer, frame: gpu.Buffer_Slice) {
	profile.zone("terrain draw")
	t := &r.terrain
	if len(t.planet.draws) == 0 do return // or only deep sea
	// Same order as the declarations in shaders/terrain.slang.
	buffers: [dynamic; 4]gpu.Buffer_Slice
	textures: [dynamic; 11]gpu.Texture
	append(&buffers, frame, gpu.upload_slice(t.planet.draws[:]))
	append(&textures, t.heights, t.normals, t.albedos)
	if r.settings.shadows {
		append(&buffers, gpu.upload(&r.shadows.cascades))
		append(&textures, r.shadows.map_, r.shadows.range)
	}
	if r.settings.atmosphere do append(&textures, r.atmosphere.transmittance, r.atmosphere.multi)
	if t.material != nil {
		append(&buffers, t.layers)
		append(&textures, t.weights[0], t.weights[1], t.material.colors, t.material.details)
	}
	samplers := [2]gpu.Sampler{r.sampler, t.sampler}
	gpu.draw_indexed_u16(t.pipeline, {
		buffers  = buffers[:],
		textures = textures[:],
		samplers = samplers[:t.material != nil ? 2 : 1],
	}, t.indices, t.index_count, len(t.planet.draws))
}
