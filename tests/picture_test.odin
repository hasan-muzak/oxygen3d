package tests

import "../engine/gpu"
import "../engine/overlay"
import "../engine/render"
import "base:runtime"
import "core:log"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"

@(private)
set_volume :: proc(v: ^render.Volume, field: ^f64) {
	v.set[(uintptr(field) - uintptr(&v.values)) / size_of(f64)] = true
}

@(test)
volumes_lie_over_each_other :: proc(t: ^testing.T) {
	base := render.NEUTRAL_PICTURE
	everywhere := render.Volume{weight = 1, priority = 0, values = base}
	everywhere.values.contrast = 1.5
	set_volume(&everywhere, &everywhere.values.contrast)
	here := render.Volume{center = {100, 0, 0}, radius = 10, fade = 10, weight = 1, priority = 1, values = base}
	here.values.stops, here.values.contrast = -2, 0.5
	set_volume(&here, &here.values.stops)
	set_volume(&here, &here.values.contrast)
	at :: proc(base: render.Picture, volumes: []render.Volume, x: f64) -> render.Picture { return render.mix_picture(base, volumes, {x, 0, 0}) }
	for list in ([][]render.Volume{{everywhere, here}, {here, everywhere}}) { // the priority counts, not the order
		inside, middle, outside := at(base, list, 100), at(base, list, 115), at(base, list, 200)
		testing.expect(t, inside.stops == -2 && inside.contrast == 0.5)
		testing.expect(t, abs(middle.stops + 1) < 1e-9 && abs(middle.contrast - 1) < 1e-9)
		testing.expect(t, outside.stops == 0 && outside.contrast == 1.5)
		testing.expect(t, inside.saturation == base.saturation && inside.vignette == 0, "a volume changed what it does not set")
	}
	here.weight = 0.5
	testing.expect(t, at(base, {here}, 100).stops == -1)
	testing.expect(t, at(base, {}, 0) == base)
	testing.expect(t, len(render.validate_picture(&base)) == 0, "the neutral picture is out of range")
}

@(test)
picture_files_survive_the_way_there_and_back :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	_ = os.make_directory("build")
	f := render.Picture_File{tone = .Neutral, picture = render.NEUTRAL_PICTURE}
	defer delete(f.volumes)
	f.picture.gain, f.picture.vignette = {1.1, 1, 0.9}, 0.25
	v := render.Volume{center = {1, 2, 3}, radius = 5, fade = 2, weight = 0.75, priority = 3, values = render.NEUTRAL_PICTURE}
	v.values.stops, v.set = -1.5, {}
	set_volume(&v, &v.values.stops)
	append(&f.volumes, v)
	defer delete(f.probes)
	probe := render.Reflection_Probe{place = {6e6, 2, 3}, turn = quaternion(x = 0, y = 0.6, z = 0, w = 0.8), size = {4, 3, 2}, eye = {0, 1, 0}, fade = 0.5, priority = 2, moving = true}
	append(&f.probes, probe)
	testing.expect_value(t, render.save_picture_file("build/picture.json", f), "")
	back := render.Picture_File{picture = render.NEUTRAL_PICTURE}
	defer delete(back.volumes)
	testing.expect_value(t, render.load_picture_file("build/picture.json", &back), "")
	testing.expect(t, back.tone == f.tone && back.picture == f.picture)
	if testing.expect_value(t, len(back.volumes), 1) do testing.expect(t, back.volumes[0] == v)
	defer delete(back.probes)
	if testing.expect_value(t, len(back.probes), 1) do testing.expect(t, back.probes[0] == probe)
	// A file with a mistake says which, and changes nothing.
	for bad in ([?][2]string {
		{`{"picture": {"contrats": 1}}`, "contrats"}, {`{"picture": {"contrast": 99}}`, "contrast"}, {`{"tone": "Kodak"}`, "Kodak"},
		{`{"picture": {"gain": [1, 2]}}`, "gain"}, {`{"volumes": [{"radius": -1}]}`, "radius"}, {`[1]`, "object"}, {`{"probes": [{"turn": [1, 1, 0, 0]}]}`, "turn"},
	}) {
		_ = os.write_entire_file("build/wrong.json", transmute([]byte)bad[0])
		before := back.picture
		problem := render.load_picture_file("build/wrong.json", &back)
		testing.expectf(t, strings.contains(problem, bad[1]), "%s gave \"%s\"", bad[0], problem)
		testing.expect(t, back.picture == before && len(back.volumes) == 1)
	}
}

