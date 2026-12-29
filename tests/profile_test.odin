package tests

import "../engine/gpu"
import "../engine/profile"
import "../engine/render"
import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"

MS :: i64(1_000_000)

// Feeds made-up frames through the profiler: 100 calm ones, then one slow pass.
@(test)
profiler_finds_the_cause_of_a_hitch :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	profile.init()
	profile.state.warmup = 0
	defer profile.reset()

	start := profile.now()
	for i in 0 ..< i64(101) {
		profile.begin_frame()
		{
			profile.zone("outer")
			profile.zone("inner")
		}
		index := profile.current_index()
		begin := start + i * 100 * MS
		slow := i == 100 ? 30 * MS : 0
		spans := [?]profile.Span {
			{"terrain tiles", .Compute, begin, begin + 1 * MS + slow},
			{"scene", .Fragment, begin + 1 * MS + slow, begin + 4 * MS + slow},
		}
		profile.begin_frame() // closes the frame; results arrive afterwards
		profile.gpu_results(index, begin, begin + 5 * MS + slow, spans[:])
	}
	testing.expect_value(t, profile.state.hitch_count, 1)
	h := &profile.state.hitches[0]
	testing.expectf(t, strings.contains(h.cause, "terrain tiles"), "wrong cause: %s", h.cause)
	testing.expect_value(t, profile.gpu_ms(&h.frame), 35)
	testing.expect_value(t, profile.gpu_gap_ms(&h.frame), 1)

	median, _, highest := profile.frame_percentiles(profile.gpu_ms)
	testing.expect_value(t, median, 5)
	testing.expect_value(t, highest, 35)

	path := "build/test-trace.json"
	testing.expect(t, profile.write_trace(path))
	_ = os.remove(path)
}

// A frame may start on the GPU before the one before it is done.
@(test)
overlapping_frames_are_not_counted_twice :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	profile.init()
	defer profile.reset()
	profile.begin_frame()
	a := profile.current_index()
	profile.begin_frame()
	b := profile.current_index()
	profile.begin_frame()
	base := profile.now()
	profile.gpu_results(a, base, base + 10 * MS, {})
	profile.gpu_results(b, base + 6 * MS, base + 14 * MS, {})
	testing.expect_value(t, profile.gpu_ms(&profile.state.frames[b % profile.HISTORY]), 4)
}

// Switching features on and off must give back every byte.
@(test)
switched_off_features_free_their_memory :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	used :: proc() -> (total: int) {
		for m in gpu.memory() do total += m.bytes
		return
	}
	target := gpu.create_texture({label = "test output", width = 320, height = 180, format = .BGRA8, usage = {.Target}})
	defer gpu.destroy_texture(&target)
	before := used()

	forward := [3]f64{0, 1, 0}
	camera := render.Camera {
		position = {render.EARTH_RADIUS + 9000, 0, 0},
		forward  = forward, right = {0, 0, -1}, up = {1, 0, 0}, fov_y = 1,
	}
	bare: int
	for features in 0 ..< 64 {
		settings := render.DEFAULT_SETTINGS
		settings.terrain = features & 1 != 0
		settings.outdoors = features & 2 != 0
		settings.shadows = features & 4 != 0
		settings.glare = features & 8 != 0
		settings.weather = features & 16 != 0
		settings.indirect = features & 32 != 0
		settings.anti_aliasing = render.Anti_Aliasing(features % len(render.Anti_Aliasing))
		r := new(render.Renderer)
		defer free(r)
		if !testing.expect(t, render.init(r, settings)) do return
		for _ in 0 ..< 3 {
			gpu.autorelease_scope()
			gpu.begin_frame()
			render.render(r, camera, target)
			gpu.end_frame()
		}
		if features == 0 do bare = used() - before
		else if features & 3 != 0 do testing.expect(t, used() - before > bare)
		render.destroy(r)
		testing.expect_value(t, used(), before)
	}
}
