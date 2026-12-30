package render

import "../gpu"
import "core:fmt"

// The way from the resolution inside to that of the display, when an upscaler of the platform does it. A temporal one
// takes the place of our own filter, right after the scene is lit. A spatial one takes the finished picture, after
// everything that happens in the camera, so it goes together with any anti-aliasing.

@(private)
Upscaling :: struct {
	upscaler: gpu.Upscaler,
	small:    gpu.Texture, // finished picture in the resolution inside
	large:    gpu.Texture, // what the upscaler made
	show:     gpu.Render_Pipeline,
}

// Falls back to our own ways when the platform does not have what was asked for.
@(private)
check_upscaler :: proc(s: ^Settings) {
	if s.upscaler == "" do return
	info, there := gpu.find_upscaler(s.upscaler)
	if !there {
		fmt.eprintfln("render: the upscaler %s does not work here, so our own filter takes its place", s.upscaler)
		s.anti_aliasing = .Temporal
	}
	s.upscaler = info.name
}

// Before anything of a frame is drawn, since a failure changes how it is drawn.
@(private)
upscaling_prepare :: proc(r: ^Renderer, output: gpu.Texture) {
	u, s := &r.upscaling, &r.settings
	info, there := gpu.find_upscaler(s.upscaler)
	if !there {
		if u.upscaler.native != nil do upscaling_destroy(u)
		return
	}
	largest := max(s.render_scale, info.smallest)
	r.scale = clamp(r.scale, info.smallest, largest)
	size := [2]int{output.desc.width, output.desc.height}
	desc := gpu.Upscaler_Desc {
		name   = info.name,
		output = size,
		color  = info.kind == .Spatial ? .BGRA8 : .RGBA16F,
		depth  = .D32F,
		motion = MOTION,
		doubt  = .R8,
		result = info.kind == .Spatial ? .BGRA8 : .RGBA16F,
		lowest = s.lowest_scale > 0 && s.frame_budget > 0 ? min(max(s.lowest_scale, info.smallest), largest) : 0,
	}
	for &n, i in desc.input do n = max(1, int(f32(size[i]) * largest + 0.5))
	if desc == u.upscaler.desc do return
	gpu.destroy_upscaler(&u.upscaler)
	r.temporal.restart = true
	ok: bool
	if u.upscaler, ok = gpu.create_upscaler(desc); ok do return
	// The size does not work, such as a window of a few pixels.
	aa := s.anti_aliasing
	if info.kind == .Temporal do aa = .Temporal
	if !set_sharpness(r, aa, "", s.render_scale) do panic("cannot load the shaders of the temporal filter")
}

@(private)
upscaling_destroy :: proc(u: ^Upscaling) {
	gpu.destroy_upscaler(&u.upscaler)
	gpu.destroy_texture(&u.small)
	gpu.destroy_texture(&u.large)
	gpu.destroy_render_pipeline(&u.show)
	u^ = {}
}

// Changes how edges are smoothed and from which resolution. The world and its light stay loaded. May be called at any
// time: frames on their way to the GPU keep what they use.
set_sharpness :: proc(r: ^Renderer, aa: Anti_Aliasing, upscaler: string, scale: f32) -> bool {
	wanted := r.settings
	wanted.anti_aliasing, wanted.upscaler, wanted.render_scale = aa, upscaler, clamp(scale, 0.25, 1)
	check_upscaler(&wanted)
	before := r.settings
	r.settings = wanted
	if with_history(before) == with_history(wanted) && own_filter(before) == own_filter(wanted) do return true
	temporal_destroy(&r.temporal)
	if with_history(wanted) do temporal_init(&r.temporal, wanted) or_return
	if with_moving(before) != with_moving(wanted) {
		if wanted.terrain do terrain_pipelines(&r.terrain, wanted) or_return
		if wanted.scatter do scatter_pipelines(&r.scatter, wanted) or_return
		if with_grass(wanted) do grass_pipelines(&r.grass, wanted) or_return
		if with_things(wanted) do things_pipelines(&r.things, wanted) or_return
		if with_crowd(wanted) do crowd_pipelines(&r.crowd, wanted) or_return
	}
	return true
}

// The scene in the size of the output, smooth, by a temporal upscaler.
@(private)
upscale_scene :: proc(r: ^Renderer, shift: [2]f32, output: gpu.Texture) -> gpu.Texture {
	u, t := &r.upscaling, &r.temporal
	fit(&u.large, "upscaled", output.desc.width, output.desc.height, .RGBA16F, {.Sampled, .Storage, .Target})
	gpu.upscale(&u.upscaler, {r.scene, r.depth, t.motion, t.doubt, u.large, shift, t.restart})
	t.restart = false
	return u.large
}

// Where the finished picture goes for a spatial upscaler.
@(private)
upscaling_small :: proc(r: ^Renderer) -> gpu.Texture {
	fit(&r.upscaling.small, "upscaled", r.scene.desc.width, r.scene.desc.height, .BGRA8, {.Sampled, .Target})
	return r.upscaling.small
}

@(private)
upscale_picture :: proc(r: ^Renderer, output: gpu.Texture) -> gpu.Texture {
	u := &r.upscaling
	fit(&u.large, "upscaled", output.desc.width, output.desc.height, .BGRA8, {.Sampled, .Storage, .Target})
	gpu.upscale(&u.upscaler, {color = u.small, output = u.large})
	return u.large
}