@(test)
camera_metering_follows_the_sunny_16_rule :: proc(t: ^testing.T) {
	testing.expect(t, abs(render.camera_ev(16, 1.0 / 125, 100) - 15) < 0.05)
	testing.expect(t, abs(render.camera_ev(16, 1.0 / 125, 200) - 14) < 0.05)
	p := render.NEUTRAL_PICTURE
	f := render.focal_length(p, 2 * math.atan(24.0 / 2 / 50), 1.5) // 36 x 24 mm
	testing.expect(t, abs(f - 0.050) < 1e-6)
}

// The table for grading must not be seen: every tone and strong grading through it, against the formulas.
@(test)
the_color_table_is_exact_enough :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	exact, ok := gpu.create_compute_pipeline("grade", "exact", {64, 1, 1})
	if !testing.expect(t, ok) do return
	defer gpu.destroy_compute_pipeline(&exact)
	through, _ := gpu.create_compute_pipeline("grade", "looked_up", {64, 1, 1})
	defer gpu.destroy_compute_pipeline(&through)
	settings := render.DEFAULT_SETTINGS
	settings.quality = .Low
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 160, 90, .Clear)) do return
	defer stage_end(&s)
	a, b := gpu.create_buffer("test", 64 * 16, true), gpu.create_buffer("test", 64 * 16, true)
	defer { gpu.destroy_buffer(&a); gpu.destroy_buffer(&b) }
	for tone in render.Tone do for strong in 0 ..< 2 {
		s.r.tone = tone
		s.r.picture = render.NEUTRAL_PICTURE
		if strong == 1 {
			p := &s.r.picture
			p.contrast, p.saturation, p.tint, p.lift, p.gain, p.shadows = 1.3, 1.3, 0.3, 0.01, {1.1, 1, 0.9}, {0.8, 0.9, 1.2}
		}
		stage_draw(&s, 1)
		gpu.wait_idle()
		bakes := s.r.develop.bakes
		stage_draw(&s, 3)
		testing.expect(t, s.r.develop.bakes == bakes, "the table was made again without a change")
		worst, sum := 0.0, 0.0
		for round in 0 ..< 16 {
			for i in 0 ..< 64 {
				k := round * 64 + i
				stops := f32(k % 97) / 96 * 13 - 9 // around middle grey
				c := [4]f32{f32(k * 7 % 11) / 10, f32(k * 5 % 13) / 12, f32(k * 3 % 7) / 6, 1}
				c.rgb = 0.18 * math.pow(2, stops) * (0.15 + c.rgb)
				([^][4]f32)(a.mapped)[i], ([^][4]f32)(b.mapped)[i] = c, c
			}
			{
				gpu.autorelease_scope()
				gpu.begin_frame()
				g := s.r.develop.baked
				gpu.begin_compute("test")
				gpu.dispatch(exact, {{gpu.upload(&g), {buffer = s.r.develop.look}, {buffer = a}}, {}, {}}, {1, 1, 1})
				gpu.dispatch(through, {{gpu.upload(&g), {buffer = s.r.develop.look}, {buffer = b}}, {{}, s.r.develop.table}, {s.r.sampler}}, {1, 1, 1})
				gpu.end_compute()
				gpu.end_frame()
			}
			gpu.wait_idle()
			for i in 0 ..< 64 do for ch in 0 ..< 3 {
				d := abs(f64(([^][4]f32)(a.mapped)[i][ch] - ([^][4]f32)(b.mapped)[i][ch])) * 255
				worst = max(worst, d)
				sum += d
			}
		}
		log.infof("table %v %s: mean %.2f, worst %.2f of 255", tone, strong == 1 ? "graded" : "neutral", sum / (16 * 64 * 3), worst)
		if tone == .AgX do testing.expect(t, sum / (16 * 64 * 3) < 0.5, "too coarse")
	}
}

@(private)
memory_of :: proc(labels: ..string) -> (bytes: int) {
	for m in gpu.memory() do for l in labels do if m.label == l do bytes += m.bytes
	return
}

