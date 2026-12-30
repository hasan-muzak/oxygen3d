package tests

import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:testing"

// Films a move and compares its last frame with what the same instant looks like with many samples for every
// pixel. A still picture alone would not show trails, blur or flicker.
@(test)
moving_pictures_match_still_ones :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	plants, problem := make_plants()
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_models(&plants)
	settings := render.DEFAULT_SETTINGS
	settings.models = &plants
	// The filter is what is tested, so textures give it all the detail it can use.
	settings.quality, settings.custom = .Custom, render.quality_settings({quality = .Medium})
	settings.custom.texture_detail = 1.8
	settings.shadows = false // their finest part is measured in pixels, so it differs with the resolution
	Move :: struct {
		name:              string,
		wind, turn, speed: f64, // m/s, degrees and metres per frame
		least:             f64, // likeness, dB
	}
	moves := [?]Move {
		{"still", 0, 0, 0, 28.5},
		{"wind", 12, 0, 0, 28.2},
		{"turn", 0, 0.5, 0, 27.8},
		{"walk", 0, 0, 0.05, 26.6},
		{"strafe", 0, 0, -0.05, 29.2},
		{"dash", 0, 0, -0.4, 31},
	}
	for m in moves {
		s: Stage
		if !testing.expect(t, stage_start(&s, settings, 960, 540, .Clear, wind = m.wind)) do return
		defer stage_end(&s)
		stage_settle(&s)
		for i in 0 ..< 40 {
			stage_look(&s, m.turn * f64(i), 0)
			if m.speed != 0 do s.camera.position += (m.speed > 0 ? s.camera.forward : s.camera.right) * abs(m.speed)
			stage_draw(&s, 1)
		}
		film := stage_picture(&s)
		defer delete(film)
		stage_draw(&s, 90, 0)
		still := stage_picture(&s)
		defer delete(still)
		fine: Stage
		sharp := settings
		sharp.anti_aliasing, sharp.render_scale = .Off, 1
		if !testing.expect(t, stage_start(&fine, sharp, 960 * 4, 540 * 4, .Clear, wind = m.wind)) do return
		defer stage_end(&fine)
		truth := stage_truth(&s, &fine)
		defer delete(truth)
		alike := likeness(film, truth)
		testing.expectf(t, alike > m.least, "%s: only %.1f dB", m.name, alike)
		log.infof("%s %.2f/%.2f", m.name, alike, likeness(still, truth))
		save_ppm(&s, film, m.name)
		save_ppm(&s, still, fmt.tprintf("%s_still", m.name))
		save_ppm(&s, truth, fmt.tprintf("%s_truth", m.name))
	}
}

// The resolution inside changes while the picture stays: no flash, no restart, no trace of the edges.
@(test)
resolution_changes_are_not_seen :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	plants, problem := make_plants()
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_models(&plants)
	settings := render.DEFAULT_SETTINGS
	settings.models = &plants
	settings.quality = .Medium
	settings.render_scale = 0.75
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 960, 540, .Fair)) do return
	defer stage_end(&s)
	stage_settle(&s)
	stage_draw(&s, 60, 0)
	before := stage_picture(&s)
	defer delete(before)
	least := 100.0
	for scale in ([?]f32{0.7, 0.65, 0.6, 0.65, 0.7, 0.75}) {
		s.r.settings.render_scale = scale
		stage_draw(&s, 1, 0)
		testing.expect(t, abs(f64(s.r.scene.desc.width) / 960 - f64(scale)) < 0.002)
		now := stage_picture(&s)
		defer delete(now)
		least = min(least, likeness(before, now))
		stage_draw(&s, 5, 0)
	}
	log.infof("worst picture after a change of the resolution: %.1f dB", least)
	testing.expect(t, least > 32)
}

@(test)
cuts_are_noticed :: proc(t: ^testing.T) {
	p: render.Past
	c := render.Camera{position = {7e6, 0, 0}, fov_y = 1}
	testing.expect(t, render.view_is_cut(p, c, 10), "the first frame has no past")
	p.known, p.eye, p.fov_y = true, c.position, 1
	testing.expect(t, !render.view_is_cut(p, c, 10))
	c.position.y = 50
	testing.expect(t, !render.view_is_cut(p, c, 10))
	c.position.y = 5000
	testing.expect(t, render.view_is_cut(p, c, 10))
	testing.expect(t, !render.view_is_cut(p, c, 100_000), "high up, 5 km are a small step")
	c.position.y, c.fov_y = 0, 0.5
	testing.expect(t, render.view_is_cut(p, c, 10))
	c.fov_y, c.cut = 1, true
	testing.expect(t, render.view_is_cut(p, c, 10))
}

