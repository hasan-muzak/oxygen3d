// Run with ./test.sh from the repository root, after ./build_shaders.sh.
package tests

import "../engine/gpu"
import "../engine/planet"
import "../engine/render"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:testing"

RADIUS :: 6_371_000.0
BORDER :: 130

earth := planet.Ground{radius = RADIUS, procedural = true}

// Tests run on one thread and share the device.
start_gpu :: proc() -> bool {
	@(static) started, ok: bool
	if !started {
		started = true
		context.allocator = runtime.default_allocator()
		ok = gpu.init(nil, "build/shaders")
	}
	return ok
}

// Collision and scripts use the CPU height, the picture uses the GPU height.
// They must agree at every level of detail, or things float and sink.
@(test)
gpu_and_cpu_heights_agree :: proc(t: ^testing.T) {
	gpu.autorelease_scope()
	if !testing.expect(t, start_gpu()) do return
	pipeline, ok := gpu.create_compute_pipeline("terrain_gen", "gen_surface_height", {8, 8, 1})
	if !testing.expect(t, ok) do return

	nodes: [dynamic]planet.Node
	defer delete(nodes)
	for level in ([?]i32{0, 3, 7, 11, 15, planet.MAX_LEVEL}) {
		n := i32(1) << uint(level)
		append(&nodes, planet.Node{i32(len(nodes)) % 6, level, n / 3, n * 5 / 7})
		append(&nodes, planet.Node{i32(len(nodes)) % 6, level, n - 1, 0})
	}
	patches := make([]planet.Patch, len(nodes))
	defer delete(patches)
	for node, i in nodes do patches[i], _, _ = planet.make_patch(RADIUS, node, i)
	compare_heights(t, pipeline, &earth, nil, nodes[:], patches)
}

// The same where height maps cover the ground, over each other and their edges.
@(test)
gpu_and_cpu_agree_on_height_maps :: proc(t: ^testing.T) {
	gpu.autorelease_scope()
	if !testing.expect(t, start_gpu()) do return
	context.allocator = runtime.default_allocator()
	pipeline, ok := gpu.create_compute_pipeline("terrain_gen_maps", "gen_surface_height", {8, 8, 1})
	if !testing.expect(t, ok) do return
	defer gpu.destroy_compute_pipeline(&pipeline)

	center := linalg.normalize([3]f64{2385498.566, 5578449.505, 1950640.514})
	north := linalg.normalize([3]f64{0.3, -0.2, 1})
	maps, problem := render.load_maps({
		{path = "tests/maps/small.r16", placement = {center = center, size = 90_000, high = 2600, fade = 0.3, detail = 1}},
		{path = "tests/maps/small.r32", placement = {center = center + {0.002, 0, 0}, north = north, size = 7_000, low = -200, high = 1500, fade = 0.2, detail = 0.5}},
	})
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_maps(&maps)

	// Patches around the centre at every level, found by walking down the tree.
	nodes: [dynamic]planet.Node
	defer delete(nodes)
	for offset in ([?][3]f64{{}, {0.0021, 0, 0.0002}, {0.004, -0.001, 0.003}}) {
		node := planet.Node{}
		best := -1.0
		for face in i32(0) ..< 6 {
			if d := linalg.dot(planet.face_direction(face, 0, 0), center); d > best do best, node.face = d, face
		}
		for node.level < planet.MAX_LEVEL {
			best = 1e30
			parent := node
			for i in i32(0) ..< 4 {
				child := planet.Node{parent.face, parent.level + 1, parent.x * 2 + (i & 1), parent.y * 2 + (i >> 1)}
				_, dir, _ := planet.make_patch(RADIUS, child, 0)
				if d := linalg.length(dir - linalg.normalize(center + offset)); d < best do best, node = d, child
			}
			if node.level >= 6 do append(&nodes, node)
		}
	}
	patches := make([]planet.Patch, len(nodes))
	defer delete(patches)
	for node, i in nodes do patches[i], _, _ = planet.make_patch(RADIUS, node, i)
	for procedural in ([?]bool{true, false}) {
		ground := render.make_ground({maps = &maps, procedural = procedural})
		compare_heights(t, pipeline, &ground, &maps, nodes[:], patches)
	}
}

@(private)
compare_heights :: proc(t: ^testing.T, pipeline: gpu.Compute_Pipeline, ground: ^planet.Ground, maps: ^render.Maps, nodes: []planet.Node, patches: []planet.Patch) {
	scratch := gpu.create_buffer("scratch", BORDER * BORDER * 4 * len(nodes), true)
	defer gpu.destroy_buffer(&scratch)
	gpu.begin_frame()
	buffers: [dynamic; 4]gpu.Buffer_Slice
	if maps != nil do append(&buffers, render.upload_map_set(ground), gpu.Buffer_Slice{buffer = maps.values})
	append(&buffers, gpu.upload_slice(patches), gpu.Buffer_Slice{buffer = scratch})
	gpu.begin_compute("heights")
	gpu.dispatch(pipeline, {buffers = buffers[:]}, {17, 17, len(nodes)})
	gpu.end_compute()
	gpu.end_frame()
	gpu.wait_idle()

	heights := ([^]f32)(scratch.mapped)
	for node, i in nodes {
		half := (math.PI / 4) / f64(i64(1) << uint(node.level))
		a := -math.PI / 4 + f64(2 * node.x + 1) * half
		b := -math.PI / 4 + f64(2 * node.y + 1) * half
		worst := 0.0
		for y := 1; y < BORDER; y += 16 {
			for x := 1; x < BORDER; x += 16 {
				px := f64(x - 1) * 2 / (BORDER - 3) - 1
				py := f64(y - 1) * 2 / (BORDER - 3) - 1
				d := planet.face_direction(node.face, a + px * half, b + py * half)
				cpu := planet.ground_height(ground, d, int(patches[i].origin.w) + 2)
				worst = max(worst, abs(cpu - f64(heights[(i * BORDER + y) * BORDER + x])))
			}
		}
		// Coarse patches are only seen from far away, so allow a tiny part of their width.
		width := RADIUS * math.PI / 2 / f64(i64(1) << uint(node.level))
		limit := max(0.02, width * 2e-6)
		testing.expectf(t, worst < limit, "level %d face %d: off by %.4f m, limit %.4f m", node.level, node.face, worst, limit)
	}
}

