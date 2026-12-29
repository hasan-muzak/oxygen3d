package render

import "../gpu"
import "core:math"
import "core:math/linalg"

// Light of the sky on surfaces. When the sun or the camera has moved noticeably, a
// small picture of the sky is taken again and turned into nine numbers for matt surfaces
// at once, and into blurred copies for shiny ones over the next frames.

// These match shaders/lighting_common.slang.
@(private)
MIRROR_LAYERS :: 6
@(private)
HARMONICS :: 9

@(private)
Sky_Light :: struct {
	around:     gpu.Texture,
	mirror:     gpu.Texture,
	harmonics:  gpu.Buffer,
	look_around, project, blur: gpu.Compute_Pipeline,
	quality:    Quality_Settings,

	// What the picture was taken for.
	sun, up:    [3]f64,
	height:     f64,
	version:    int,
	valid:      bool,
	next_layer: int, // blurred copy whose turn it is
	old_layers: int, // copies that have not seen the latest sky
}

@(private)
sky_light_init :: proc(s: ^Sky_Light, q: Quality_Settings, weather: bool) -> bool {
	s.quality = q
	s.around = gpu.create_texture({label = "sky light", width = q.mirror, height = q.mirror, format = .RGBA16F, usage = {.Sampled, .Storage}})
	s.mirror = gpu.create_texture({label = "sky light", width = q.mirror, height = q.mirror, layers = MIRROR_LAYERS, format = .RGBA16F, usage = {.Sampled, .Storage}})
	s.harmonics = gpu.create_buffer("sky light", HARMONICS * size_of([4]f32), false)
	s.look_around = gpu.create_compute_pipeline(weather ? "sky_light_weather" : "sky_light", "look_around", {8, 8, 1}) or_return
	s.project = gpu.create_compute_pipeline(weather ? "sky_light_weather" : "sky_light", "project", {1, 1, 1}) or_return
	s.blur = gpu.create_compute_pipeline(weather ? "sky_light_weather" : "sky_light", "blur", {8, 8, 1}) or_return
	return true
}

@(private)
sky_light_destroy :: proc(s: ^Sky_Light) {
	gpu.destroy_texture(&s.around)
	gpu.destroy_texture(&s.mirror)
	gpu.destroy_buffer(&s.harmonics)
	for p in ([]^gpu.Compute_Pipeline{&s.look_around, &s.project, &s.blur}) do gpu.destroy_compute_pipeline(p)
	s^ = {}
}

@(private)
sky_light_update :: proc(s: ^Sky_Light, r: ^Renderer, frame, constants: gpu.Buffer_Slice, sun, up: [3]f64, height: f64) {
	a := &r.atmosphere
	weather := r.settings.weather
	// Light changes fastest around sunrise and sunset, so there a smaller step counts.
	mu := linalg.dot(sun, up)
	step := math.to_radians(math.lerp(0.05, 0.4, clamp(mu * 3, 0, 1)))
	fresh := !s.valid
	stale := fresh || s.version != a.version || linalg.length(sun - s.sun) > step || linalg.length(up - s.up) > step ||
	         abs(height - s.height) > max(20, s.height * 0.05) ||
	         weather && (r.frame % 4 == 0 || r.weather.jumped || linalg.length(r.weather.drift_step) > 5) // clouds never stand still
	// The light on surfaces follows at once. The rough copies for reflections take turns, one
	// per frame, until each has seen the latest sky.
	if stale do s.old_layers = MIRROR_LAYERS
	if s.old_layers == 0 do return

	Capture :: struct { info: [4]f32 }
	run :: proc(s: ^Sky_Light, r: ^Renderer, p: gpu.Compute_Pipeline, frame, constants: gpu.Buffer_Slice, info: [4]f32, groups: [3]int, taking: bool) {
		capture := Capture{info}
		a, w, c := &r.atmosphere, &r.weather, &r.clouds
		// Never bind the picture for reading while it is written.
		around, out := s.around, a.sky_view
		if taking do around, out = a.multiple, s.around
		buffers: [dynamic; 5]gpu.Buffer_Slice
		textures: [dynamic; 10]gpu.Texture
		samplers: [dynamic; 2]gpu.Sampler
		append(&buffers, frame, constants)
		if r.settings.weather {
			append(&buffers, w.constants)
			append(&textures, w.map_, c.shape, c.detail, c.depths)
			append(&samplers, r.tiling)
		}
		append(&buffers, gpu.upload(&capture), gpu.Buffer_Slice{buffer = s.harmonics})
		append(&textures, a.transmittance, a.multiple, a.irradiance, around, out, s.mirror)
		append(&samplers, r.sampler)
		gpu.dispatch(p, {buffers[:], textures[:], samplers[:]}, groups)
	}
	gpu.begin_compute("sky light")
	size := [3]int{groups(s.quality.mirror), groups(s.quality.mirror), 1}
	if stale {
		s.sun, s.up, s.height, s.version, s.valid = sun, up, height, a.version, true
		run(s, r, s.look_around, frame, constants, {0, 0, f32(s.quality.sky_steps), 0}, size, true)
		// Passing clouds must not show as steps.
		blend: f32 = weather && !fresh && !r.weather.jumped ? 0.35 : 1
		run(s, r, s.project, frame, constants, {0, 0, 0, blend}, {1, 1, 1}, false)
	}
	for _ in 0 ..< (fresh ? MIRROR_LAYERS : 1) {
		run(s, r, s.blur, frame, constants, {f32(s.next_layer) / (MIRROR_LAYERS - 1), f32(s.quality.mirror_samples), 0, 0}, size, false)
		s.next_layer = (s.next_layer + 1) % MIRROR_LAYERS
		s.old_layers -= 1
	}
	gpu.end_compute()
}
