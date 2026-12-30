package render

import "../gpu"
import "core:fmt"

// How edges become smooth. A temporal upscaler of the platform does this itself and takes the place of whatever is chosen.
Anti_Aliasing :: enum {
	Off,
	FXAA,     // blurs along edges of the finished picture; nothing is remembered
	SMAA,     // finds the lines behind the stairs of the finished picture: sharper, costs more
	Temporal, // our own filter over several jittered frames, which also upscales: cheap, works everywhere
}

// See shaders/motion.slang for what is in it.
@(private)
MOTION :: gpu.Format.RG16F

// What a thing writes about its own movement: that in xy, how far away it was in z (0 if it did not move), and 1 in w
// when it was not there or somewhere else entirely.
@(private)
MOVED :: gpu.Format.RGBA16F

// What the camera saw last, and what may be kept of it. Every renderer has its own, so two views
// never share a history.
Past :: struct {
	view_proj: matrix[4, 4]f32, // relative to the camera, without jitter
	eye:       [3]f64, // planet-centred, so there is no origin that could move
	fov_y:     f64,
	wind:      [4]f32,
	gusts:     [4]f32,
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
	return ((s.scatter || with_grass(s)) && s.weather || with_things(s) || with_crowd(s)) && with_history(s)
}

// Whether pictures are put together from several frames, by whatever filter.
with_history :: proc(s: Settings) -> bool {
	return s.anti_aliasing == .Temporal || upscales(s, .Temporal)
}

// Whether that is our own filter. Two of them would only blur each other's work.
@(private)
own_filter :: proc(s: Settings) -> bool {
	return s.anti_aliasing == .Temporal && !upscales(s, .Temporal)
}

// Whether an upscaler of the platform of this kind is in use.
@(private)
upscales :: proc(s: Settings, kind: gpu.Upscaler_Kind) -> bool {
	info, there := gpu.find_upscaler(s.upscaler)
	return there && info.kind == kind
}

@(private)
Temporal :: struct {
	motion:         gpu.Texture,
	moved:          gpu.Texture, // what things that move by themselves add to that of the camera
	moving:         bool,
	doubt:          gpu.Texture, // where the last picture showed something else
	depth_before:   gpu.Texture, // changes places with the one of the renderer
	resolved:       [2]gpu.Texture, // output size; the second is only used by our filter
	current:        int,         // which one the last frame went to
	resolve:        gpu.Compute_Pipeline,
	build_motion:   gpu.Compute_Pipeline,
	restart:        bool, // the last frame is no use as history
}

@(private)
temporal_init :: proc(t: ^Temporal, s: Settings) -> bool {
	t.moving = with_moving(s)
	t.restart = true
	if own_filter(s) do t.resolve = gpu.create_compute_pipeline("temporal", "resolve", {8, 8, 1}) or_return
	t.build_motion = gpu.create_compute_pipeline(fmt.tprintf("motion%s%s", t.moving ? "_moving" : "", s.weather ? "_weather" : ""), "build_motion", {8, 8, 1}) or_return
	return true
}

// The textures of the size of the scene.
@(private)
temporal_resize :: proc(t: ^Temporal, w, h: int) {
	fit(&t.motion, "motion", w, h, MOTION)
	if t.moving do fit(&t.moved, "motion", w, h, MOVED, {.Sampled, .Target})
	fit(&t.doubt, "motion", w, h, .R8)
}

@(private)
temporal_destroy :: proc(t: ^Temporal) {
	for texture in ([]^gpu.Texture{&t.motion, &t.moved, &t.doubt}) do gpu.destroy_texture(texture)
	for &texture in t.resolved do gpu.destroy_texture(&texture)
	gpu.destroy_texture(&t.depth_before)
	gpu.destroy_compute_pipeline(&t.build_motion)
	gpu.destroy_compute_pipeline(&t.resolve)
	t^ = {}
}

// Combines this frame with the ones before it into a picture of the given size. The history may have had another one,
// so it survives when the output changes; the resolution inside does not matter to it at all.
@(private)
temporal_resolve :: proc(t: ^Temporal, scene, depth: gpu.Texture, exposure: gpu.Buffer, sampler: gpu.Sampler, shift: [2]f32, w, h: int) -> gpu.Texture {
	defer t.restart = false
	history := t.resolved[t.current]
	t.current = 1 - t.current
	fit(&t.resolved[t.current], "resolved", w, h, .RGBA16F)
	out := t.resolved[t.current]
	if history.native == nil do history, t.restart = scene, true
	constants := [2][4]f32 {
		{f32(scene.desc.width), f32(scene.desc.height), f32(out.desc.width), f32(out.desc.height)},
		{shift.x, shift.y, t.restart ? 1 : 0, 0},
	}
	gpu.begin_compute("resolve")
	gpu.dispatch(t.resolve, {{gpu.upload(&constants), {buffer = exposure}}, {scene, depth, t.motion, t.doubt, history, out}, {sampler}},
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
