package render

import "../gpu"
import "core:fmt"

// The G-buffer, and the pass that lights it. Everything that decides how bright a pixel
// is comes together here, once per pixel.

// What to show instead of the finished picture.
Debug_View :: enum u32 { // the order matches shaders/lighting.slang
	None,
	Sunlight,      // direct light on surfaces
	Skylight,      // light of the sky on surfaces
	Transmittance, // of the air up to the first surface, or out to space
	Rayleigh,      // light scattered once by air
	Mie,           // light scattered once by aerosols
	Multiple,      // light scattered more than once
	Air,           // aerial perspective: left the light it adds, right what it lets through
	Cascades,
	Shadow_Map,    // `debug_layer` says which
	Exposure,      // luminance in stops, and its histogram
	Tables,        // of the atmosphere and the sky light
	Albedo,
	Normals,
	Roughness,
	Occlusion,
	Sun_Visible,   // after all shadows
	Bounced,       // indirect light on surfaces: right what the surroundings add, left what they take away
	Weather_Map,   // around the camera, north up: cover, rain, fog, wetness, snow and wind
	Clouds,        // left how much they let through, right how far they are
	Fog,           // left the light it adds, right what it lets through
	Probes,        // of indirect light, as balls; `debug_layer` picks the grid
	Relief,        // light that the ground sends up, as the probes see it
	// From here on, textures between the passes; see inspect.slang.
	Motion,        // since the last frame: colour is the direction, brightness the length
	Trust,         // black where the last frame showed something else
	Near_Occlusion, // left before the spatial filter, right after it
	Bent_Normals,  // where most of the open part is
	Depth_Pyramid, // `debug_layer` says which level
	Focus,         // red what is blurred in front of the focus, blue-green behind it
	// These are in lighting.slang again.
	Reflection_Source, // of what shines: red a mirror, green the picture, blue a probe, yellow the maps of the ground, dark the sky
	Reflection_Probes, // their volumes, and a ball at each; `debug_layer` says how rough
	Crowd_Levels,  // of detail of a crowd, from red for the finest over green to violet; dark where two change over
	Crowd_Chunks,  // what the GPU looks at together
	Farthest_Depth, // what a crowd is hidden by; `debug_layer` says which level. See inspect.slang
	Metal,         // white for metals, grey for what lets light through
	Shading_Model, // a colour for each; dark for the plain one
	Special,       // what the model gets beyond colour, normal and roughness
	Emissive,
	Wrong_Numbers, // red where a surface cannot be, yellow where its light cannot
	// Of the ground; see terrain.slang. Everything else is dark.
	Ground_Levels, // of detail, a colour for each; dark lines around patches
	Ground_Triangles,
	Ground_Height, // a line every 10 metres, a strong one every 100
	Ground_Slope,  // green up to 20 degrees, yellow, red from 45
	Ground_Layers, // how many of the auto material are read: one blue, two green, three red
	Ground_Weights, // of the layer `debug_layer`
	// Of pictures that are streamed; see picture_view in lighting_common.slang. What reads none of them is dark.
	Picture_Sharpness, // green as sharp as it would like to be, yellow one mip coarser, orange two, red more, violet nothing there
	Picture_Wanted, // which mip would be right, a colour for each, from red for the finest
	Picture_Shown, // which one is read
	Picture_Pages, // a colour for each page, with a line around it
	Picture_Pool,  // the pages as they lie in memory; `debug_layer` says which layer. See inspect.slang
}

// The first and the last view that the ground draws itself.
GROUND_VIEWS :: [2]Debug_View{.Ground_Levels, .Ground_Weights}

PICTURE_VIEWS :: [2]Debug_View{.Picture_Sharpness, .Picture_Pool}

