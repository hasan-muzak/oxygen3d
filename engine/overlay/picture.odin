package overlay

import "../gpu"
import "../render"
import "core:fmt"
import "core:os"
import mu "vendor:microui"

// Settings of the camera, the lens, the film and the grading.
Picture_Panel :: struct {
	visible: bool,
	path:    string, // file for the save and load buttons
	message: string,
	past:    [32]Look, // what it was before each change, newest last
	count:   int, // how many of them there are
	undone:  int, // how many of the newest were taken back
	last:    Look, // as the panel left it in the last frame
	holding: bool, // a slider is being pulled, which is one change
	started: bool,
	apart:   bool, // shows the picture without any of this, to compare
	kept:    Look, // while it does
	pulled:  f64, // resolution on its slider, which only counts once it is let go
	pulling: bool,
}

Look :: struct {
	picture: render.Picture,
	tone:    render.Tone,
}

// Notes a finished change. Whatever was taken back before it cannot be brought back any more.
note_change :: proc(p: ^Picture_Panel, before: Look) {
	p.count -= p.undone
	p.undone = 0
	if p.count == len(p.past) {
		copy(p.past[:], p.past[1:])
		p.count -= 1
	}
	p.past[p.count] = before
	p.count += 1
}

// Swaps the look with the one before or after it.
step_back :: proc(p: ^Picture_Panel, now: ^Look, forward: bool) {
	if forward ? p.undone == 0 : p.undone == p.count do return
	at := forward ? p.count - p.undone : p.count - p.undone - 1
	p.past[at], now^ = now^, p.past[at]
	p.undone += forward ? -1 : 1
}

