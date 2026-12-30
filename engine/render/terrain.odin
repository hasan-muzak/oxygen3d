package render

import "../gpu"
import "../planet"
import "../profile"
import "core:fmt"

TEXELS :: 128 // surface texels along a tile edge; matches shaders/planet.slang
WEIGHT_TEXELS :: 64
BORDER :: TEXELS + 2
// Tiles generated per frame, plus the six cube faces on the first frame.
MAX_BATCH :: planet.TILES_PER_FRAME + planet.REFRESH_PER_FRAME + 6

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
	views:              gpu.Render_Pipeline, // for views of its pages, once one was asked for
	wishes:             gpu.Render_Pipeline, // asks for pages of the material
	pages:              Ground_Pages, // its layers, mixed; empty unless the settings want them
}

@(private)
terrain_init :: proc(t: ^Terrain, settings: Settings) -> bool {
	planet.init(&t.planet, make_ground(settings))
	with_maps := len(t.planet.ground.maps) > 0
	if with_maps do t.map_values = settings.maps.values
	generator := with_maps ? "terrain_gen_maps" : settings.procedural ? "terrain_gen" : "terrain_gen_flat"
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
	// One quarter after the other, so that shadow maps can draw them apart. The
	// order is that of the children in the quadtree.
	for quarter in 0 ..< 4 {
		H :: Q / 2
		x0, y0 := (quarter & 1) * H, (quarter >> 1) * H
		for y in y0 ..< y0 + H do for x in x0 ..< x0 + H {
			a := u16(y * (Q + 1) + x)
			b, c, d := a + 1, a + Q + 1, a + Q + 2
			// The b-c diagonal must match the parent edges in terrain_gen.slang.
			for i in ([6]u16{a, b, c, b, d, c}) {
				out[n] = i
				n += 1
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
			// The quad beside the edge says which quarter it belongs to.
			x, y := min(int(a) % (Q + 1), int(b) % (Q + 1)), min(int(a) / (Q + 1), int(b) / (Q + 1))
			if (x >= H ? 1 : 0) | (y >= H ? 2 : 0) != quarter do continue
			sa, sb := u16((Q + 1) * (Q + 1) + k), u16((Q + 1) * (Q + 1) + (k + 1) % (4 * Q))
			for i in ([6]u16{b, a, sa, b, sa, sb}) {
				out[n] = i
				n += 1
			}
		}
		assert(n == t.index_count / 4 * (quarter + 1))
	}
	assert(n == t.index_count)

	t.gen_height = gpu.create_compute_pipeline(generator, "gen_height", {11, 11, 1}) or_return
	t.gen_surface_height = gpu.create_compute_pipeline(generator, "gen_surface_height", {8, 8, 1}) or_return
	t.gen_surface = gpu.create_compute_pipeline(generator, "gen_surface", {8, 8, 1}) or_return
	if settings.material != nil && settings.material.pages != nil {
		t.wishes = gpu.create_render_pipeline({shader = "terrain_wish", vertex = "vertex_main", fragment = "fragment_main", depth = .D32F, depth_write = true, cull = .Back}) or_return
	}
	if settings.ground_pages && settings.material != nil && settings.material.pages != nil do ground_pages_open(&t.pages) or_return
	return terrain_pipelines(t, settings)
}

@(private)
terrain_shader :: proc(m: ^Material, side := false) -> string {
	NAMES := [3][2]string{{"terrain", "terrain_side"}, {"terrain_layers", "terrain_layers_side"}, {"terrain_pages", "terrain_pages_side"}}
	return NAMES[m == nil ? 0 : m.pages == nil ? 1 : 2][int(side)]
}

// What draws the ground. Depends on whether movement is recorded.
@(private)
terrain_pipelines :: proc(t: ^Terrain, settings: Settings) -> bool {
	gpu.destroy_render_pipeline(&t.pipeline)
	gpu.destroy_render_pipeline(&t.views) // made again when a view wants it
	t.pipeline = terrain_pipeline(settings, terrain_shader(settings.material)) or_return
	gpu.destroy_render_pipeline(&t.pages.draw)
	if t.pages.table.native != nil do t.pages.draw = terrain_pipeline(settings, "terrain_ground") or_return
	return true
}

@(private = "file")
terrain_pipeline :: proc(settings: Settings, shader: string) -> (p: gpu.Render_Pipeline, ok: bool) {
	targets := [2]gpu.Format{GBUFFER_NORMALS, MOVED}
	moving := with_moving(settings)
	return gpu.create_render_pipeline({
		shader      = shader,
		vertex      = "vertex_main",
		fragment    = "fragment_main",
		color       = GBUFFER_COLORS,
		more_colors = targets[:moving ? 2 : 1],
		untouched   = moving ? 1 : 0, // the ground stands still
		depth       = .D32F,
		depth_write = true,
		cull        = .Back,
	})
}

// What draws the ground in this frame: views of its pages have a shader of their own.
@(private)
terrain_pipeline_now :: proc(r: ^Renderer) -> gpu.Render_Pipeline {
	t := &r.terrain
	if with_ground_pages(r) && (r.debug < GROUND_VIEWS[0] || r.debug >= PICTURE_VIEWS[1]) do return t.pages.draw
	if r.debug < PICTURE_VIEWS[0] || r.debug >= PICTURE_VIEWS[1] || t.material == nil || t.material.pages == nil do return t.pipeline
	if t.views.native == nil do t.views, _ = terrain_pipeline(r.settings, "terrain_views")
	return t.views.native == nil ? t.pipeline : t.views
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
	gpu.destroy_render_pipeline(&t.views)
	gpu.destroy_render_pipeline(&t.wishes)
	if t.pages.table.native != nil do ground_pages_close(&t.pages)
	t^ = {}
}

// Generates the tiles that planet.load chose.
@(private)
terrain_update :: proc(t: ^Terrain) {
	count := len(t.planet.new_tiles)
	if count == 0 do return
	// Same order as the declarations in shaders/terrain_gen.slang.
	buffers: [dynamic; 5]gpu.Buffer_Slice
	if len(t.planet.ground.maps) > 0 do append(&buffers, upload_map_set(&t.planet.ground), gpu.Buffer_Slice{buffer = t.map_values})
	append(&buffers, gpu.upload_slice(t.planet.new_tiles[:]), gpu.Buffer_Slice{buffer = t.scratch})
	textures: [dynamic; 5]gpu.Texture
	append(&textures, t.heights, t.normals, t.albedos)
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

@(private)
terrain_draw :: proc(r: ^Renderer, frame: gpu.Buffer_Slice) {
	profile.zone("terrain draw")
	t := &r.terrain
	p := terrain_pipeline_now(r)
	terrain_draw_patches(r, p, frame, t.planet.draws[:], 0, t.index_count, p.native == t.pages.draw.native ? .Pages : .Layers)
}

// What the shader reads beside the layers themselves; see shaders/terrain.slang.
@(private)
Ground_Way :: enum {
	Layers,
	Pages,
	Wish, // for them
	Bake, // of them
}

@(private)
terrain_draw_patches :: proc(r: ^Renderer, pipeline: gpu.Render_Pipeline, frame: gpu.Buffer_Slice, patches: []planet.Patch, first, count: int, way := Ground_Way.Layers, numbers := gpu.Buffer_Slice{}) {
	t := &r.terrain
	if len(patches) == 0 do return
	// Same order as the declarations in shaders/terrain.slang.
	buffers: [dynamic; 9]gpu.Buffer_Slice
	textures: [dynamic; 11]gpu.Texture
	append(&buffers, frame, gpu.upload_slice(patches))
	append(&textures, t.heights, t.albedos, t.normals)
	samplers := [2]gpu.Sampler{r.sampler, t.sampler}
	if m := t.material; m != nil {
		append(&buffers, t.layers)
		append(&textures, t.weights[0], t.weights[1])
		if m.pages != nil {
			bind_pages(m.pages, &buffers)
			append(&textures, ..m.pages.pools[:3]) // no layer holds light
			samplers[1] = m.pages.sampler
			g := &t.pages
			switch way {
			case .Layers:
			case .Pages:
				append(&buffers, g.constants, gpu.Buffer_Slice{buffer = g.table})
				append(&textures, ..g.pools[:])
			case .Wish: append(&buffers, g.constants, gpu.Buffer_Slice{buffer = g.table}, gpu.Buffer_Slice{buffer = g.wishes[g.now]})
			case .Bake: append(&buffers, numbers, gpu.Buffer_Slice{buffer = g.late[g.now]})
			}
		} else do append(&textures, m.colors, m.details)
	}
	gpu.draw_indexed_u16(pipeline, {
		buffers  = buffers[:],
		textures = textures[:],
		samplers = samplers[:t.material != nil ? 2 : 1],
	}, t.indices, count, len(patches), first)
}

// Of the ground in the last picture; what lies behind the camera is left out, what is hidden is not.
terrain_triangles :: proc(r: ^Renderer) -> int {
	return len(r.terrain.planet.draws) * planet.QUADS * planet.QUADS * 2
}
