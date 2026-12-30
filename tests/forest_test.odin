package tests

import "../engine/forest"
import "../engine/planet"
import "../engine/render"
import "base:runtime"
import "core:math"
import "core:math/linalg"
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
