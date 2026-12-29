package tests

import "../engine/gpu"
import "../engine/planet"
import "../engine/render"
import "base:runtime"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

// A mistake in the files must be named, not drawn.
@(test)
wrong_models_are_refused :: proc(t: ^testing.T) {
	gpu.autorelease_scope()
	if !testing.expect(t, start_gpu()) do return
	context.allocator = runtime.default_allocator()
	_ = os.make_directory("build/models")
	_ = os.make_directory("build/models/set")
	set :: proc(size, count: string) -> string {
		text := `{"size": SIZE, "layers": 1, "vertices": 3, "indices": 3, "models": [{"name": "a", "height": 1, "width": 1,
		"levels": [{"height": 0.1, "parts": [{"first": 0, "count": COUNT, "layer": 0, "second": -1, "cutoff": 0}]}]}]}`
		text, _ = strings.replace(text, "SIZE", size, 1, context.temp_allocator)
		text, _ = strings.replace(text, "COUNT", count, 1, context.temp_allocator)
		return text
	}
	good := `{"spread": [{"model": "a", "grid": "trees", "share": 1}]}`
	cases := [][3]string {
		{good, "", "cannot read"},
		{good, set("512", "3"), "run tools/models.py again"},
		{good, set("2048", "6"), "points outside"},
		{`{"spread": []}`, set("2048", "3"), "1 to 64 entries"},
		{`{"spread": [{"model": "b", "grid": "trees"}]}`, set("2048", "3"), "unknown model \"b\""},
		{`{"spread": [{"model": "a", "grid": "sky"}]}`, set("2048", "3"), "must be trees"},
		{`{"spread": [{"model": "a", "grid": "trees", "scale": [2, 1]}]}`, set("2048", "3"), "from small to large"},
		{`{"spread": [{"model": "a", "grid": "trees", "slope": [5, 5]}]}`, set("2048", "3"), "are the same"},
		{good, set("2048", "3"), "mesh.bin"},
	}
	for c in cases {
		_ = os.write_entire_file("build/models/set.json", transmute([]byte)c[0])
		_ = os.remove("build/models/set/models.json")
		if c[1] != "" do _ = os.write_entire_file("build/models/set/models.json", transmute([]byte)c[1])
		models, problem := render.load_models("build/models/set.json")
		testing.expectf(t, strings.contains(problem, c[2]), "%s gave \"%s\"", c[0], problem)
		if problem == "" do render.destroy_models(&models)
	}
}

// Whatever the GPU plants has to stand on the ground the CPU knows, upright, and
// at the same spot every time.
@(test)
models_stand_on_the_ground :: proc(t: ^testing.T) {
	gpu.autorelease_scope()
	if !testing.expect(t, start_gpu()) do return
	pipeline, ok := gpu.create_compute_pipeline("scatter_plant", "plant", {8, 8, 1})
	if !testing.expect(t, ok) do return
	defer gpu.destroy_compute_pipeline(&pipeline)

	Instance :: struct {
		place:         [3]f32,
		scale:         f32,
		turn:          [4]i16,
		info:          u32,
		shelter:       f32,
	}
	Rule :: struct {
		size, chance, steps: [4]f32,
		levels:              [4]i32,
		ramps:               [8][2]f32,
	}
	#assert(size_of(Instance) == 32)
	rule := Rule{size = {10, 3, 0, 0}, chance = {1, 0, 0.5, 2}, levels = {0, 1, 0, 1}}
	for &r in rule.ramps do r = {-1e9, 1}

	// One dry cell on every face that has some.
	patches: [dynamic; 6]planet.Patch
	bases: [6][3]f64
	for face in i32(0) ..< 6 {
		for i in i32(1) ..< 200 {
			node := planet.Node{face, 17, i * 653, (i * 397) % 131072}
			patch, dir, _ := planet.make_patch(RADIUS, node, len(patches))
			if planet.ground_height(&earth, dir * RADIUS) < 50 do continue
			bases[len(patches)] = dir * RADIUS
			append(&patches, patch)
			break
		}
	}
	if !testing.expect(t, len(patches) > 0, "no dry land") do return

	size := len(patches) * 256 * size_of(Instance)
	runs: [2]gpu.Buffer
	for &b in runs do b = gpu.create_buffer("test instances", size, true)
	defer for &b in runs do gpu.destroy_buffer(&b)
	gpu.begin_frame()
	for b in runs {
		gpu.begin_compute("plant")
		gpu.dispatch(pipeline, {buffers = {gpu.upload_slice(patches[:]), gpu.upload(&rule), {buffer = b}}}, {2, 2, len(patches)})
		gpu.end_compute()
	}
	gpu.end_frame()
	gpu.wait_idle()

	testing.expect(t, mem.compare(runs[0].mapped[:size], runs[1].mapped[:size]) == 0, "planted twice, it differs")
	planted := 0
	for o, i in ([^]Instance)(runs[0].mapped)[:len(patches) * 256] {
		if o.scale == 0 do continue
		planted += 1
		testing.expectf(t, o.scale >= 0.5 && o.scale <= 2, "scale %f", o.scale)
		p := bases[i / 256] + [3]f64{f64(o.place.x), f64(o.place.y), f64(o.place.z)}
		over := linalg.length(p) - RADIUS - planet.ground_height(&earth, p)
		testing.expectf(t, abs(over) < 0.05, "stands %f m over the ground", over)
		q := linalg.normalize([4]f64{f64(o.turn.x), f64(o.turn.y), f64(o.turn.z), f64(o.turn.w)})
		top := [3]f64{2 * (q.x * q.y - q.w * q.z), 1 - 2 * (q.x * q.x + q.z * q.z), 2 * (q.y * q.z + q.w * q.x)}
		testing.expectf(t, linalg.dot(top, linalg.normalize(p)) > 0.9999, "leans: %v", top)
	}
	testing.expectf(t, planted > 256, "only %d planted", planted)
}