// Draws the panel; the time of the passes stands beside what they belong to.
picture_panel :: proc(o: ^Overlay, p: ^Picture_Panel, r: ^render.Renderer) {
	ui := &o.ui
	if !mu.begin_window(ui, PICTURE_TITLE, {150, 10, 460, 680}, {.NO_CLOSE}) do return
	defer mu.end_window(ui)
	now := Look{r.picture, r.tone}
	if !p.started do p.started, p.last = true, now
	refresh_tables(o)
	neutral := render.NEUTRAL_PICTURE
	k := &now.picture

	mu.layout_row(ui, {70, 70, 70, 70, 70, -1})
	if .SUBMIT in mu.button(ui, "Save") && !p.apart {
		if dir := os.dir(p.path); dir != "" do _ = os.make_directory(dir)
		p.message = render.save_picture_file(p.path, {now.tone, now.picture, r.volumes}) == "" ? "saved" : "could not save"
	}
	if .SUBMIT in mu.button(ui, "Load") && !p.apart {
		file := render.Picture_File{now.tone, now.picture, r.volumes}
		problem := render.load_picture_file(p.path, &file)
		now, r.volumes = {file.picture, file.tone}, file.volumes
		p.message = problem == "" ? "loaded" : "could not load"
	}
	if .SUBMIT in mu.button(ui, "Neutral") && !p.apart do now = {picture = neutral}
	stepped := false
	if .SUBMIT in mu.button(ui, "Undo") && !p.apart && !p.holding { step_back(p, &now, false); stepped = true }
	if .SUBMIT in mu.button(ui, "Redo") && !p.apart && !p.holding { step_back(p, &now, true); stepped = true }
	mu.label(ui, p.message)
	mu.layout_row(ui, {-1})
	if .CHANGE in mu.checkbox(ui, "Show without any of it, to compare", &p.apart) {
		if p.apart do p.kept, now = now, {picture = neutral}
		else do now = p.kept
		p.last = now
	}
	if p.apart {
		r.picture, r.tone = now.picture, now.tone
		return
	}

	three :: proc(ui: ^mu.Context, label: string, v: ^[3]f64, low, high: f64) {
		slide(ui, fmt.tprintf("%s red", label), &v.r, low, high)
		slide(ui, fmt.tprintf("%s green", label), &v.g, low, high)
		slide(ui, fmt.tprintf("%s blue", label), &v.b, low, high)
	}
	// A part of the panel, with the time its passes take.
	section :: proc(o: ^Overlay, title: string, open: bool, passes: ..string) -> bool {
		if .ACTIVE not_in mu.header(&o.ui, title, open ? {.EXPANDED} : {}) do return false
		ms := 0.0
		for row in o.rows do for name in passes do if row.key.source == .GPU && row.key.name == name do ms += row.median
		if len(passes) > 0 {
			mu.layout_row(&o.ui, {-1})
			mu.label(&o.ui, ms > 0 ? fmt.tprintf("GPU %.2f ms", ms) : "GPU: nothing, it is off")
		}
		return true
	}

	if section(o, "Resolution and edges", true, "resolve", "upscale", "fxaa", "smaa edges", "smaa weights", "smaa mix", "show") do sharpness_panel(ui, p, r)
	if section(o, "Grading and film", true, "color table", "post") {
		choose_one(ui, "Tone", &now.tone)
		if now.tone == .Filmic {
			slide(ui, "Film contrast", &k.film_contrast, 0.8, 3)
			slide(ui, "Film shoulder", &k.film_shoulder, 0.5, 1)
			slide(ui, "Film white", &k.film_white, 5, 5000, "x grey", .Powers, format = "%.0f")
		}
		slide(ui, "Brighter", &k.stops, -4, 4, "stops")
		slide(ui, "Contrast", &k.contrast, 0.5, 2)
		slide(ui, "Saturation", &k.saturation, 0, 2)
		slide(ui, "Vibrance", &k.vibrance, -1, 1)
		slide(ui, "White", &r.env.exposure.white, 2000, 12_000, "K", format = "%.0f")
		slide(ui, "Green to magenta", &k.tint, -1, 1)
		slide(ui, "Pale lights", &k.pale_lights, 0, 1)
		if r.develop.look_side > 0 do slide(ui, "Look from the file", &k.look, 0, 1)
	}
	if section(o, "Colours of dark, middle and bright", false) {
		three(ui, "Lift", &k.lift, -0.1, 0.1)
		three(ui, "Gamma", &k.gamma, 0.5, 2)
		three(ui, "Gain", &k.gain, 0, 2)
		three(ui, "Shadows", &k.shadows, 0, 2)
		three(ui, "Middle", &k.middle, 0, 2)
		three(ui, "Lights", &k.lights, 0, 2)
	}
	if section(o, "Channel mixer", false) {
		three(ui, "Red from", &k.mix_red, -1, 2)
		three(ui, "Green from", &k.mix_green, -1, 2)
		three(ui, "Blue from", &k.mix_blue, -1, 2)
	}
	if section(o, "Local exposure", false, "areas") {
		slide(ui, "Open shadows", &k.open_shadows, 0, 1)
		slide(ui, "Hold lights", &k.hold_lights, 0, 1)
		slide(ui, "Detail", &k.local_contrast, -1, 1)
	}
	if section(o, "Lens", false, "glare", "lens") {
		slide(ui, "Glare", &k.glare, 0, 0.5)
		slide(ui, "Reflections of the sun", &k.flare, 0, 2)
		slide(ui, "Sharpen", &k.sharpen, 0, 1)
		slide(ui, "Colour fringes", &k.fringe, 0, 10)
		slide(ui, "Distortion", &k.distortion, -0.3, 0.5)
		slide(ui, "Vignette", &k.vignette, 0, 1)
		slide(ui, "Vignette begins", &k.vignette_size, 0, 0.95)
		slide(ui, "Vignette round", &k.vignette_round, 0, 1)
		slide(ui, "Grain", &k.grain, 0, 1)
		slide(ui, "Grain size", &k.grain_size, 1, 8)
		slide(ui, "Grain colour", &k.grain_color, 0, 1)
	}
	if section(o, "Depth of field", false, "defocus") {
		slide(ui, "Strength (1: real)", &k.defocus, 0, 8)
		slide(ui, "F-stop", &k.f_stop, 0.7, 32, "", .Powers, format = "f/%.1f")
		slide(ui, "Sensor width", &k.sensor, 4, 70, "mm", format = "%.0f")
		slide(ui, "Focus (0: by itself)", &k.focus, 0, 200, "m", format = "%.1f")
		slide(ui, "Focus speed", &k.focus_speed, 0.5, 20)
		slide(ui, "Blades", &k.blades, 0, 12, format = "%.0f")
		slide(ui, "Round blades", &k.blade_curve, 0, 1)
		slide(ui, "Squeeze", &k.squeeze, 0.5, 3)
	}
	if section(o, "Motion blur", false, "motion blur") {
		slide(ui, "Of the camera", &k.camera_blur, 0, 1)
		slide(ui, "Of things", &k.object_blur, 0, 1)
		slide(ui, "Shutter", &k.shutter, 0, 360, "deg", format = "%.0f")
		slide(ui, "Longest", &k.longest_blur, 0, 0.1, "% of the height", factor = 100, format = "%.1f")
		if !render.with_history(r.settings) {
			mu.layout_row(ui, {-1})
			mu.label(ui, "needs temporal anti-aliasing, which knows how things move")
		}
	}
	if len(r.volumes) > 0 && section(o, "Volumes, from the file", false) {
		mu.layout_row(ui, {-1})
		for v, i in r.volumes do mu.label(ui, fmt.tprintf("%d: radius %.0f m, fade %.0f m, weight %.2f, priority %.0f", i, v.radius, v.fade, v.weight, v.priority))
	}

	k.blades = f64(int(k.blades + 0.5))
	render.validate_picture(k)
	// Pulling a slider changes the picture in every frame, but is one step to undo.
	if stepped do p.holding = false
	else if now != p.last && !p.holding do note_change(p, p.last)
	if !stepped do p.holding = .LEFT in ui.mouse_down_bits && (p.holding || now != p.last)
	p.last = now
	r.picture, r.tone = now.picture, now.tone
}

