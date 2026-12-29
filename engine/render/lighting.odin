package render

import "../gpu"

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
}

// These are shown as they are, without exposure and tone mapping.
@(private)
RAW_VIEWS :: bit_set[Debug_View]{.Transmittance, .Shadow_Map, .Exposure, .Albedo, .Normals, .Roughness, .Occlusion, .Sun_Visible}

@(private)
Lighting :: struct {
	colors:      gpu.Texture, // rgb: square root of the albedo, a: occlusion
	normals:     gpu.Texture, // xy: normal, z: roughness, w: kind of surface
	sun_visible: gpu.Texture, // only with outdoor light
	find_sun:    gpu.Compute_Pipeline, // only with outdoor light
	light:       gpu.Compute_Pipeline,
	debug:       gpu.Compute_Pipeline, // made when first needed
}

@(private)
GBUFFER_COLORS  :: gpu.Format.RGBA8
@(private)
GBUFFER_NORMALS :: gpu.Format.RGB10A2

@(private)
lighting_init :: proc(l: ^Lighting, outdoors: bool) -> bool {
	l.light = gpu.create_compute_pipeline(outdoors ? "lighting" : "lighting_unlit", "light", {8, 8, 1}) or_return
	if outdoors do l.find_sun = gpu.create_compute_pipeline("sun_shadows", "find_sun", {8, 8, 1}) or_return
	return true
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
}

@(private)
lighting_destroy :: proc(l: ^Lighting) {
	lighting_free_targets(l)
	gpu.destroy_compute_pipeline(&l.find_sun)
	gpu.destroy_compute_pipeline(&l.light)
	gpu.destroy_compute_pipeline(&l.debug)
	l^ = {}
}

@(private)
lighting_draw :: proc(r: ^Renderer, frame, air, shadows: gpu.Buffer_Slice) {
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
	gpu.dispatch(l.find_sun, {{frame, shadows}, {r.depth, l.normals, maps, l.sun_visible}, {r.sampler}}, size)
	gpu.end_compute()

	p := l.light
	if r.debug != .None {
		if l.debug.native == nil do l.debug, _ = gpu.create_compute_pipeline("lighting_debug", "light", {8, 8, 1})
		if l.debug.native != nil do p = l.debug
	}
	a, s := &r.atmosphere, &r.sky_light
	// Same order as the declarations in shaders/lighting.slang; the last ones are for debug views.
	buffers := [?]gpu.Buffer_Slice{frame, air, {buffer = r.exposure.state}, {buffer = s.harmonics}, shadows, {buffer = r.exposure.histogram}}
	textures := [?]gpu.Texture {
		r.depth, l.colors, l.normals, r.scene, l.sun_visible, a.transmittance, a.multiple, a.irradiance, a.sky_view,
		s.mirror, a.light, a.through, maps,
	}
	plain := p.native == l.light.native
	gpu.begin_compute("lighting")
	gpu.dispatch(p, {buffers[:plain ? 4 : 6], textures[:plain ? 12 : 13], {r.sampler}}, size)
	gpu.end_compute()
}