// These are shown as they are, without exposure and tone mapping.
@(private)
RAW_VIEWS :: bit_set[Debug_View]{.Transmittance, .Shadow_Map, .Exposure, .Albedo, .Normals, .Roughness, .Occlusion, .Sun_Visible, .Weather_Map, .Clouds, .Motion, .Trust, .Near_Occlusion, .Bent_Normals, .Depth_Pyramid, .Focus, .Reflection_Source, .Crowd_Levels, .Crowd_Chunks, .Farthest_Depth, .Metal, .Shading_Model, .Special, .Wrong_Numbers, .Ground_Levels, .Ground_Triangles, .Ground_Height, .Ground_Slope, .Ground_Layers, .Ground_Weights, .Picture_Sharpness, .Picture_Wanted, .Picture_Shown, .Picture_Pages, .Picture_Pool}

@(private)
Lighting :: struct {
	colors:      gpu.Texture, // rgb: square root of the albedo, a: occlusion
	normals:     gpu.Texture, // xy: normal, z: roughness, w: kind of surface
	sun_visible: gpu.Texture, // only with outdoor light
	find_sun:    gpu.Compute_Pipeline, // only with outdoor light
	light:       gpu.Compute_Pipeline,
	debug:       gpu.Compute_Pipeline, // made when first needed
	local:       gpu.Compute_Pipeline, // the same with mirrors and probes in the world
	debug_local: gpu.Compute_Pipeline,
	extra, glow: gpu.Texture, // see Special in shaders/material_models.slang; only once something needed them
	special:     bool, // they hold something in this frame
	models:      gpu.Compute_Pipeline, // the light for them; knows of mirrors and probes, too
	debug_models: gpu.Compute_Pipeline,
}

@(private)
GBUFFER_COLORS  :: gpu.Format.RGBA8
@(private)
GBUFFER_NORMALS :: gpu.Format.RGB10A2

@(private)
lighting_init :: proc(l: ^Lighting, s: Settings) -> bool {
	l.light = gpu.create_compute_pipeline(lighting_shader(s, false, ""), "light", {8, 8, 1}) or_return
	if s.outdoors do l.find_sun = gpu.create_compute_pipeline(s.weather ? "sun_shadows_weather" : "sun_shadows", "find_sun", {8, 8, 1}) or_return
	return true
}

// The variant that knows of the features that are on.
@(private)
lighting_shader :: proc(s: Settings, debug: bool, more: string) -> string {
	if !s.outdoors do return "lighting_unlit"
	return fmt.tprintf("lighting%s%s%s%s%s", debug ? "_debug" : "", s.weather ? "_weather" : "", s.indirect ? "_indirect" : "", s.occlusion ? "_occlusion" : "", more)
}

@(private)
lighting_resize :: proc(l: ^Lighting, width, height: int, outdoors: bool) {
	lighting_free_targets(l)
	l.colors = gpu.create_texture({label = "G-buffer", width = width, height = height, format = GBUFFER_COLORS, usage = {.Sampled, .Target}})
	l.normals = gpu.create_texture({label = "G-buffer", width = width, height = height, format = GBUFFER_NORMALS, usage = {.Sampled, .Target}})
	if outdoors do l.sun_visible = gpu.create_texture({label = "sun shadows", width = width, height = height, format = .R8, usage = {.Sampled, .Storage}})
}

@(private)
lighting_free_targets :: proc(l: ^Lighting) {
	gpu.destroy_texture(&l.colors)
	gpu.destroy_texture(&l.normals)
	gpu.destroy_texture(&l.sun_visible)
	gpu.destroy_texture(&l.extra)
	gpu.destroy_texture(&l.glow)
}

@(private)
lighting_destroy :: proc(l: ^Lighting) {
	lighting_free_targets(l)
	gpu.destroy_compute_pipeline(&l.find_sun)
	gpu.destroy_compute_pipeline(&l.light)
	gpu.destroy_compute_pipeline(&l.debug)
	gpu.destroy_compute_pipeline(&l.local)
	gpu.destroy_compute_pipeline(&l.debug_local)
	gpu.destroy_compute_pipeline(&l.models)
	gpu.destroy_compute_pipeline(&l.debug_models)
	l^ = {}
}

