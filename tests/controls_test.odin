package tests

import "../engine/gpu"
import "../engine/overlay"
import "../engine/render"
import "base:runtime"
import "core:log"
import "core:os"
import "core:testing"

// Every control of the F6 panel: a click on it has to change its number, and the picture beside the panel.

@(private)
Control :: struct {
	section: string, // header to open first; empty for those that are open
	label:   string,
	right:   i32, // where to click, from the words
	needs:   proc(r: ^render.Renderer), // what has to be on for it to show
}

// The part of the picture that the panel does not cover.
@(private)
beside_panel :: proc(s: ^Stage) -> [][4]u8 {
	all := stage_picture(s)
	defer delete(all)
	w, h := s.target.desc.width, s.target.desc.height
	out := make([][4]u8, (w - 640) * h)
	for y in 0 ..< h do copy(out[y * (w - 640):][:w - 640], all[y * w + 640:])
	return out
}

@(test)
every_control_of_the_picture_works :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	things: render.Things
	defer render.destroy_things(&things)
	s: Stage
	// Without a filter over time and without clouds, a picture is the same in every frame, so any change comes from the click.
	settings := clear_air(&things)
	settings.anti_aliasing, settings.render_scale, settings.weather = .Off, 1, false
	settings.glare = true
	ball := render.add_ball(&things)
	if !testing.expect(t, stage_start(&s, settings, 1120, 700, .Clear)) do return
	defer stage_end(&s)
	stage_look(&s, 0, -6)
	// Something near and something far, to have a depth of field, and something that shines.
	for i in 0 ..< 3 {
		body := render.make_body(ball, s.camera.position + s.camera.forward * (3 + 6 * f64(i)) + s.camera.right * (1 + 1.7 * f64(i)), {0.9, 0.3 * f32(i), 0.1}, 0.1)
		body.metal = i == 1
		append(&things.bodies, body)
	}
	stage_settle(&s)

	filmic :: proc(r: ^render.Renderer) { r.tone, r.picture.contrast, r.picture.stops = .Filmic, 1, 1 }
	local :: proc(r: ^render.Renderer) { r.picture.open_shadows, r.picture.hold_lights = 0.5, 0.5 }
	vignette :: proc(r: ^render.Renderer) { r.picture.vignette = 0.8 }
	blurred :: proc(r: ^render.Renderer) { r.picture.defocus, r.picture.f_stop, r.picture.focus = 6, 1.4, 3 }
	shaped :: proc(r: ^render.Renderer) { r.picture.defocus, r.picture.f_stop, r.picture.focus, r.picture.blades = 8, 1, 3, 5 }
	toned :: proc(r: ^render.Renderer) { r.picture.stops = 1 }
	GRADE, WHEELS, MIXER :: "", "Colours of dark, middle and bright", "Channel mixer"
	controls := [?]Control {
		{GRADE, "Film contrast", 300, filmic}, {GRADE, "Film shoulder", 200, filmic}, {GRADE, "Film white", 200, filmic},
		{GRADE, "Brighter", 300, nil}, {GRADE, "Contrast", 300, nil}, {GRADE, "Saturation", 300, nil}, {GRADE, "Vibrance", 300, nil},
		{GRADE, "White", 300, nil}, {GRADE, "Green to magenta", 300, nil}, {GRADE, "Pale lights", 300, toned},
		{WHEELS, "Lift red", 300, nil}, {WHEELS, "Lift green", 300, nil}, {WHEELS, "Lift blue", 300, nil},
		{WHEELS, "Gamma red", 300, nil}, {WHEELS, "Gamma green", 300, nil}, {WHEELS, "Gamma blue", 300, nil},
		{WHEELS, "Gain red", 300, nil}, {WHEELS, "Gain green", 300, nil}, {WHEELS, "Gain blue", 300, nil},
		{WHEELS, "Shadows red", 300, nil}, {WHEELS, "Shadows green", 300, nil}, {WHEELS, "Shadows blue", 300, nil},
		{WHEELS, "Middle red", 300, nil}, {WHEELS, "Middle green", 300, nil}, {WHEELS, "Middle blue", 300, nil},
		{WHEELS, "Lights red", 300, nil}, {WHEELS, "Lights green", 300, nil}, {WHEELS, "Lights blue", 300, nil},
		{MIXER, "Red from red", 300, nil}, {MIXER, "Red from green", 300, nil}, {MIXER, "Red from blue", 300, nil},
		{MIXER, "Green from red", 300, nil}, {MIXER, "Green from green", 300, nil}, {MIXER, "Green from blue", 300, nil},
		{MIXER, "Blue from red", 300, nil}, {MIXER, "Blue from green", 300, nil}, {MIXER, "Blue from blue", 300, nil},
		{"Local exposure", "Open shadows", 300, nil}, {"Local exposure", "Hold lights", 300, toned}, {"Local exposure", "Detail", 300, local},
		{"Lens", "Glare", 300, nil}, {"Lens", "Sharpen", 300, nil}, {"Lens", "Colour fringes", 300, nil}, {"Lens", "Distortion", 300, nil},
		{"Lens", "Vignette", 300, nil}, {"Lens", "Vignette begins", 300, vignette}, {"Lens", "Vignette round", 200, vignette}, {"Lens", "Grain", 300, nil},
		{"Depth of field", "Strength (1: real)", 300, blurred}, {"Depth of field", "F-stop", 300, blurred}, {"Depth of field", "Sensor width", 200, blurred},
		{"Depth of field", "Focus (0: by itself)", 200, blurred}, {"Depth of field", "Blades", 200, blurred}, {"Depth of field", "Round blades", 300, shaped},
		{"Depth of field", "Squeeze", 300, shaped},
	}
	// One panel for each part, so nothing has to be scrolled back.
	o: ^overlay.Overlay
	h: Hand
	open := "none"
	worked := 0
	for c in controls {
		if c.section != open {
			o = new(overlay.Overlay)
			if !testing.expect(t, overlay.init(o, 1)) do return
			o.picture.visible = true
			h, open = {&s, o}, c.section
			for _ in 0 ..< 3 do hand_frame(&h)
			if open != "" do testing.expectf(t, click(&h, open, 60), "cannot open %s", open)
		}
		s.r.picture, s.r.tone, s.r.env.exposure.white = render.NEUTRAL_PICTURE, .AgX, 6500
		if c.needs != nil do c.needs(s.r)
		o.picture.started = false // this change was not the panel's
		// Glare and focus follow slowly.
		for _ in 0 ..< 12 do hand_frame(&h)
		steady := beside_panel(&s)
		hand_frame(&h)
		before := beside_panel(&s)
		defer delete(before)
		quiet := likeness(steady, before)
		delete(steady)
		was, white := s.r.picture, s.r.env.exposure.white
		if !testing.expectf(t, click(&h, c.label, c.right), "cannot find \"%s\"", c.label) do continue
		testing.expectf(t, s.r.picture != was || s.r.env.exposure.white != white, "\"%s\" changed no number", c.label)
		for _ in 0 ..< 12 do hand_frame(&h)
		after := beside_panel(&s)
		change := likeness(before, after)
		delete(after)
		ok := change < min(quiet - 3, 65)
		testing.expectf(t, ok, "\"%s\" changed the picture by %.1f dB; it is %.1f dB when nothing is touched", c.label, change, quiet)
		worked += int(ok)
	}
	log.infof("%d of %d controls change the picture", worked, len(controls))
}

