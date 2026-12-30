package tests

import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:testing"

// Decals on a wall: they change what lies in their box, by the share they have, in their order, and nothing else.
@(test)
decals_change_what_lies_in_them :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	folder := fmt.tprintf("build/test_decals_%d", os.get_pid())
	defer os.remove_all(folder)
	testing.expect(t, os.make_directory_all(folder) == nil)
	// Its left half is red and its right half green, which also tells which way it lies; the upper half is smoother.
	TEXT :: `{version: 1, nodes: [
		{name: "uv", kind: "UV"}, {name: "s", kind: "Split", in: {A: "uv.Out"}},
		{name: "right", kind: "Step", in: {Edge: 0.5, A: "s.X"}}, {name: "low", kind: "Step", in: {Edge: 0.5, A: "s.Y"}},
		{name: "color", kind: "Lerp", in: {A: [0.6, 0, 0], B: [0, 0.6, 0], Share: "right.Out"}},
		{name: "rough", kind: "Lerp", in: {A: 0.2, B: 0.8, Share: "low.Out"}},
		{name: "out", kind: "Output", set: {Model: "Decal"}, in: {Base_Color: "color.Out", Roughness: "rough.Out", Metallic: 1}},
	]}`
	BLUE :: `{version: 1, nodes: [{name: "out", kind: "Output", set: {Model: "Decal"}, in: {Base_Color: [0, 0, 0.6], Roughness: 0.5}}]}`
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/two.json", folder), transmute([]byte)string(TEXT)) == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/blue.json", folder), transmute([]byte)string(BLUE)) == nil)
	m: render.Materials
	things: render.Things
	s: Stage
	problem := render.open_materials(&m, folder)
	testing.expectf(t, problem == "", "%s", problem)
	defer {
		stage_end(&s)
		render.destroy_things(&things)
		render.close_materials(&m)
	}
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.things, settings.materials, settings.anti_aliasing, settings.render_scale = .Low, &things, &m, .Off, 1
	if !testing.expect(t, stage_start(&s, settings, 640, 360, .Clear)) do return
	stage_look(&s, 0, 10)
	c := &s.camera
	two, blue: int
	two, problem = render.use_material(&m, "two")
	testing.expectf(t, problem == "", "%s", problem)
	blue, problem = render.use_material(&m, "blue")
	testing.expectf(t, problem == "", "%s", problem)
	facing := render.decal_turn(-c.forward, c.up)
	wall := render.make_body(render.add_box(&things, {30, 30, 0.4}), c.position + c.forward * 10.2, {0.25, 0.25, 0.25})
	wall.turn = facing
	append(&things.bodies, wall)
	on_wall := c.position + c.forward * 10
	append(&things.decals, render.make_decal(on_wall, facing, {4, 4, 1}, two))
	over := render.make_decal(on_wall + c.up * 1.5 + c.right, facing, {1, 1, 1}, blue)
	over.share = 0.5
	append(&things.decals, over)
	for i := 0; i < 3000 && (i < 8 || render.materials_pending(&m) > 0); i += 1 do stage_draw(&s, 1, 0)
	for g in m.groups do testing.expectf(t, g.problem == "", "%s", g.problem)
	stage_draw(&s, 3, 0)

	// What the G-buffer says metres to the right of and above the middle.
	at :: proc(s: ^Stage, x, y: f64) -> (color: [3]f32, rough: f32, kind: u32, normal: [2]f32) {
		l := &s.r.lighting
		w, h := l.colors.desc.width, l.colors.desc.height
		scale := f64(h) / 2 / 0.5463 / 10
		k := (int(f64(h) / 2 - y * scale) * w + int(f64(w) / 2 + x * scale)) * 4
		a, n := gpu.fetch_texture(l.colors, 4), gpu.fetch_texture(l.normals, 4)
		defer delete(a)
		defer delete(n)
		for i in 0 ..< 3 do color[i] = f32(a[k + i]) / 255 * f32(a[k + i]) / 255
		p := (^u32)(&n[k])^
		return color, f32(p >> 20 & 1023) / 1023, p >> 30, {f32(p & 1023) / 1023, f32(p >> 10 & 1023) / 1023}
	}
	near :: proc(a, b: [3]f32) -> bool { return linalg.length(a - b) < 0.02 }
	bare, bare_rough, _, bare_normal := at(&s, -4, 0)
	testing.expectf(t, near(bare, 0.25), "beside it: %v", bare)
	color, rough, kind, normal := at(&s, -1, 1)
	testing.expectf(t, near(color, {0.6, 0, 0}) && abs(rough - 0.2) < 0.02 && kind == 2, "upper left: %v, roughness %v, kind %v", color, rough, kind)
	testing.expectf(t, linalg.length(normal - bare_normal) < 0.01, "normal %v instead of %v", normal, bare_normal)
	color, rough, _, _ = at(&s, 1.7, -1)
	testing.expectf(t, near(color, {0, 0.6, 0}) && abs(rough - 0.8) < 0.02, "lower right: %v, roughness %v", color, rough)
	color, _, _, _ = at(&s, 1, 1.3)
	testing.expectf(t, near(color, {0, 0.3, 0.3}), "both, one over the other: %v", color)
	color, _, _, _ = at(&s, 1, 1.8)
	testing.expectf(t, near(color, {0, 0.3, 0.3}), "both, near the edge: %v", color)
	_ = os.make_directory("build/pictures")
	save_target(s.target, "build/pictures/decals.ppm")

	// The other one first.
	things.decals[0].order = 1
	stage_draw(&s, 3, 0)
	color, _, _, _ = at(&s, 1, 1.3)
	testing.expectf(t, near(color, {0, 0.6, 0}), "the other way round: %v", color)

	// With the camera inside.
	things.decals[0].size.z = 40
	stage_draw(&s, 3, 0)
	color, _, _, _ = at(&s, -1, 1)
	testing.expectf(t, near(color, {0.6, 0, 0}), "from inside: %v", color)

	// Turned to the side, the wall is too steep for it.
	things.decals[0].turn = render.decal_turn(c.right, c.up)
	things.decals[0].size = {4, 4, 4}
	stage_draw(&s, 3, 0)
	color, rough, _, _ = at(&s, -1, 1)
	testing.expectf(t, near(color, bare) && abs(rough - bare_rough) < 0.01, "too steep: %v", color)
}
