package render

import "../gpu"
import "core:math/linalg"

// Clouds as volumes. The noise they are made of is computed once. Light inside them is kept in
// volumes around the camera, from which the shadows on the ground and in the air come as well.
// Rays are marched for a part of a small picture per frame; earlier frames fill in the rest.

// These match shaders/weather_common.slang.
@(private)
LIGHT_LEVELS :: 3
@(private)
LIGHT_WIDTHS := [LIGHT_LEVELS]f64{16_000, 64_000, 256_000}

@(private)
Clouds :: struct {
	shape, detail: gpu.Texture,
	depths:   gpu.Texture, // of cloud, towards the sun and upwards
	fresh:    [2]gpu.Texture, // light, and distances
	history:  [2][2]gpu.Texture,
	outgrown: [2]gpu.Texture, // the last history from before a change of size, for one frame
	current:  int, // of the history
	quality:  Quality_Settings,
	fill, trace, gather: gpu.Compute_Pipeline,
	restart:  bool, // the volumes and the history are no use
	turn:     int,  // which columns are renewed next
	sun:      [3]f64, // when the volumes were last touched
}

@(private)
clouds_init :: proc(c: ^Clouds, q: Quality_Settings) -> bool {
	c.quality = q
	c.restart = true
	SHAPE, DETAIL, BINS :: 128, 64, 4096
	noise :: proc(size: int) -> gpu.Texture {
		return gpu.create_texture({label = "cloud noise", width = size, height = size, depth = size, format = .R8, usage = {.Sampled, .Storage}, mips = true})
	}
	c.shape, c.detail = noise(SHAPE), noise(DETAIL)
	c.depths = gpu.create_texture({label = "cloud light", width = q.light_width, height = q.light_width, depth = q.light_slices * LIGHT_LEVELS, format = .RG16F, usage = {.Sampled, .Storage}})
	c.fill = gpu.create_compute_pipeline("cloud_light", "fill", {4, 4, 8}) or_return
	c.trace = gpu.create_compute_pipeline("clouds_trace", "trace", {8, 8, 1}) or_return
	c.gather = gpu.create_compute_pipeline("clouds_gather", "gather", {8, 8, 1}) or_return

	// The noise. Its helpers are gone again when it is done.
	histogram := gpu.create_buffer("cloud noise", BINS * 4, false)
	raw := gpu.create_buffer("cloud noise", SHAPE * SHAPE * SHAPE * 4, false)
	steps := [?]struct { entry: string, group, count: [3]int, out: gpu.Texture } {
		{"clear", {64, 1, 1}, {BINS / 64, 1, 1}, c.shape},
		{"make_shape", {4, 4, 4}, SHAPE / 4, c.shape},
		{"add_up", {1, 1, 1}, {1, 1, 1}, c.shape},
		{"even_out", {4, 4, 4}, SHAPE / 4, c.shape},
		{"make_detail", {4, 4, 4}, DETAIL / 4, c.detail},
	}
	pipelines: [len(steps)]gpu.Compute_Pipeline
	for s, i in steps do pipelines[i] = gpu.create_compute_pipeline("cloud_noise", s.entry, s.group) or_return
	gpu.wait_idle()
	gpu.autorelease_scope()
	gpu.begin_frame()
	gpu.begin_compute("cloud noise")
	for s, i in steps do gpu.dispatch(pipelines[i], {{{buffer = histogram}, {buffer = raw}}, {s.out}, {}}, s.count)
	gpu.end_compute()
	gpu.generate_mips(c.shape, c.detail)
	gpu.end_frame()
	gpu.wait_idle()
	for &p in pipelines do gpu.destroy_compute_pipeline(&p)
	gpu.destroy_buffer(&histogram)
	gpu.destroy_buffer(&raw)
	return true
}

