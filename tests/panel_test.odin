package tests

import "../engine/landscape"
import "../engine/overlay"
import "../engine/render"
import "base:runtime"
import "core:log"
import "core:slice"
import "core:testing"
import mu "vendor:microui"

// Uses the panels like a person does: finds a control by the words beside it, moves the pointer there and clicks.

@(private)
Hand :: struct {
	s: ^Stage,
	o: ^overlay.Overlay,
}

@(private)
hand_frame :: proc(h: ^Hand) {
	gpu_frame(h.s, proc(data: rawptr) {
		h := (^Hand)(data)
		overlay.draw(h.o, h.s.r, h.s.target, {})
	}, h)
	// As the program does.
	if q := h.o.outdoors.quality; h.o.outdoors.visible && q != h.s.r.settings.quality do render.set_quality(h.s.r, q, h.o.outdoors.custom)
}

// Where the interface wrote a text in the last frame, inside what is visible.
@(private)
find_text :: proc(h: ^Hand, text: string) -> (at: mu.Vec2, ok: bool) {
	command: ^mu.Command
	clip := mu.Rect{0, 0, 1e6, 1e6}
	for variant in mu.next_command_iterator(&h.o.ui, &command) {
		#partial switch c in variant {
		case ^mu.Command_Clip: clip = c.rect
		case ^mu.Command_Text:
			if c.str == text && c.pos.y >= clip.y && c.pos.y + 8 < clip.y + clip.h do return c.pos, true
		}
	}
	return
}

// Presses and lets go, with a frame for each, `right` of the text. `wheel`: a place in the panel, to scroll it.
@(private)
click :: proc(h: ^Hand, text: string, right: i32 = 4, wheel := [2]i32{380, 400}) -> bool {
	at, ok := find_text(h, text)
	if !ok {
		// Farther down in the panel: scroll until it shows.
		for _ in 0 ..< 60 {
			mu.input_mouse_move(&h.o.ui, wheel.x, wheel.y)
			mu.input_scroll(&h.o.ui, 0, 60)
			hand_frame(h)
			if at, ok = find_text(h, text); ok do break
		}
		// The panel moves one frame after the wheel.
		hand_frame(h)
		at, ok = find_text(h, text)
	}
	if !ok do return false
	x, y := at.x + right, at.y + 6
	mu.input_mouse_move(&h.o.ui, x, y)
	for _ in 0 ..< 2 do hand_frame(h) // the interface first finds the panel under the pointer, then the control
	if !overlay.mouse_down(h.o, x, y) do return false
	hand_frame(h)
	mu.input_mouse_up(&h.o.ui, x, y, .LEFT)
	hand_frame(h)
	return true
}

@(test)
picture_panel_takes_clicks :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.weather = .Low, false
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 1280, 720, .Clear)) do return
	defer stage_end(&s)
	stage_settle(&s)
	o := new(overlay.Overlay)
	defer free(o)
	if !testing.expect(t, overlay.init(o, 1)) do return
	h := Hand{&s, o}
	testing.expect(t, !overlay.wants_mouse(o, 300, 100), "no panel, so the mouse belongs to the game")
	o.picture.visible = true
	for _ in 0 ..< 3 do hand_frame(&h)
	testing.expect(t, overlay.wants_mouse(o, 300, 100), "F6 alone has to get the mouse")
	testing.expect(t, !overlay.wants_mouse(o, 1200, 700), "beside the panel it belongs to the game")

	before := stage_picture(&s)
	defer delete(before)
	testing.expect(t, click(&h, "Contrast", 300), "cannot click the slider")
	testing.expectf(t, s.r.picture.contrast > 1.3, "the slider left the contrast at %.2f", s.r.picture.contrast)
	for _ in 0 ..< 20 do hand_frame(&h)
	after := stage_picture(&s)
	defer delete(after)
	log.infof("contrast %.2f, pictures %.1f dB alike", s.r.picture.contrast, likeness(before, after))
	testing.expect(t, likeness(before, after) < 40, "the picture did not change")
	testing.expect(t, click(&h, "Undo"))
	testing.expect(t, s.r.picture.contrast == 1, "undo did nothing")
	testing.expect(t, click(&h, "Redo"))
	testing.expect(t, s.r.picture.contrast > 1.3, "redo did nothing")
	testing.expect(t, click(&h, "Neutral"))
	testing.expect(t, s.r.picture == render.NEUTRAL_PICTURE)
}

