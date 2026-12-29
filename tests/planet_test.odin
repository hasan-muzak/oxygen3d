// Run with ./test.sh from the repository root, after ./build_shaders.sh.
package tests

import "../engine/gpu"
import "../engine/planet"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:testing"

RADIUS :: 6_371_000.0
BORDER :: 130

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

	scratch := gpu.create_buffer("scratch", BORDER * BORDER * 4 * len(nodes), true)
	gpu.begin_frame()
	gpu.begin_compute("heights")
	gpu.dispatch(pipeline, {buffers = {gpu.upload_slice(patches), {buffer = scratch}}}, {17, 17, len(nodes)})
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
				cpu := planet.ground_height(RADIUS, d, int(patches[i].origin.w) + 2)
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
			sum += planet.ground_height(RADIUS, d) - planet.ground_height(RADIUS, d, octaves)
		}
		// The last octave drawn is about this wide; without the correction the
		// error is several times the limit.
		wide := 4_194_304.0 / f64(int(1) << uint(octaves - 1))
		testing.expectf(t, abs(sum / COUNT) < wide * 0.015, "%d octaves: %.2f m too low on average", octaves, sum / COUNT)
	}
}