// The four children must exactly cover their parent.
@(test)
children_cover_parent :: proc(t: ^testing.T) {
	parent := planet.Node{4, 9, 100, 317}
	_, parent_dir, _ := planet.make_patch(RADIUS, parent, 0)
	sum: [3]f64
	for i in i32(0) ..< 4 {
		child := planet.Node{4, 10, parent.x * 2 + (i & 1), parent.y * 2 + (i >> 1)}
		_, dir, _ := planet.make_patch(RADIUS, child, 0)
		sum += dir
	}
	distance := linalg.length(linalg.normalize(sum) - parent_dir) * RADIUS
	testing.expectf(t, distance < 10, "children are centred %.2f m away from the parent", distance)
}

// Coarse ground must be as high as fine ground on average. If mountains rise as
// detail comes in, their shadows creep over the slopes when the camera moves.
@(test)
coarse_ground_is_not_lower :: proc(t: ^testing.T) {
	center := linalg.normalize([3]f64{2385498.566, 5578449.505, 1950640.514}) // among mountains
	east := linalg.normalize(linalg.cross([3]f64{0, 0, 1}, center))
	north := linalg.cross(center, east)
	COUNT :: 4000
	for octaves in ([?]int{14, 16, 18}) {
		sum := 0.0
		for i in 0 ..< COUNT {
			r := 6000 * math.sqrt((f64(i) + 0.5) / COUNT) / RADIUS
			s, c := math.sincos(f64(i) * 2.39996323)
			d := linalg.normalize(center + (east * c + north * s) * r)
			sum += planet.ground_height(&earth, d) - planet.ground_height(&earth, d, octaves)
		}
		// The last octave drawn is about this wide; without the correction the
		// error is several times the limit.
		wide := 4_194_304.0 / f64(int(1) << uint(octaves - 1))
		testing.expectf(t, abs(sum / COUNT) < wide * 0.015, "%d octaves: %.2f m too low on average", octaves, sum / COUNT)
	}
}

// Tiles are skipped when their bounds are out of view, so ground outside the
// bounds would leave holes.
@(test)
ground_stays_inside_tile_bounds :: proc(t: ^testing.T) {
	center := linalg.normalize([3]f64{2382717.504, 5577904.004, 1955516.323}) // steep mountains
	east := linalg.normalize(linalg.cross([3]f64{0, 0, 1}, center))
	north := linalg.cross(center, east)
	for level in ([?]i32{10, 12, 14, 16, 18}) {
		count := f64(int(1) << uint(level))
		for k in 0 ..< 60 {
			s, c := math.sincos(f64(k) * 2.39996323)
			d := linalg.normalize(center + (east * c + north * s) * (9000 * math.sqrt(f64(k) / 60) / RADIUS))
			node := planet.Node{level = level}
			best := -1.0
			for face in i32(0) ..< 6 {
				if x := linalg.dot(planet.face_direction(face, 0, 0), d); x > best do best, node.face = x, face
			}
			n, u, v := planet.face_axes(node.face)
			q := d / linalg.dot(d, n)
			node.x = i32((math.atan(linalg.dot(q, u)) / (math.PI / 2) + 0.5) * count)
			node.y = i32((math.atan(linalg.dot(q, v)) / (math.PI / 2) + 0.5) * count)
			_, _, half_diag := planet.make_patch(RADIUS, node, 0)
			above := planet.Node{node.face, level - 1, node.x >> 1, node.y >> 1}
			_, _, above_diag := planet.make_patch(RADIUS, above, 0)
			_, _, samples := planet.tile_heights(&earth, above, above_diag)
			low, high, _ := planet.tile_heights(&earth, node, half_diag, &samples)
			for i in 0 ..< 289 {
				a := ((f64(node.x) + f64(i % 17) / 16) / count - 0.5) * math.PI / 2
				b := ((f64(node.y) + f64(i / 17) / 16) / count - 0.5) * math.PI / 2
				for octaves in ([?]int{int(level) + 3, planet.MAX_OCTAVES}) { // as drawn, and in full
					h := max(0, planet.ground_height(&earth, planet.face_direction(node.face, a, b), octaves))
					if !testing.expectf(t, h >= low && h <= high, "level %d: %.0f m is outside %.0f to %.0f m", level, h, low, high) do return
				}
			}
		}
	}
}
