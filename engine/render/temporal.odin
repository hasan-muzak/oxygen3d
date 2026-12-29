package render

import "../gpu"

// How several jittered frames become one image, anti-aliased and upscaled.
Anti_Aliasing :: enum {
	Off,
	Temporal, // our own filter: cheap, works everywhere
	Vendor,   // the platform's upscaler, MetalFX on Apple: costs several times more
}

@(private)
Temporal :: struct {
	upscaler:       gpu.Upscaler,
	motion:         gpu.Texture,
	resolved:       [2]gpu.Texture, // output size; the second is only used by our filter
	current:        int,         // which one the last frame went to
	resolve:        gpu.Compute_Pipeline,
	mode:           Anti_Aliasing,
	build_motion:   gpu.Compute_Pipeline,
	previous:       matrix[4, 4]f32,
	previous_eye:   [3]f64,
	restart:        bool, // the last frame is no use as history
}

@(private)
temporal_init :: proc(t: ^Temporal, mode: Anti_Aliasing, weather: bool) -> bool {
	t.mode = mode
	if mode == .Temporal do t.resolve = gpu.create_compute_pipeline("temporal", "resolve", {8, 8, 1}) or_return
	t.build_motion = gpu.create_compute_pipeline(weather ? "motion_weather" : "motion", "build_motion", {8, 8, 1}) or_return
	return true
}

@(private)
temporal_resize :: proc(t: ^Temporal, scene: gpu.Texture, out_width, out_height: int) -> bool {
	temporal_free_targets(t)
	t.motion = gpu.create_texture({label = "motion", width = scene.desc.width, height = scene.desc.height, format = .RG16F, usage = {.Sampled, .Storage}})
	for i in 0 ..< (t.mode == .Temporal ? 2 : 1) {
		t.resolved[i] = gpu.create_texture({
			label = "resolved", width = out_width, height = out_height, format = .RGBA16F, usage = {.Sampled, .Storage, .Target},
		})
	}
	if t.mode == .Vendor do t.upscaler = gpu.create_upscaler(scene, .D32F, t.motion, t.resolved[0]) or_return
	t.restart = true
	return true
}

@(private)
temporal_free_targets :: proc(t: ^Temporal) {
	gpu.destroy_upscaler(&t.upscaler)
	gpu.destroy_texture(&t.motion)
	for &texture in t.resolved do gpu.destroy_texture(&texture)
}

@(private)
temporal_destroy :: proc(t: ^Temporal) {
	temporal_free_targets(t)
	gpu.destroy_compute_pipeline(&t.build_motion)
	gpu.destroy_compute_pipeline(&t.resolve)
	t^ = {}
}

// Combines this frame with the ones before it and returns the result.
@(private)
temporal_resolve :: proc(t: ^Temporal, scene, depth: gpu.Texture, exposure: gpu.Buffer, sampler: gpu.Sampler, shift: [2]f32) -> gpu.Texture {
	defer t.restart = false
	if t.mode == .Vendor {
		gpu.upscale(t.upscaler, scene, depth, t.motion, t.resolved[0], shift, t.restart)
		return t.resolved[0]
	}
	history := t.resolved[t.current]
	t.current = 1 - t.current
	out := t.resolved[t.current]
	constants := [2][4]f32 {
		{f32(scene.desc.width), f32(scene.desc.height), f32(out.desc.width), f32(out.desc.height)},
		{shift.x, shift.y, t.restart ? 1 : 0, 0},
	}
	gpu.begin_compute("resolve")
	gpu.dispatch(t.resolve, {{gpu.upload(&constants), {buffer = exposure}}, {scene, depth, t.motion, history, out}, {sampler}},
		{(out.desc.width + 7) / 8, (out.desc.height + 7) / 8, 1})
	gpu.end_compute()
	return out
}

// Sample position inside the pixel for this frame, in [-0.5, 0.5].
@(private)
jitter :: proc(frame: u32, scale: f32) -> [2]f32 {
	halton :: proc(index, base: u32) -> (r: f32) {
		f: f32 = 1
		for i := index; i > 0; i /= base {
			f /= f32(base)
			r += f * f32(i % base)
		}
		return
	}
	// Lower resolutions need more samples to fill the output.
	count := clamp(u32(8 / (scale * scale) + 0.5), 8, 64)
	i := frame % count + 1
	return {halton(i, 2), halton(i, 3)} - 0.5
}