// Every way from a small picture to the large one, against the same instant with sixteen samples for every pixel. A
// wrong sign of the shift, of the movement or of the depth would show here at once.
@(test)
every_upscaler_finds_the_picture :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	plants, problem := make_plants()
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_models(&plants)
	settings := render.DEFAULT_SETTINGS
	settings.models = &plants
	settings.quality, settings.custom = .Custom, render.quality_settings({quality = .Medium})
	settings.custom.texture_detail = 1
	settings.shadows = false
	s, fine: Stage
	if !testing.expect(t, stage_start(&s, settings, 960, 540, .Clear)) do return
	defer stage_end(&s)
	stage_settle(&s)
	sharp := settings
	sharp.anti_aliasing, sharp.render_scale = .Off, 1
	if !testing.expect(t, stage_start(&fine, sharp, 960 * 4, 540 * 4, .Clear)) do return
	defer stage_end(&fine)
	Way :: struct {
		aa:       render.Anti_Aliasing,
		upscaler: string,
		scale:    f32,
		still, turning: f64, // likeness at least, dB
	}
	ways: [dynamic]Way
	defer delete(ways)
	append(&ways, Way{.Off, "", 1, 24, 24}, Way{.Temporal, "", 1, 28, 27}, Way{.Temporal, "", 0.67, 27, 26}, Way{.Off, "", 0.67, 20, 20})
	for u in gpu.upscalers() do append(&ways, Way{.Temporal, u.name, 0.67, 25, 24})
	for w in ways {
		if !testing.expect(t, render.set_sharpness(s.r, w.aa, w.upscaler, w.scale)) do return
		likes: [2]f64
		for turn, i in ([2]f64{0, 0.5}) {
			for k in 0 ..< 60 {
				stage_look(&s, turn * f64(k), 0)
				stage_draw(&s, 1, 0)
			}
			film := stage_picture(&s)
			defer delete(film)
			truth := stage_truth(&s, &fine)
			defer delete(truth)
			likes[i] = likeness(film, truth)
			save_ppm(&s, film, fmt.tprintf("way_%v_%s_%.0f_%d", w.aa, w.upscaler, w.scale * 100, i))
			if w.scale == 1 && w.aa == .Off do save_ppm(&s, truth, fmt.tprintf("way_truth_%d", i))
		}
		log.infof("%v %s %.0f%%: still %.1f, turning %.1f dB", w.aa, w.upscaler, w.scale * 100, likes[0], likes[1])
		testing.expectf(t, likes[0] > w.still && likes[1] > w.turning, "%v %s at %.0f%%: %.1f and %.1f dB", w.aa, w.upscaler, w.scale * 100, likes[0], likes[1])
	}
}

// An upscaler that is not there, and sizes no upscaler can work with, end in our own filter and not in a crash.
@(test)
upscalers_fall_back :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	settings := render.DEFAULT_SETTINGS
	settings.upscaler, settings.weather, settings.quality = "None such", false, .Low
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 320, 180, .Clear)) do return
	defer stage_end(&s)
	testing.expect(t, s.r.settings.upscaler == "" && s.r.settings.anti_aliasing == .Temporal)
	stage_draw(&s, 2)
	for u in gpu.upscalers() {
		found, ok := gpu.find_upscaler(u.name)
		testing.expect(t, ok && found.name == u.name)
		// Down to a few pixels and back, as when a window is pulled small.
		testing.expect(t, render.set_sharpness(s.r, .Temporal, u.name, 0.5))
		stage_draw(&s, 2)
		big := s.target
		tiny := gpu.create_texture({label = "test output", width = 3, height = 2, format = .BGRA8, usage = {.Target}, cpu_read = true})
		s.target = tiny
		stage_draw(&s, 2)
		log.infof("%s at 3x2: now %q", u.name, s.r.settings.upscaler)
		testing.expect(t, s.r.settings.upscaler == "")
		s.target = big
		stage_draw(&s, 2)
		gpu.wait_idle()
		gpu.destroy_texture(&tiny)
	}
}

// The same with the upscalers of the platform, which get a smaller part of what they were made for.
@(test)
upscalers_follow_the_resolution :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	settings := render.DEFAULT_SETTINGS
	settings.quality = .Medium
	settings.render_scale, settings.lowest_scale, settings.frame_budget = 0.75, 0.5, 1000
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 960, 540, .Fair)) do return
	defer stage_end(&s)
	stage_settle(&s)
	for u in gpu.upscalers() {
		testing.expect(t, render.set_sharpness(s.r, .Temporal, u.name, 0.75))
		s.r.resolution = {scale = 0.75, wait = 100_000}
		stage_draw(&s, 60, 0)
		before := stage_picture(&s)
		defer delete(before)
		made := s.r.upscaling.upscaler.native
		least := 100.0
		for scale in ([?]f64{0.7, 0.65, 0.6, 0.5, 0.65, 0.75}) {
			s.r.resolution = {scale = scale, wait = 100_000}
			stage_draw(&s, 1, 0)
			testing.expect(t, abs(f64(s.r.scene.desc.width) / 960 - scale) < 0.002)
			now := stage_picture(&s)
			defer delete(now)
			least = min(least, likeness(before, now))
			stage_draw(&s, 5, 0)
		}
		testing.expect(t, s.r.upscaling.upscaler.native == made, "a new resolution made a new upscaler")
		testing.expect(t, s.r.settings.upscaler == u.name)
		log.infof("%s: worst picture after a change of the resolution: %.1f dB", u.name, least)
		testing.expect(t, least > 30)
	}
}