// Every effect must change the picture in the way it says, and leave nothing behind.
@(test)
effects_do_what_they_say :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	plants, problem := make_plants()
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_models(&plants)
	settings := render.DEFAULT_SETTINGS
	settings.models = &plants
	settings.quality = .Medium
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 960, 540, .Clear)) do return
	defer stage_end(&s)
	stage_settle(&s)
	stage_draw(&s, 60, 0)
	plain := stage_picture(&s)
	defer delete(plain)
	stage_draw(&s, 1, 0)
	again := stage_picture(&s)
	defer delete(again)
	same := likeness(plain, again)
	log.infof("unchanged: %.1f dB", same)
	save_ppm(&s, plain, "plain")
	OWN :: []string{"defocus", "motion blur", "areas"}
	testing.expect(t, memory_of(..OWN) == 0, "effects that are off own memory")

	sharpness :: proc(p: [][4]u8, x0, y0, x1, y1: int) -> f64 {
		sum := 0.0
		for y in y0 ..< y1 do for x in x0 ..< x1 do sum += abs(f64(p[y * 960 + x][1]) - f64(p[y * 960 + x + 1][1]))
		return sum / f64((x1 - x0) * (y1 - y0))
	}
	part :: proc(p: [][4]u8, x0, y0, x1, y1: int) -> f64 {
		sum := 0.0
		for y in y0 ..< y1 do for x in x0 ..< x1 do sum += f64(p[y * 960 + x][1])
		return sum / f64((x1 - x0) * (y1 - y0))
	}
	Case :: struct { name: string, change: proc(p: ^render.Picture), check: proc(a, b: [][4]u8) -> bool }
	cases := [?]Case {
		{"darker", proc(p: ^render.Picture) { p.stops = -2 }, proc(a, b: [][4]u8) -> bool { return brightness(b) < brightness(a) * 0.7 }},
		{"grey", proc(p: ^render.Picture) { p.saturation = 0 }, proc(a, b: [][4]u8) -> bool {
			most := 0
			for x in b do most = max(most, abs(int(x[0]) - int(x[1])), abs(int(x[2]) - int(x[1])))
			return most <= 3
		}},
		{"vignette", proc(p: ^render.Picture) { p.vignette = 0.8 }, proc(a, b: [][4]u8) -> bool {
			return part(b, 0, 500, 60, 540) < part(a, 0, 500, 60, 540) * 0.8 && abs(part(b, 440, 230, 520, 310) - part(a, 440, 230, 520, 310)) < 2
		}},
		{"sharpen", proc(p: ^render.Picture) { p.sharpen = 1 }, proc(a, b: [][4]u8) -> bool { return sharpness(b, 100, 200, 860, 500) > sharpness(a, 100, 200, 860, 500) * 1.05 }},
		{"far_defocus", proc(p: ^render.Picture) { p.defocus, p.focus, p.f_stop = 6, 1.5, 1.4 }, proc(a, b: [][4]u8) -> bool { return sharpness(b, 100, 150, 860, 300) < sharpness(a, 100, 150, 860, 300) * 0.6 }},
		{"far_focus", proc(p: ^render.Picture) { p.defocus, p.focus, p.f_stop = 1, 5000, 16 }, proc(a, b: [][4]u8) -> bool { return likeness(a, b) > 34 }},
		{"open_shadows", proc(p: ^render.Picture) { p.open_shadows, p.hold_lights = 1, 1 }, proc(a, b: [][4]u8) -> bool { return likeness(a, b) < 40 && abs(brightness(a) - brightness(b)) < 0.15 }},
		{"lens", proc(p: ^render.Picture) { p.fringe, p.distortion, p.grain, p.flare = 5, 0.1, 0.3, 1 }, proc(a, b: [][4]u8) -> bool { return likeness(a, b) < 35 && abs(brightness(a) - brightness(b)) < 0.03 }},
	}
	for c in cases {
		s.r.picture = render.NEUTRAL_PICTURE
		c.change(&s.r.picture)
		stage_draw(&s, 20, 0)
		seen := stage_picture(&s)
		defer delete(seen)
		save_ppm(&s, seen, c.name)
		testing.expectf(t, c.check(plain, seen), "%s: %.1f dB, brightness %.3f to %.3f", c.name, likeness(plain, seen), brightness(plain), brightness(seen))
	}
	// Motion blur leaves a still picture alone. The filter over time never quite rests, so both pictures come from the
	// same place in its row of samples.
	ROUND :: 18 // round(8 / 0.67^2), see jitter in temporal.odin
	s.r.picture = render.NEUTRAL_PICTURE
	stage_draw(&s, ROUND * 4, 0)
	control := stage_picture(&s)
	defer delete(control)
	stage_draw(&s, ROUND * 4, 0)
	control2 := stage_picture(&s)
	defer delete(control2)
	s.r.picture.camera_blur, s.r.picture.object_blur, s.r.picture.shutter = 1, 1, 360
	stage_draw(&s, ROUND * 4, 0)
	unblurred := stage_picture(&s)
	defer delete(unblurred)
	log.infof("still: control %.1f dB, with motion blur %.1f dB, plain to control %.1f dB", likeness(control, control2), likeness(control2, unblurred), likeness(plain, control))
	testing.expect(t, likeness(control2, unblurred) > likeness(control, control2) - 1, "motion blur changes a still picture")
	s.r.picture = render.NEUTRAL_PICTURE
	stage_draw(&s, 4, 0)
	testing.expect(t, memory_of(..OWN) == 0, "effects keep memory after they are switched off")

	// Turning fast smears along the way the picture moves, and only that way.
	turn :: proc(s: ^Stage) -> [][4]u8 {
		for i in 0 ..< 12 { stage_look(s, f64(i) * 1.0, 0); stage_draw(s, 1) }
		return stage_picture(s)
	}
	crisp := turn(&s)
	defer delete(crisp)
	stage_look(&s, 0, 0)
	stage_draw(&s, 30)
	s.r.picture.camera_blur, s.r.picture.shutter = 1, 360
	smeared := turn(&s)
	defer delete(smeared)
	save_ppm(&s, crisp, "crisp")
	save_ppm(&s, smeared, "smeared")
	log.infof("turning: %.2f to %.2f", sharpness(crisp, 100, 200, 860, 500), sharpness(smeared, 100, 200, 860, 500))
	testing.expect(t, sharpness(smeared, 100, 200, 860, 500) < sharpness(crisp, 100, 200, 860, 500) * 0.6)
	testing.expect(t, abs(brightness(smeared) - brightness(crisp)) < 0.01)
}