// The ways from the resolution inside to that of the display. Only those that work here are in the list.
@(private)
OWN_WAYS := [?]struct {
	name:  string,
	scale: f32,
}{{"Native", 1}, {"Native TAA", 1}, {"Own temporal upscaling", 0.67}}

@(private)
sharpness_panel :: proc(ui: ^mu.Context, p: ^Picture_Panel, r: ^render.Renderer) {
	s := &r.settings
	aa, upscaler, scale := s.anti_aliasing, s.upscaler, s.render_scale
	vendors := gpu.upscalers()
	way := aa != .Temporal ? 0 : scale >= 1 ? 1 : 2
	for v, i in vendors do if v.name == upscaler do way = len(OWN_WAYS) + i
	count := len(OWN_WAYS) + len(vendors)

	mu.layout_row(ui, {150, 24, 170, 24})
	mu.label(ui, "Way")
	mu.push_id(ui, "way")
	turn := 0
	if .SUBMIT in mu.button(ui, "<") do turn = count - 1
	mu.label(ui, way < len(OWN_WAYS) ? OWN_WAYS[way].name : vendors[way - len(OWN_WAYS)].name)
	if .SUBMIT in mu.button(ui, ">") do turn = 1
	mu.pop_id(ui)
	if turn != 0 {
		way = (way + turn) % count
		if way < len(OWN_WAYS) do aa, upscaler, scale = way == 0 ? .SMAA : .Temporal, "", OWN_WAYS[way].scale
		else do aa, upscaler, scale = .Temporal, vendors[way - len(OWN_WAYS)].name, 0.67
	}
	vendor, there := gpu.find_upscaler(upscaler)
	if !there || vendor.kind == .Spatial {
		choose_one(ui, "Edges", &aa)
		if aa == .SMAA {
			choose_one(ui, "Quality of edges", &r.smaa.quality)
			mu.checkbox(ui, "Look for edges in the depth, too", &r.smaa.depth_edges)
		}
	}

	if !p.pulling do p.pulled = f64(scale)
	if slide(ui, "Resolution inside", &p.pulled, 0.25, 1, "%", factor = 100, format = "%.0f") do p.pulling = true
	if p.pulling && .LEFT not_in ui.mouse_down_bits do scale, p.pulling = f32(p.pulled), false
	ms, lowest := s.frame_budget, f64(s.lowest_scale)
	slide(ui, "GPU per frame", &ms, 0, 33, "ms", format = "%.1f")
	slide(ui, "May go down to", &lowest, 0, 1, "%", factor = 100, format = "%.0f")
	s.frame_budget, s.lowest_scale = ms, f32(lowest)
	mu.layout_row(ui, {-1})
	mu.label(ui, fmt.tprintf("now %d x %d inside", r.scene.desc.width, r.scene.desc.height))
	if aa != s.anti_aliasing || upscaler != s.upscaler || scale != s.render_scale {
		if !render.set_sharpness(r, aa, upscaler, scale) do mu.label(ui, "that did not work; see the terminal")
	}
}
