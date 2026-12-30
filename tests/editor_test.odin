package tests

import "../engine/material"
import "../engine/overlay"
import "../engine/render"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import mu "vendor:microui"

// Uses the editor of materials like a person does, with the pointer on pins and nodes.

@(private = "file")
pull :: proc(h: ^Hand, from, to: [2]i32) {
	mu.input_mouse_move(&h.o.ui, from.x, from.y)
	for _ in 0 ..< 2 do hand_frame(h)
	overlay.mouse_down(h.o, from.x, from.y)
	hand_frame(h)
	for i in i32(1) ..= 4 {
		mu.input_mouse_move(&h.o.ui, from.x + (to.x - from.x) * i / 4, from.y + (to.y - from.y) * i / 4)
		hand_frame(h)
	}
	mu.input_mouse_up(&h.o.ui, to.x, to.y, .LEFT)
	for _ in 0 ..< 2 do hand_frame(h)
}

@(private = "file")
press :: proc(h: ^Hand, key: overlay.Editor_Key) {
	overlay.editor_key(h.o, key)
	for _ in 0 ..< 2 do hand_frame(h)
}

@(private = "file")
all_done :: proc(t: ^testing.T, h: ^Hand, m: ^render.Materials) {
	start := time.tick_now()
	// What is ready only now is drawn in the next frames.
	for calm := 0; calm < 6; calm = render.materials_pending(m) > 0 ? 0 : calm + 1 {
		hand_frame(h)
		if time.duration_seconds(time.tick_since(start)) > 30 {
			testing.expect(t, false, "shaders never came")
			return
		}
	}
}

@(test)
editor_changes_materials :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	folder := fmt.tprintf("build/test_editor_%d", os.get_pid())
	os.remove_all(folder)
	defer os.remove_all(folder)
	testing.expect(t, os.make_directory_all(folder) == nil)
	path := fmt.tprintf("%s/one.json", folder)
	TEXT :: `{version: 1, nodes: [
		{name: "color", kind: "Color_Parameter", at: [0, 0], in: {Value: [0.8, 0.1, 0.1]}},
		{name: "rough", kind: "Number_Parameter", at: [0, 120], in: {Value: 0.4}},
		{name: "noise", kind: "Noise", at: [0, 240]},
		{name: "out", kind: "Output", at: [420, 0], in: {Base_Color: "color.Out", Roughness: 0.5}},
	]}`
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string(TEXT)) == nil)
	m: render.Materials
	things: render.Things
	problem := render.open_materials(&m, folder)
	testing.expectf(t, problem == "", "%s", problem)
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.weather, settings.things, settings.materials = .Low, false, &things, &m
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 1280, 720, .Clear)) do return
	o := new(overlay.Overlay)
	defer {
		stage_end(&s)
		overlay.destroy_editor(&o.editor)
		free(o)
		render.destroy_things(&things)
		render.close_materials(&m)
	}
	if !testing.expect(t, overlay.init(o, 1)) do return
	h := Hand{&s, o}
	SIDE :: [2]i32{1060, 500}
	number: int
	number, problem = render.use_material(&m, "one")
	testing.expectf(t, problem == "", "%s", problem)
	ball := render.add_ball(&things)
	body := render.make_body(ball, s.camera.position + s.camera.forward * 6)
	body.material = number
	append(&things.bodies, body)
	o.editor.visible = true
	all_done(t, &h, &m)
	testing.expect(t, o.editor.drawn, "no picture of the material")
	graph :: proc(m: ^render.Materials) -> ^material.Graph { return m.set.materials[0].graph }
	place :: proc(t: ^testing.T, h: ^Hand, node: string, pin := "", out := false, at := #caller_location) -> [2]i32 {
		p, ok := overlay.editor_place(h.o, h.s.r, node, pin, out)
		testing.expectf(t, ok, "%s %s is not there", node, pin, loc = at)
		return p
	}
	rough_from :: proc(m: ^render.Materials) -> int {
		g := graph(m)
		out := material.output_node(g)
		for p, i in material.pins_of(&g.nodes[out]) do if p.name == "Roughness" do return g.nodes[out].inputs[i].from
		return -2
	}
	made :: proc(m: ^render.Materials) -> int { return m.compiler.compiled + m.compiler.hits }

	// A wire makes another shader.
	before := made(&m)
	pull(&h, place(t, &h, "rough", "Out", true), place(t, &h, "out", "Roughness"))
	testing.expect_value(t, rough_from(&m), 1)
	all_done(t, &h, &m)
	testing.expect(t, made(&m) > before, "no new shader")

	// Moving a node does not, and neither does a parameter.
	before = made(&m)
	at := place(t, &h, "noise")
	old := graph(&m).nodes[2].at
	pull(&h, at, at + {60, 30})
	testing.expectf(t, graph(&m).nodes[2].at != old, "the node stayed at %v", old)
	all_done(t, &h, &m)
	testing.expect_value(t, made(&m), before)
	testing.expect(t, click(&h, "rough", 170, SIDE), "cannot click the slider")
	value, _ := material.parameter_of(&m.set, 0, {name = "rough", kind = .Number, usual = 0.4})
	testing.expectf(t, value.x != 0.4, "the slider left %v", value.x)
	all_done(t, &h, &m)
	testing.expect_value(t, made(&m), before)

	// Back through all three, and forward again.
	press(&h, .Undo)
	value, _ = material.parameter_of(&m.set, 0, {name = "rough", kind = .Number, usual = 0.4})
	testing.expect_value(t, value.x, 0.4)
	press(&h, .Undo)
	testing.expect_value(t, graph(&m).nodes[2].at, old)
	press(&h, .Undo)
	testing.expect_value(t, rough_from(&m), -1)
	press(&h, .Redo)
	testing.expect_value(t, rough_from(&m), 1)

	// What does not fit is refused and told. A picture of a node, its twin, and both gone.
	pull(&h, place(t, &h, "rough", "Out", true), place(t, &h, "color"))
	testing.expect_value(t, len(graph(&m).nodes), 4)
	pull(&h, place(t, &h, "noise"), place(t, &h, "noise"))
	testing.expect(t, click(&h, "Show its picture", -14, SIDE))
	all_done(t, &h, &m)
	shown := false
	for k in o.editor.shows do shown ||= k.hidden > 0 && k.drawn
	testing.expect(t, shown, "no picture of the node")
	press(&h, .Double)
	testing.expect_value(t, len(graph(&m).nodes), 5)
	press(&h, .Delete)
	testing.expect_value(t, len(graph(&m).nodes), 4)

	testing.expect(t, click(&h, "Save"))
	written, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil && strings.contains(string(written), `"Roughness": "rough"`), string(written))
	testing.expect(t, click(&h, "New instance"))
	all_done(t, &h, &m)
	made_one := m.set.materials[o.editor.number]
	testing.expectf(t, made_one.parent == 0 && made_one.name == "one_instance", "%s", made_one.name)
	for g in m.groups do testing.expectf(t, g.problem == "", "%s", g.problem)
	save_target(s.target, "build/pictures/editor.ppm")
}