@(private)
lighting_draw :: proc(r: ^Renderer, frame, air, shadows: gpu.Buffer_Slice, camera: [3]f64) {
	l := &r.lighting
	size := [3]int{groups(r.scene.desc.width), groups(r.scene.desc.height), 1}
	if !r.settings.outdoors {
		gpu.begin_compute("lighting")
		gpu.dispatch(l.light, {{frame}, {r.depth, l.colors, l.normals, r.scene}, {r.sampler}}, size)
		gpu.end_compute()
		return
	}
	gpu.begin_compute("sun shadows")
	maps := r.shadows.maps.native != nil ? r.shadows.maps : r.sky_light.mirror // any array will do when there are none
	w, c := &r.weather, &r.clouds
	weather := r.settings.weather
	samplers := [2]gpu.Sampler{r.sampler, r.tiling}
	find_buffers := [?]gpu.Buffer_Slice{frame, shadows, w.constants}
	find_textures := [?]gpu.Texture{r.depth, l.normals, maps, l.sun_visible, c.depths, w.map_}
	gpu.dispatch(l.find_sun, {find_buffers[:weather ? 3 : 2], find_textures[:weather ? 6 : 4], samplers[:weather ? 2 : 1]}, size)
	gpu.end_compute()

	local, debug := with_local(r) || l.special, r.debug != .None
	p := l.light
	if l.special do p = need(debug ? &l.debug_models : &l.models, lighting_shader(r.settings, debug, "_models"), "light")
	else if local || debug do p = need(debug ? (local ? &l.debug_local : &l.debug) : &l.local, lighting_shader(r.settings, debug, local ? "_local" : ""), "light")
	a, s := &r.atmosphere, &r.sky_light
	// Same order as the declarations in shaders/lighting.slang; the last ones are for debug views.
	samplers_of_light := samplers[:1]
	buffers: [dynamic; 9]gpu.Buffer_Slice
	textures: [dynamic; 40]gpu.Texture
	append(&buffers, frame, air, gpu.Buffer_Slice{buffer = r.exposure.state}, gpu.Buffer_Slice{buffer = s.harmonics})
	append(&textures, r.depth, l.colors, l.normals, r.scene, l.sun_visible, a.transmittance, a.multiple, a.irradiance, a.sky_view,
		s.mirror, a.light, a.through)
	if weather {
		append(&buffers, w.constants)
		last := l.colors
		if t := &r.temporal; t.motion.native != nil do last = own_filter(r.settings) ? t.resolved[t.current] : r.upscaling.large
		if last.native == nil do last = l.colors
		append(&textures, c.history[c.current][0], c.history[c.current][1], w.map_, c.detail, r.fog.sum, last)
		if t := &r.temporal; t.motion.native != nil do append(&textures, t.motion, t.doubt)
		else do append(&textures, l.colors, l.colors)
		samplers_of_light = samplers[:2]
	}
	if with_pyramid(r.settings) do append(&textures, r.occlusion.pyramid)
	if r.settings.occlusion do append(&textures, r.occlusion.out)
	if r.settings.indirect {
		n := &r.indirect
		append(&buffers, n.constants)
		append(&textures, n.heights, n.probes[0], n.probes[1], n.probes[2], n.light)
		samplers_of_light = samplers[:2]
	}
	if local {
		rf, any := &r.reflections, s.mirror // any array will do for what is not there
		append(&buffers, reflections_constants(r, camera))
		append(&textures, rf.planar.native != nil ? rf.planar : any, rf.planar_far.native != nil ? rf.planar_far : any, rf.light.native != nil ? rf.light : any)
		samplers_of_light = samplers[:2]
	}
	if l.special do append(&textures, l.extra, l.glow)
	if debug {
		append(&buffers, shadows, gpu.Buffer_Slice{buffer = r.exposure.histogram})
		append(&textures, maps)
	}
	gpu.begin_compute("lighting")
	gpu.dispatch(p, {buffers[:], textures[:], samplers_of_light}, size)
	gpu.end_compute()
}