// Looking is not touching: with both panels open and every part of them unfolded, all numbers stay as they were.
@(test)
open_panels_change_nothing :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.weather, settings.frame_budget, settings.lowest_scale = .Low, false, 30, 0.5
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 1120, 700, .Clear)) do return
	defer stage_end(&s)
	append(&s.r.reflections.probes, render.Reflection_Probe{place = s.camera.position, turn = 1, size = 5, fade = 1})
	s.r.picture.longest_blur = 0.05
	stage_draw(&s, 3)
	choices, picture, env, probe := render.choices_of(s.r), s.r.picture, s.r.env, s.r.reflections.probes[0]
	for section in ([]string{"", "Reflections", "Colours of dark, middle and bright", "Channel mixer", "Local exposure", "Lens", "Depth of field", "Motion blur"}) {
		o := new(overlay.Overlay)
		if !testing.expect(t, overlay.init(o, 1)) do return
		o.picture.visible = true
		h := Hand{&s, o}
		for _ in 0 ..< 3 do hand_frame(&h)
		if section != "" do testing.expectf(t, click(&h, section, 60), "cannot open %s", section)
		for _ in 0 ..< 3 do hand_frame(&h)
		testing.expect_value(t, render.choices_of(s.r), choices)
		testing.expectf(t, s.r.picture == picture, "%s: %v", section, s.r.picture)
		q := s.r.reflections.probes[0]
		testing.expectf(t, q.size == probe.size && q.eye == probe.eye && q.fade == probe.fade && q.priority == probe.priority, "%s changed the probe", section)
	}
	o := new(overlay.Overlay)
	if !testing.expect(t, overlay.init(o, 1)) do return
	o.outdoors.visible = true
	h := Hand{&s, o}
	for _ in 0 ..< 5 do hand_frame(&h)
	testing.expect_value(t, render.choices_of(s.r), choices)
	testing.expect_value(t, s.r.env.exposure, env.exposure)
	testing.expect_value(t, s.r.env.weather, env.weather)
}