// Shapes the land with the mouse: a stroke on the ground, one that begins on the panel, undoing, a road, and layers.
@(test)
landscape_panel_shapes_the_land :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	l := landscape.make_landscape(512, 4)
	defer landscape.destroy(l)
	for &h in l.base do h = 200
	landscape.compose(l, landscape.whole(l))
	maps: render.Maps
	defer render.destroy_maps(&maps)
	land, problem := render.show_landscape(&maps, l, dry_place(9))
	if !testing.expect(t, problem == "", problem) do return
	defer render.hide_landscape(land)
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.weather, settings.maps, settings.anti_aliasing, settings.render_scale = .Low, false, &maps, .Off, 1
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 1280, 720, .Clear)) do return
	defer stage_end(&s)
	stage_look(&s, 0, -25)
	stage_settle(&s)
	o := new(overlay.Overlay)
	defer free(o)
	if !testing.expect(t, overlay.init(o, 1)) do return
	defer overlay.destroy(o)
	o.land.shown, o.land.visible = land, true
	h := Hand{&s, o}
	hand :: proc(h: ^Hand, x, y: f32, down: bool) {
		overlay.landscape_hand(h.o, h.s.r, h.s.camera, {1280, 720}, {x, y}, down)
		hand_frame(h)
	}
	for _ in 0 ..< 3 do hand(&h, 900, 500, false)
	before := slice.clone(l.height)
	defer delete(before)
	bare := stage_picture(&s)
	defer delete(bare)
	at, there := o.land.aim.?
	testing.expect(t, there && len(o.land.ring) > 40, "no brush is seen on the ground")
	// On the panel, the button belongs to the panel.
	hand(&h, 100, 300, true)
	hand(&h, 100, 300, false)
	testing.expect(t, slice.equal(l.height, before), "a press on the panel shaped the land")
	o.land.brush.radius = 30
	for i in 0 ..< 12 do hand(&h, 900 - f32(i) * 8, 500, true)
	hand(&h, 800, 500, false)
	testing.expectf(t, landscape.height_at(l, at) > 201, "the brush left %.2f m of 200", landscape.height_at(l, at))
	testing.expect(t, len(l.undo) == 1, "one stroke must be one step")
	for _ in 0 ..< 30 do hand(&h, 1270, 5, false)
	shaped := stage_picture(&s)
	defer delete(shaped)
	testing.expectf(t, likeness(bare, shaped) < 38, "the hill is not seen (%.1f dB)", likeness(bare, shaped))
	testing.expect(t, click(&h, "Undo"))
	hand(&h, 1270, 5, false)
	testing.expect(t, slice.equal(l.height, before), "Undo did not bring the land back")
	testing.expect(t, click(&h, "Redo"))
	testing.expect(t, !slice.equal(l.height, before), "Redo did nothing")
	overlay.landscape_key(o, .Undo)
	// A road by three clicks, some forty metres long as the eye is close to the ground.
	o.land.work = .Road
	for p in ([3][2]f32{{700, 600}, {850, 450}, {1100, 420}}) {
		hand(&h, p.x, p.y, true)
		hand(&h, p.x, p.y, false)
	}
	painted := 0
	for p in l.paint do if p.amount > 200 do painted += 1
	testing.expectf(t, len(o.land.points) == 3 && painted > 5, "the road has %d points and covers %d samples", len(o.land.points), painted)
	overlay.landscape_key(o, .Finish)
	// A piece of land with a hill, copied and put down elsewhere, in one step that can be taken back.
	o.land.work = .Brush
	for i in 0 ..< 12 do hand(&h, 900 - f32(i) * 8, 500, true)
	hand(&h, 800, 500, false)
	o.land.work = .Copy
	hand(&h, 500, 500, true)
	hand(&h, 1200, 85, true)
	hand(&h, 1200, 85, false)
	steps := len(l.undo)
	testing.expectf(t, o.land.work == .Paste && len(o.land.piece.heights) >= 64 && len(l.undo) == steps, "nothing was copied: %s", o.land.message)
	had := slice.clone(l.height)
	defer delete(had)
	for _ in 0 ..< 3 do hand(&h, 900, 120, true) // held for three frames, but pasted once
	hand(&h, 900, 120, false)
	testing.expectf(t, len(l.undo) == steps + 1 && !slice.equal(l.height, had), "pasting made %d steps", len(l.undo) - steps)
	overlay.landscape_key(o, .Undo)
	testing.expect(t, slice.equal(l.height, had), "Undo did not take the pasted piece away")
	layers := len(l.layers)
	testing.expect(t, click(&h, "New layer"))
	testing.expect(t, len(l.layers) == layers + 1, "no new layer")
}
