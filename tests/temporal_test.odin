package tests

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
