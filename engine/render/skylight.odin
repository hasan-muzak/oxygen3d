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
sky_light_init :: proc(s: ^Sky_Light, q: Quality_Settings) -> bool {
	s.quality = q
	s.around = gpu.create_texture({label = "sky light", width = q.mirror, height = q.mirror, format = .RGBA16F, usage = {.Sampled, .Storage}})
	s.mirror = gpu.create_texture({label = "sky light", width = q.mirror, height = q.mirror, layers = MIRROR_LAYERS, format = .RGBA16F, usage = {.Sampled, .Storage}})
	s.harmonics = gpu.create_buffer("sky light", HARMONICS * size_of([4]f32), false)
	s.look_around = gpu.create_compute_pipeline("sky_light", "look_around", {8, 8, 1}) or_return
	s.project = gpu.create_compute_pipeline("sky_light", "project", {1, 1, 1}) or_return
	s.blur = gpu.create_compute_pipeline("sky_light", "blur", {8, 8, 1}) or_return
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
sky_light_update :: proc(s: ^Sky_Light, a: ^Atmosphere, frame, constants: gpu.Buffer_Slice, sun, up: [3]f64, height: f64, sampler: gpu.Sampler) {
	// Light changes fastest around sunrise and sunset, so there a smaller step counts.
	mu := linalg.dot(sun, up)
	step := math.to_radians(math.lerp(0.05, 0.4, clamp(mu * 3, 0, 1)))
	fresh := !s.valid
	stale := fresh || s.version != a.version || linalg.length(sun - s.sun) > step || linalg.length(up - s.up) > step ||
	         abs(height - s.height) > max(20, s.height * 0.05)
	// The light on surfaces follows at once. The rough copies for reflections take turns, one
	// per frame, until each has seen the latest sky.
	if stale do s.old_layers = MIRROR_LAYERS
	if s.old_layers == 0 do return

	Capture :: struct { info: [4]f32 }
	run :: proc(s: ^Sky_Light, a: ^Atmosphere, p: gpu.Compute_Pipeline, frame, constants: gpu.Buffer_Slice, info: [4]f32, groups: [3]int, sampler: gpu.Sampler, taking: bool) {
		capture := Capture{info}
		// Never bind the picture for reading while it is written.
		around, out := s.around, a.sky_view
		if taking do around, out = a.multiple, s.around
		gpu.dispatch(p, {
			{frame, constants, gpu.upload(&capture), {buffer = s.harmonics}},
			{a.transmittance, a.multiple, a.irradiance, around, out, s.mirror}, {sampler},
		}, groups)
	}
	gpu.begin_compute("sky light")
	size := [3]int{groups(s.quality.mirror), groups(s.quality.mirror), 1}
	if stale {
		s.sun, s.up, s.height, s.version, s.valid = sun, up, height, a.version, true
		run(s, a, s.look_around, frame, constants, {0, 0, f32(s.quality.sky_steps), 0}, size, sampler, true)
		run(s, a, s.project, frame, constants, {}, {1, 1, 1}, sampler, false)
	}
	for _ in 0 ..< (fresh ? MIRROR_LAYERS : 1) {
		run(s, a, s.blur, frame, constants, {f32(s.next_layer) / (MIRROR_LAYERS - 1), f32(s.quality.mirror_samples), 0, 0}, size, sampler, false)
		s.next_layer = (s.next_layer + 1) % MIRROR_LAYERS
		s.old_layers -= 1
	}
	gpu.end_compute()
}