// Ways to scale up, kinds of edges and qualities, all through the panels, one after the other.
@(test)
ways_and_qualities_change_by_clicks :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.weather = .Low, false
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 1120, 700, .Clear)) do return
	defer stage_end(&s)
	stage_settle(&s)
	o := new(overlay.Overlay)
	if !testing.expect(t, overlay.init(o, 1)) do return
	o.picture.visible = true
	h := Hand{&s, o}
	for _ in 0 ..< 3 do hand_frame(&h)
	settled := beside_panel(&s)
	defer delete(settled)
	Way :: struct {
		aa:       render.Anti_Aliasing,
		upscaler: string,
		scale:    f32,
	}
	seen: [dynamic]Way
	defer delete(seen)
	for _ in 0 ..< 3 + len(gpu.upscalers()) {
		// The button stands right of the name of the way; the row is 150, 24, 170 wide.
		testing.expect(t, click(&h, "Way", 150 + 24 + 170 + 24))
		for _ in 0 ..< 20 do hand_frame(&h)
		x := &s.r.settings
		append(&seen, Way{x.anti_aliasing, x.upscaler, x.render_scale})
		now := beside_panel(&s)
		alike := likeness(settled, now)
		delete(now)
		testing.expectf(t, alike > 24, "%v shows something else: %.1f dB", seen[len(seen) - 1], alike)
		wide := int(f32(s.target.desc.width) * x.render_scale + 0.5)
		testing.expect_value(t, s.r.scene.desc.width, wide)
	}
	for a, i in seen do for b in seen[:i] do testing.expectf(t, a != b, "%v came twice", a)

	// Edges without a history.
	testing.expect(t, render.set_sharpness(s.r, .Off, "", 1))
	for wanted in ([]render.Anti_Aliasing{.FXAA, .SMAA, .Temporal, .Off}) {
		testing.expect(t, click(&h, "Edges", 150 + 24 + 130 + 24))
		for _ in 0 ..< 3 do hand_frame(&h)
		testing.expect_value(t, s.r.settings.anti_aliasing, wanted)
	}
	// The resolution counts once the slider is let go.
	testing.expect(t, click(&h, "Resolution inside", 200))
	for _ in 0 ..< 3 do hand_frame(&h)
	testing.expectf(t, s.r.settings.render_scale < 0.7 && s.r.scene.desc.width < 800, "resolution %.2f, %d wide", s.r.settings.render_scale, s.r.scene.desc.width)

	// F5: the caller applies the quality, as the program does.
	o.picture.visible, o.outdoors.visible = false, true
	for _ in 0 ..< 3 do hand_frame(&h)
	first := s.r.settings.quality
	testing.expect(t, click(&h, "Quality", 150 + 24 + 130 + 24))
	for _ in 0 ..< 3 do hand_frame(&h)
	testing.expect(t, s.r.settings.quality != first, "the quality did not change")
}

// What is kept from one start to the next comes back the same, and nonsense does not get in.
@(test)
choices_outlive_the_program :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	path := "build/choices_test.json"
	defer os.remove(path)
	kept := render.Choices {
		anti_aliasing = .SMAA, upscaler = "MetalFX Spatial", render_scale = 0.75, frame_budget = 8, lowest_scale = 0.5, quality = .Custom,
		custom = render.quality_settings(render.DEFAULT_SETTINGS), smaa = {.Ultra, true}, reflections = {0.25, 3, 0.001, 256, 32}, white = 5000,
	}
	testing.expect_value(t, render.save_choices(path, kept), "")
	read := kept
	read.anti_aliasing, read.upscaler, read.render_scale, read.smaa, read.reflections, read.white = .Off, "", 1, {}, {}, 0
	testing.expect_value(t, render.load_choices(path, &read), "")
	testing.expect_value(t, read, kept)
	for wrong in ([]string{`{"anti_aliasing": 77}`, `{"quality": -3}`, `{"render_scale": `, `{"smaa": {"quality": 9}}`}) {
		testing.expect(t, os.write_entire_file(path, transmute([]byte)wrong) == nil)
		testing.expect(t, render.load_choices(path, &read) != "", wrong)
		testing.expect_value(t, read, kept)
	}
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string(`{"render_scale": 40, "reflections": {"probe_size": 5000}}`)) == nil)
	testing.expect_value(t, render.load_choices(path, &read), "")
	testing.expect_value(t, read.render_scale, 1)
	testing.expect_value(t, read.reflections.probe_size, 512)
}
