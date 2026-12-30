package overlay

import "../gpu"
import "../render"
import "core:fmt"
import "core:math"
import "core:math/linalg"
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
	probe:   int, // that the panel shows
	size:    [2]int, // of the picture, whatever the window; zero follows the window. The program checks it
	wish:    Picture_Wish, // for the program to do
	told:    string, // what came of it; owned by the program
}

Picture_Wish :: enum {
	None,
	Save_PNG,
	Save_EXR,
	Measure,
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
		p.message = render.save_picture_file(p.path, {now.tone, now.picture, r.volumes, r.reflections.probes}) == "" ? "saved" : "could not save"
	}
	if .SUBMIT in mu.button(ui, "Load") && !p.apart {
		file := render.Picture_File{now.tone, now.picture, r.volumes, {}}
		problem := render.load_picture_file(p.path, &file)
		now, r.volumes = {file.picture, file.tone}, file.volumes
		if problem == "" do render.replace_probes(r, file.probes[:])
		delete(file.probes)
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
	if section(o, "Size, saving and measuring", false, "preview") do size_panel(ui, p, r)
	if r.settings.outdoors && section(o, "Reflections", false, "mirror", "mirror light", "probe", "probe light", "probe blur") do reflections_panel(ui, p, r)
	if r.settings.crowd != nil && section(o, "GPU-driven rendering", false, "crowd update", "crowd look", "crowd in the sun", "crowd in mirrors", "farthest depth", "crowd look again", "scene again") do crowd_panel(ui, r)
	if section(o, "Textures and memory", false, "texture wishes") do textures_panel(ui, r)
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

// The size of the picture does not depend on the display. What does not work here is said and not made smaller.
@(private)
size_panel :: proc(ui: ^mu.Context, p: ^Picture_Panel, r: ^render.Renderer) {
	at := 0
	for s, i in render.SIZES do if s.size == p.size do at = i + 1
	mu.layout_row(ui, {150, 24, 170, 24})
	mu.label(ui, "Size of the picture")
	mu.push_id(ui, "size")
	turn := 0
	if .SUBMIT in mu.button(ui, "<") do turn = -1
	names := render.SIZES
	mu.label(ui, p.size == {} ? "as the window" : at == 0 ? fmt.tprintf("%d x %d", p.size.x, p.size.y) : fmt.tprintf("%s, %d x %d", names[at - 1].name, p.size.x, p.size.y))
	if .SUBMIT in mu.button(ui, ">") do turn = 1
	mu.pop_id(ui)
	if turn != 0 {
		at = clamp(at + turn, 0, len(names))
		p.size = at == 0 ? {} : names[at - 1].size
	}
	mu.layout_row(ui, {100, 100, -1})
	if .SUBMIT in mu.button(ui, "Save PNG") do p.wish = .Save_PNG
	if .SUBMIT in mu.button(ui, "Save EXR") do p.wish = .Save_EXR
	if .SUBMIT in mu.button(ui, "Measure 120 frames, without the display") do p.wish = .Measure
	mu.layout_row(ui, {-1})
	mu.label(ui, fmt.tprintf("inside %d x %d; the GPU holds %.1f of at most %.1f GB", r.scene.desc.width, r.scene.desc.height, f64(gpu.allocated()) / 1e9, f64(render.memory_limit()) / 1e9))
	if p.told != "" do mu.text(ui, p.told)
}

// What the GPU, or the CPU, leaves out of a crowd.
@(private)
crowd_panel :: proc(ui: ^mu.Context, r: ^render.Renderer) {
	k, n, c := &r.crowd_look, r.crowd.numbers, r.settings.crowd
	choose_one(ui, "Chosen by the", &k.way)
	choose_one(ui, "Hidden things", &k.hidden)
	slide(ui, "Error that may show", &k.error, 0.1, 16, "pixels", .Powers)
	slide(ui, "Smallest thing", &k.smallest, 0, 8, "pixels")
	slide(ui, "Coarser in shadows", &k.shadow_error, 1, 16, "times", .Powers)
	slide(ui, "Coarser in mirrors", &k.side_error, 1, 16, "times", .Powers)
	mu.layout_row(ui, {-1})
	mu.checkbox(ui, "Hold what is seen, to look at it from elsewhere", &k.frozen)
	for show in ([3]struct { label: string, view: render.Debug_View }{{"Show levels of detail", .Crowd_Levels}, {"Show chunks", .Crowd_Chunks}, {"Show the farthest depth", .Farthest_Depth}}) {
		on := r.debug == show.view
		if .CHANGE in mu.checkbox(ui, show.label, &on) do r.debug = on ? show.view : .None
	}
	mu.label(ui, fmt.tprintf("%d in %d chunks, %d shapes; %d sent in this frame, %d wait", c.count, len(c.chunks), len(c.shapes), c.sent, len(c.changed)))
	if k.way == .CPU {
		mu.label(ui, "the CPU tells no numbers")
		return
	}
	mu.label(ui, fmt.tprintf("drawn %d with %d triangles, %d of them in the second step%s", n.drawn, n.triangles, n.late, k.hidden == .Auto ? (r.crowd.pays ? "; hidden ones are left out" : "; not much is hidden") : ""))
	mu.label(ui, fmt.tprintf("left out: %d beside the picture, %d hidden, %d too small", n.outside, n.hidden, n.small))
	mu.label(ui, fmt.tprintf("%d chunks looked into; room for %d%s", n.chunks, r.crowd.room, n.lost > 0 ? fmt.tprintf(", %d lost", n.lost) : ""))
}

// What is streamed to the GPU, how it gets there, and the limit for all of its memory.
@(private)
textures_panel :: proc(ui: ^mu.Context, r: ^render.Renderer) {
	say :: proc(ui: ^mu.Context, name, text: string, color := WHITE) {
		mu.layout_row(ui, {150, -1})
		line(ui, color, name, text)
	}
	m := &r.memory
	limit := f64(m.limit)
	if slide(ui, "Limit for memory", &limit, 256e6, max(f64(render.memory_limit()), 512e6), "MB", .Powers, 1e-6, "%.0f") do r.settings.memory_budget = int(limit)
	say(ui, "held in all", fmt.tprintf("%s, of that %s streamed", bytes_text(f64(m.total)), bytes_text(f64(m.streamed))))
	if m.over > 0 do say(ui, "above the limit", bytes_text(f64(m.over)), RED)

	all := render.textures_in_use(r)
	if len(all) == 0 {
		mu.layout_row(ui, {-1})
		mu.label(ui, "no pictures in pages")
	}
	for t, i in all {
		mu.push_id(ui, uintptr(i + 1))
		defer mu.pop_id(ui)
		n := &t.numbers
		say(ui, "pictures in pages", fmt.tprintf("%d; %d pages on their way", len(t.pictures), render.textures_pending(t)))
		say(ui, "room for pages", fmt.tprintf("%d + %d + %d of at most %d + %d + %d layers", t.layers[0], t.layers[1], t.layers[2], t.settings.folder_layers, t.settings.single_layers, t.settings.light_layers))
		say(ui, "seen just now", fmt.tprintf("%d pages, %d missing; %.0f %% of the room", n.seen, n.missing, n.full * 100))
		say(ui, "coarser than asked", fmt.tprintf("%.2f mips, and all by %.2f to fit", n.coarser, n.bias))
		say(ui, "copied", fmt.tprintf("%d now, %d since the start, %s", n.copied, n.copied_all, bytes_text(f64(n.bytes_all))))
		thrown, refused := 0, 0
		for c in t.caches {
			thrown += c.evicted
			refused += c.refused
		}
		say(ui, "thrown out", fmt.tprintf("%d; %d found no place, %d not wanted any more", thrown, refused, n.dropped))
		middle, slow := render.page_latency(t)
		say(ui, "from wish to picture", fmt.tprintf("%.0f ms, 95 %% below %.0f ms", middle, slow))
		if n.failed > 0 do say(ui, "could not be read", fmt.tprintf("%d pages", n.failed), RED)
		shown := 0
		for p in t.pictures do if p.problem != "" && shown < 4 {
			shown += 1
			mu.layout_row(ui, {-1})
			line(ui, RED, p.problem)
		}
		bias := f64(t.extra_bias)
		if slide(ui, "Coarser by", &bias, -1, 4, "mips") do t.extra_bias = f32(bias)
		slide(ui, "Look ahead", &t.settings.ahead, 0, 0.5, "s")
		mu.layout_row(ui, {150, -1})
		mu.checkbox(ui, "Hold the pages", &t.frozen)
		if .SUBMIT in mu.button(ui, "Forget all pages") do render.forget_pages(t)
	}
	if g := &r.terrain.pages; r.settings.ground_pages && g.layers > 0 {
		n := &g.numbers
		say(ui, "ground, mixed", fmt.tprintf("%d pages seen, %d missing, room for %d; all %.2f mips coarser", n.seen, n.missing, len(g.places), n.bias))
		say(ui, "drawn", fmt.tprintf("%d now, %d since the start, %d of them again", n.baked, n.baked_all, n.again_all))
		mu.layout_row(ui, {-1})
		mu.checkbox(ui, "Hold the pages of the ground", &g.frozen)
	}
	if r.settings.scatter && r.settings.models != nil {
		k := &r.settings.models.mips
		say(ui, "trees and stones", fmt.tprintf("%d pictures, %s", k.layers, bytes_text(f64(render.mips_bytes(k)))))
		say(ui, "256, 1024, 2048 pixels", fmt.tprintf("%d, %d, %d; all %.2f mips coarser to fit", k.numbers.fine[0], k.numbers.fine[1], k.numbers.fine[2], k.numbers.bias))
		mu.layout_row(ui, {-1})
		mu.checkbox(ui, "Hold the pictures of trees", &k.frozen)
	}
	mu.layout_row(ui, {-1})
	for v in int(render.PICTURE_VIEWS[0]) ..= int(render.PICTURE_VIEWS[1]) {
		view := render.Debug_View(v)
		on := r.debug == view
		if .CHANGE in mu.checkbox(ui, fmt.tprintf("%v", view), &on) do r.debug, r.debug_layer = on ? view : .None, 0
	}
	if r.debug == .Picture_Pool && len(all) > 0 {
		k := f64(r.debug_layer)
		if slide(ui, "Which layer", &k, 0, f64(max(all[0].layers[0] + all[0].layers[1] - 1, 1)), format = "%.0f") do r.debug_layer = int(k + 0.5)
	}
}

// Mirrors come from the world; probes can be placed here.
@(private)
reflections_panel :: proc(ui: ^mu.Context, p: ^Picture_Panel, r: ^render.Renderer) {
	rf := &r.reflections
	whole :: proc(ui: ^mu.Context, label: string, v: ^int, low, high: f64, unit := "") {
		x := f64(v^)
		if slide(ui, label, &x, low, high, unit, format = "%.0f") do v^ = int(x + 0.5)
	}
	steps := f64(r.quality.mirror_steps)
	mu.layout_row(ui, {-1})
	mu.label(ui, steps > 0 ? fmt.tprintf("rays through the picture: %.0f steps (quality, F5)", steps) : "rays through the picture: off (quality, F5)")
	mu.label(ui, fmt.tprintf("%d mirrors, %d seen now", len(rf.mirrors), r.reflections.view_count - int(rf.job > 0 && rf.step <= 6 && rf.view_count > 0)))
	slide(ui, "Resolution in mirrors", &rf.look.mirror_scale, 0.1, 1, "%", factor = 100, format = "%.0f")
	whole(ui, "Mirrors every", &rf.look.mirror_every, 1, 8, "frames")
	size := math.log2(f64(rf.look.probe_size))
	if slide(ui, "Probe size", &size, 5, 9, "", format = "2^%.0f") do rf.look.probe_size = 1 << uint(size + 0.5)
	slide(ui, "Memory of probes", &rf.look.probe_memory, 1, 64, "MB", format = "%.0f")

	mu.layout_row(ui, {24, 100, 24, 80, 80, -1})
	if .SUBMIT in mu.button(ui, "<") do p.probe -= 1
	mu.label(ui, len(rf.probes) > 0 ? fmt.tprintf("probe %d of %d", clamp(p.probe, 0, len(rf.probes) - 1) + 1, len(rf.probes)) : "no probes")
	if .SUBMIT in mu.button(ui, ">") do p.probe += 1
	if .SUBMIT in mu.button(ui, "Add here") {
		append(&rf.probes, render.Reflection_Probe{place = r.camera.position, turn = linalg.quaternion_between_two_vector3_f64({0, 1, 0}, linalg.normalize(r.camera.position)), size = 5, fade = 1})
		p.probe = len(rf.probes) - 1
	}
	p.probe = clamp(p.probe, 0, max(len(rf.probes) - 1, 0))
	if .SUBMIT in mu.button(ui, "Remove") && len(rf.probes) > 0 {
		render.remove_probe(r, p.probe)
		p.probe = clamp(p.probe, 0, max(len(rf.probes) - 1, 0))
	}
	mu.layout_row(ui, {-1})
	balls := r.debug == .Reflection_Probes
	if .CHANGE in mu.checkbox(ui, "Show probes and their volumes", &balls) do r.debug = balls ? .Reflection_Probes : .None
	if len(rf.probes) == 0 do return
	q := &rf.probes[p.probe]
	mu.label(ui, q.off ? "off" : q.state.slot > 0 ? fmt.tprintf("picture taken %.0f s ago", r.seconds - q.state.seconds) : "waits for its turn, or for memory")
	mu.layout_row(ui, {100, 100, 100, -1})
	on := !q.off
	mu.checkbox(ui, "On", &on)
	q.off = !on
	mu.checkbox(ui, "Ball", &q.ball)
	mu.checkbox(ui, "Moving", &q.moving)
	if .SUBMIT in mu.button(ui, "Bring here") do q.place = r.camera.position
	slide(ui, q.ball ? "Radius" : "Half width", &q.size.x, 0.5, 200, "m", .Powers, format = "%.1f")
	if !q.ball {
		slide(ui, "Half height", &q.size.y, 0.5, 200, "m", .Powers, format = "%.1f")
		slide(ui, "Half depth", &q.size.z, 0.5, 200, "m", .Powers, format = "%.1f")
	}
	slide(ui, "Fade", &q.fade, 0, 20, "m")
	slide(ui, "Priority", &q.priority, 0, 10, format = "%.0f")
	slide(ui, "Eye sideways", &q.eye.x, -20, 20, "m")
	slide(ui, "Eye up", &q.eye.y, -20, 20, "m")
	slide(ui, "Eye along", &q.eye.z, -20, 20, "m")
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