@(test)
changes_of_the_picture_can_be_undone :: proc(t: ^testing.T) {
	p := new(overlay.Picture_Panel)
	defer free(p)
	now := overlay.Look{picture = render.NEUTRAL_PICTURE}
	for i in 1 ..= 40 {
		overlay.note_change(p, now)
		now.picture.stops = f64(i)
	}
	for _ in 0 ..< 3 do overlay.step_back(p, &now, false)
	testing.expect_value(t, now.picture.stops, 37)
	for _ in 0 ..< 2 do overlay.step_back(p, &now, true)
	testing.expect_value(t, now.picture.stops, 39)
	overlay.note_change(p, now)
	now.picture.stops = -1
	overlay.step_back(p, &now, true) // nothing is left to bring back
	testing.expect_value(t, now.picture.stops, -1)
	for _ in 0 ..< 100 do overlay.step_back(p, &now, false)
	testing.expect_value(t, now.picture.stops, 8) // the last 32 changes are kept
}

// The camera finds the distance of the ground, and the sun makes reflections in the lens only when it is seen.
@(test)
the_lens_sees_the_ground_and_the_sun :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	settings := render.DEFAULT_SETTINGS
	settings.quality = .Low
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 960, 540, .Clear, rough = 1)) do return
	defer stage_end(&s)
	s.r.picture.defocus = 1
	stage_look(&s, 0, -45)
	stage_settle(&s)
	stage_draw(&s, 120)
	gpu.wait_idle()
	lens := (^render.Lens_State)(s.r.develop.lens.mapped)
	log.infof("focus at %.2f m", lens.focus) // 4 m above even ground, 45 degrees down
	testing.expect(t, abs(lens.focus - 5.66) < 0.6)
	s.r.picture.defocus = 0

	flare_adds :: proc(s: ^Stage, name: string) -> f64 {
		s.r.picture.flare = 0
		stage_draw(s, 60)
		without := stage_picture(s)
		defer delete(without)
		s.r.picture.flare = 1
		stage_draw(s, 60)
		with := stage_picture(s)
		defer delete(with)
		save_ppm(s, with, name)
		return likeness(without, with)
	}
	// Turn until the sun stands a little beside the middle.
	d, best := s.r.sun.direction, -1.0
	yaw, pitch := 0.0, 0.0
	for y := 0.0; y < 360; y += 2 do for p := 0.0; p < 88; p += 2 {
		stage_look(&s, y, p)
		if c := d.x * s.camera.forward.x + d.y * s.camera.forward.y + d.z * s.camera.forward.z; c > best do best, yaw, pitch = c, y, p
	}
	stage_look(&s, yaw + 12, pitch - 6)
	seen := flare_adds(&s, "flare")
	stage_look(&s, yaw + 180, 0)
	behind := flare_adds(&s, "no_flare")
	log.infof("flare: %.1f dB with the sun in view, %.1f dB with it behind", seen, behind)
	testing.expect(t, behind > 50 && seen < behind - 8)
}
