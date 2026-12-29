package render

import "../gpu"

// Anti-aliasing and upscaling from several jittered frames.
@(private)
Temporal :: struct {
	upscaler:       gpu.Upscaler,
	lit:            gpu.Texture, // scene with atmosphere and exposure, render size
	motion:         gpu.Texture,
	resolved:       gpu.Texture, // output size
	build_motion:   gpu.Compute_Pipeline,
	composite:      gpu.Render_Pipeline,
	previous:       matrix[4, 4]f32,
	previous_eye:   [3]f64,
	restart:        bool, // the last frame is no use as history
}

@(private)
temporal_init :: proc(t: ^Temporal, atmosphere: bool) -> bool {
	t.build_motion = gpu.create_compute_pipeline("motion", "build_motion", {8, 8, 1}) or_return
	t.composite = gpu.create_render_pipeline({
		shader   = atmosphere ? "composite" : "composite_plain",
		vertex   = "vertex_main",
		fragment = "fragment_main",
		color    = .RGBA16F,
	}) or_return
	return true
}

@(private)
temporal_resize :: proc(t: ^Temporal, width, height, out_width, out_height: int) -> bool {
	temporal_free_targets(t)
	t.lit = gpu.create_texture({label = "lit", width = width, height = height, format = .RGBA16F, usage = {.Sampled, .Target}})
	t.motion = gpu.create_texture({label = "motion", width = width, height = height, format = .RG16F, usage = {.Sampled, .Storage}})
	t.resolved = gpu.create_texture({
		label = "resolved", width = out_width, height = out_height, format = .RGBA16F, usage = {.Sampled, .Storage, .Target},
	})
	t.upscaler = gpu.create_upscaler(t.lit, .D32F, t.motion, t.resolved) or_return
	t.restart = true
	return true
}

@(private)
temporal_free_targets :: proc(t: ^Temporal) {
	gpu.destroy_upscaler(&t.upscaler)
	gpu.destroy_texture(&t.lit)
	gpu.destroy_texture(&t.motion)
	gpu.destroy_texture(&t.resolved)
}

@(private)
temporal_destroy :: proc(t: ^Temporal) {
	temporal_free_targets(t)
	gpu.destroy_compute_pipeline(&t.build_motion)
	gpu.destroy_render_pipeline(&t.composite)
	t^ = {}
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
