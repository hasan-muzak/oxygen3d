package render

import "../gpu"
import "core:fmt"

// How several jittered frames become one image, anti-aliased and upscaled.
Anti_Aliasing :: enum {
	Off,
	FXAA,     // smooths edges of the finished picture; nothing is remembered
	Temporal, // our own filter: cheap, works everywhere
	Vendor,   // the platform's upscaler, MetalFX on Apple: costs several times more
}

// See shaders/motion.slang for what is in it.
@(private)
MOTION :: gpu.Format.RG16F

// What the camera saw last, and what may be kept of it. Every renderer has its own, so two views
// never share a history.
Past :: struct {
	view_proj: matrix[4, 4]f32, // relative to the camera, without jitter
	eye:       [3]f64, // planet-centred, so there is no origin that could move
	fov_y:     f64,
	wind:      [4]f32,
	known:     bool,
}

// Whether the last picture says nothing about this one. Turning is no reason: what was out of view is found
// out for every pixel. `above` is the height over the ground.
view_is_cut :: proc "contextless" (p: Past, c: Camera, above: f64) -> bool {
	if !p.known || c.cut || p.fov_y <= 0 do return true
	d := c.position - p.eye
	zoom := c.fov_y / p.fov_y
	return d.x * d.x + d.y * d.y + d.z * d.z > max(100, above * 0.5) * max(100, above * 0.5) || zoom > 1.5 || zoom < 1 / 1.5
}

// Whether things that move by themselves write how.
@(private)
with_moving :: proc(s: Settings) -> bool {
	return s.scatter && s.weather && with_history(s)
}

@(private)
with_history :: proc(s: Settings) -> bool {
	return s.anti_aliasing == .Temporal || s.anti_aliasing == .Vendor
}

@(private)
Temporal :: struct {
	upscaler:       gpu.Upscaler,
	motion:         gpu.Texture,
	moved:          gpu.Texture, // what things that move by themselves add to that of the camera
	moving:         bool,
	trust:          gpu.Texture, // where the last picture showed the same thing
	depth_before:   gpu.Texture, // changes places with the one of the renderer
	resolved:       [2]gpu.Texture, // output size; the second is only used by our filter
	current:        int,         // which one the last frame went to
	resolve:        gpu.Compute_Pipeline,
	mode:           Anti_Aliasing,
	build_motion:   gpu.Compute_Pipeline,
	restart:        bool, // the last frame is no use as history
}

@(private)
temporal_init :: proc(t: ^Temporal, s: Settings) -> bool {
	mode := s.anti_aliasing
	t.mode = mode
	t.moving = with_moving(s)
	if mode == .Temporal do t.resolve = gpu.create_compute_pipeline("temporal", "resolve", {8, 8, 1}) or_return
	t.build_motion = gpu.create_compute_pipeline(fmt.tprintf("motion%s%s", t.moving ? "_moving" : "", s.weather ? "_weather" : ""), "build_motion", {8, 8, 1}) or_return
	return true
}

// The history has the size of the output, so it survives a change of the resolution inside.
@(private)
temporal_resize :: proc(t: ^Temporal, scene: gpu.Texture, out_width, out_height: int) -> bool {
	temporal_free_inputs(t)
	t.motion = gpu.create_texture({label = "motion", width = scene.desc.width, height = scene.desc.height, format = MOTION, usage = {.Sampled, .Storage}})
	if t.moving do t.moved = gpu.create_texture({label = "motion", width = scene.desc.width, height = scene.desc.height, format = MOTION, usage = {.Sampled, .Target}})
	t.trust = gpu.create_texture({label = "motion", width = scene.desc.width, height = scene.desc.height, format = .R8, usage = {.Sampled, .Storage}})
	if t.mode == .Temporal && t.resolved[0].desc.width == out_width && t.resolved[0].desc.height == out_height do return true
	for &texture in t.resolved do gpu.destroy_texture(&texture)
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
temporal_free_inputs :: proc(t: ^Temporal) {
	gpu.destroy_upscaler(&t.upscaler)
	gpu.destroy_texture(&t.motion)
	gpu.destroy_texture(&t.moved)
	gpu.destroy_texture(&t.trust)
}

@(private)
temporal_destroy :: proc(t: ^Temporal) {
	temporal_free_inputs(t)
	for &texture in t.resolved do gpu.destroy_texture(&texture)
	gpu.destroy_texture(&t.depth_before)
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
	gpu.dispatch(t.resolve, {{gpu.upload(&constants), {buffer = exposure}}, {scene, depth, t.motion, t.trust, history, out}, {sampler}},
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