// What the clouds looked like stays valid when only the number of pixels changes.
@(private)
clouds_resize :: proc(c: ^Clouds, width, height: int) {
	last := c.outgrown
	c.outgrown = {}
	if last[0].native == nil do last, c.history[c.current] = c.history[c.current], {}
	clouds_free_targets(c)
	c.outgrown = last
	share := c.quality.cloud_share
	w, h := (width + 2 * share - 1) / (2 * share), (height + 2 * share - 1) / (2 * share)
	pair :: proc(w, h: int) -> [2]gpu.Texture {
		return {
			gpu.create_texture({label = "clouds", width = w, height = h, format = .RGBA16F, usage = {.Sampled, .Storage}}),
			gpu.create_texture({label = "clouds", width = w, height = h, format = .RG16F, usage = {.Sampled, .Storage}}),
		}
	}
	c.fresh = pair(w, h)
	for &t in c.history do t = pair(w * share, h * share)
	if last[0].native == nil do c.restart = true
}

@(private)
clouds_free_targets :: proc(c: ^Clouds) {
	for &t in c.fresh do gpu.destroy_texture(&t)
	for &pair in c.history do for &t in pair do gpu.destroy_texture(&t)
	for &t in c.outgrown do gpu.destroy_texture(&t)
}

@(private)
clouds_destroy :: proc(c: ^Clouds) {
	clouds_free_targets(c)
	for t in ([]^gpu.Texture{&c.shape, &c.detail, &c.depths}) do gpu.destroy_texture(t)
	for p in ([]^gpu.Compute_Pipeline{&c.fill, &c.trace, &c.gather}) do gpu.destroy_compute_pipeline(p)
	c^ = {}
}

// Renews a part of the volumes, or all of them when nothing in them is right.
@(private)
clouds_light :: proc(c: ^Clouds, r: ^Renderer, frame: gpu.Buffer_Slice) {
	w := &r.weather
	// The faster the sun moves, the more columns per frame.
	turned := linalg.length(r.sun.direction - c.sun)
	c.sun = r.sun.direction
	apart := turned > 2e-4 ? 2 : 4
	all := w.jumped || c.restart || turned > 0.02
	ORDER := [16][2]i32{{0, 0}, {2, 2}, {2, 0}, {0, 2}, {1, 1}, {3, 3}, {3, 1}, {1, 3}, {1, 0}, {3, 2}, {3, 0}, {1, 2}, {0, 1}, {2, 3}, {2, 1}, {0, 3}}
	gpu.begin_compute("cloud light")
	c.turn += 1
	for level in 0 ..< LIGHT_LEVELS {
		place := [4]i32{0, 0, i32(level), 1}
		if !all {
			// The wider volumes change more slowly.
			if level > 0 && c.turn % 4 != level && apart == 4 do continue
			step := level == 0 ? c.turn : c.turn / 4
			at := apart == 4 ? ORDER[step % 16] : ORDER[step % 4] / 2
			place = {at.x, at.y, i32(level), i32(apart)}
		}
		width := (c.quality.light_width / int(place.w) + 3) / 4
		gpu.dispatch(c.fill, {{frame, w.constants, gpu.upload(&place)}, {w.map_, c.shape, c.depths}, {r.sampler, r.tiling}}, {width, width, (c.quality.light_slices + 7) / 8})
	}
	gpu.end_compute()
}

@(private)
clouds_draw :: proc(c: ^Clouds, r: ^Renderer, frame, air: gpu.Buffer_Slice) {
	w, a := &r.weather, &r.atmosphere
	size := c.fresh[0].desc
	gpu.begin_compute("clouds")
	gpu.dispatch(c.trace, {{frame, air, w.constants},
		{w.map_, c.shape, c.detail, c.depths, a.transmittance, a.irradiance, r.depth, c.fresh[0], c.fresh[1]}, {r.tiling, r.sampler}},
		{groups(size.width), groups(size.height), 1})
	gpu.end_compute()
	old := c.outgrown[0].native != nil ? c.outgrown : c.history[c.current]
	defer for &t in c.outgrown do gpu.destroy_texture(&t)
	c.current = 1 - c.current
	new := c.history[c.current]
	gpu.begin_compute("cloud history")
	gpu.dispatch(c.gather, {{frame, air, c.restart ? w.no_history : w.constants},
		{w.map_, c.shape, c.detail, c.depths, r.depth, c.fresh[0], c.fresh[1], old[0], old[1], new[0], new[1]}, {r.tiling, r.sampler}},
		{groups(new[0].desc.width), groups(new[0].desc.height), 1})
	gpu.end_compute()
	c.restart = false
}
