package tests

import "../engine/overlay"
import "../engine/render"
import "base:runtime"
import "core:log"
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
