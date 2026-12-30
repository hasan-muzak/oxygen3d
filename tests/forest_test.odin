package tests

import "../engine/forest"
import "../engine/gpu"
import "../engine/planet"
import "../engine/render"
import "base:runtime"
import "core:math"
import "core:log"
import "core:math/linalg"
import "core:mem"
import "core:testing"

@(test)
nodes_lie_where_they_are_looked_for :: proc(t: ^testing.T) {
	for i in 0 ..< 200 {
		z := 1 - 2 * (f64(i) + 0.5) / 200
		s, c := math.sincos(f64(i) * 2.4)
		dir := [3]f64{math.sqrt(1 - z * z) * c, math.sqrt(1 - z * z) * s, z}
		_, middle, half := planet.make_patch(render.EARTH_RADIUS, planet.node_at(dir, 14), 0)
		testing.expect(t, linalg.length(middle - dir) * render.EARTH_RADIUS <= half * 1.001)
	}
}

// As many stand around the camera as were asked for, the same ones every time, and only what is in view is drawn.
@(test)
made_up_forests_have_the_wanted_size :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	settings := render.DEFAULT_SETTINGS
	settings.quality = .Low
	place := dry_place(9)
	wanted := forest.Forest{trees = 3000, grass = 30_000, rocks = 300, tree_reach = 500, triangles = 2000}
	models, problem := forest.make_models(wanted, place)
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_models(&models)
	settings.models = &models
	seen: [2]render.Scatter_Count
	for &n in seen {
		s: Stage
		if !testing.expect(t, stage_start(&s, settings, 320, 180)) do return
		defer stage_end(&s)
		stage_settle(&s)
		n = render.scatter_count(s.r, s.camera.position)
	}
	n := seen[0]
	testing.expect_value(t, seen[1], n)
	close :: proc(count, wanted: int) -> bool {
		return abs(f64(count) / f64(wanted) - 1) < 0.15
	}
	testing.expectf(t, close(n.standing[.Trees], 3000) && close(n.standing[.Herbs], 30_000) && close(n.standing[.Shrubs], 300), "standing: %v", n.standing)
	testing.expectf(t, n.lost == 0 && n.drawn > 100 && n.drawn < 20_000 && n.triangles > n.drawn, "drawn: %v", n)
}

// Plants are chosen beside the frame before while none are being set. Nothing watches what the two share, so a mistake would
// show as plants that are missing or of another frame.
@(test)
plants_chosen_early_are_the_same :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	depths: [2][10][]byte
	defer for list in depths do for d in list do delete(d)
	models, problem := forest.make_models({trees = 3000, grass = 30_000, rocks = 300, tree_reach = 500, triangles = 2000}, dry_place(9))
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_models(&models)
	for late in 0 ..< 2 {
		s: Stage
		settings := clear_air(nil)
		settings.anti_aliasing, settings.render_scale, settings.weather, settings.models, settings.scatter = .Off, 1, false, &models, true
		if !testing.expect(t, stage_start(&s, settings, 480, 270, .Clear)) do return
		defer stage_end(&s)
		s.r.scatter.late = late == 1
		stage_settle(&s)
		for &out, round in depths[late] {
			// Turning only, and then a walk that brings new plants.
			for i in 0 ..< 8 {
				stage_look(&s, f64(round * 35 + i * 4), -5)
				if round >= 5 do s.camera.position += s.camera.forward * 1.5
				stage_draw(&s, 1, 0)
			}
			if round >= 5 do stage_settle(&s)
			gpu.wait_idle()
			out = gpu.fetch_texture(s.r.depth, 4)
		}
	}
	for round in 0 ..< len(depths[0]) {
		wrong := 0
		a, b := depths[0][round], depths[1][round]
		for x, i in a do if x != b[i] do wrong += 1
		testing.expectf(t, wrong == 0, "round %d: %d bytes of the depth differ", round, wrong)
	}
}

// Nothing stands there half transparent. Whatever is seen is there as a whole, or two levels of detail share its pixels between them.
@(test)
plants_are_never_ghosts :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	models, problem := forest.make_models({trees = 3000, grass = 30_000, rocks = 300, tree_reach = 500, triangles = 2000}, dry_place(9))
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_models(&models)
	s: Stage
	settings := clear_air(nil)
	settings.weather, settings.models, settings.scatter = false, &models, true
	if !testing.expect(t, stage_start(&s, settings, 480, 270, .Clear)) do return
	defer stage_end(&s)
	stage_settle(&s)
	gpu.wait_idle()
	v := s.r.scatter.view
	state := gpu.fetch_buffer(v.state, v.state.size)
	defer delete(state)
	total := int(mem.slice_data_cast([]u32, state)[3 * 256])
	list := gpu.fetch_buffer(v.list, v.list.size)
	defer delete(list)
	shown := make(map[u32]int)
	defer delete(shown)
	for x in mem.slice_data_cast([][2]u32, list)[:total] do shown[x[0]] += int(x[1] & 255)
	ghosts := 0
	for _, much in shown do ghosts += int(much < 253)
	log.infof("%d of %d plants are partly transparent", ghosts, len(shown))
	testing.expect(t, len(shown) > 100 && ghosts == 0)
}
