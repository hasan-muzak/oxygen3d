package tests

import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:testing"

// A valley behind two mountains, one 700 m and one 6 km towards the sun. The
// shadow map only sees the far one, and its soft edge must not let light through.
@(test)
two_mountains_leave_no_light_between_them :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	W, H :: 500, 300
	target := gpu.create_texture({label = "test output", width = W, height = H, format = .BGRA8, usage = {.Target}, cpu_read = true})
	defer gpu.destroy_texture(&target)

	position := [3]f64{2382717.504, 5577904.004, 1955516.323}
	up := linalg.normalize(position)
	heading := [3]f64{-0.159894, -0.265061, 0.950882}
	heading = linalg.normalize(heading - up * linalg.dot(heading, up))
	right := linalg.cross(heading, up)
	s, c := math.sincos(f64(-0.11726))
	forward := heading * c + up * s
	camera := render.Camera{position = position, forward = forward, right = right, up = linalg.cross(right, forward), fov_y = math.to_radians(f64(60))}

	settings := render.DEFAULT_SETTINGS
	settings.atmosphere = false
	settings.anti_aliasing = .Off
	settings.render_scale = 1
	r := new(render.Renderer)
	defer free(r)
	if !testing.expect(t, render.init(r, settings)) do return
	defer render.destroy(r)
	for i in 0 ..< 400 {
		gpu.autorelease_scope()
		gpu.begin_frame()
		render.render(r, camera, linalg.normalize([3]f64{0.912355, 0.003902, 0.409382}), target)
		gpu.end_frame()
		if i > 10 && r.terrain.planet.pending == 0 && len(r.terrain.planet.new_tiles) == 0 do break
	}
	gpu.wait_idle()
	pixels := make([]byte, W * H * 4)
	defer delete(pixels)
	gpu.read_texture(target, pixels, 4)

	brightness :: proc(pixels: []byte, u, v: f64) -> (sum: int) {
		for y in int(v * H) - 2 ..= int(v * H) + 2 do for x in int(u * W) - 2 ..= int(u * W) + 2 {
			sum += int(pixels[(y * W + x) * 4 + 1])
		}
		return sum / 25
	}
	// Deep in the same shadow, with nothing but sky light.
	shade := brightness(pixels, 0.3, 0.5)
	testing.expectf(t, brightness(pixels, 0.8, 0.7) > shade * 3, "no sunlight in the picture")
	for uv in ([?][2]f64{{0.383, 0.305}, {0.36, 0.32}, {0.33, 0.40}, {0.2, 0.3}}) {
		here := brightness(pixels, uv.x, uv.y)
		testing.expectf(t, here < shade * 3 / 2 + 4, "light leaks at %.2f %.2f: %d, in the shade %d", uv.x, uv.y, here, shade)
	}
}

// Shadows may sharpen as the camera comes closer, but never from one frame to
// the next. Flies down along the view, as with W, and then straight down past
// the heights where cascades are swapped. Compares every frame with the last.
@(test)
shadows_do_not_jump_during_a_descent :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	W, H :: 1200, 720
	target := gpu.create_texture({label = "test output", width = W, height = H, format = .BGRA8, usage = {.Target}, cpu_read = true})
	defer gpu.destroy_texture(&target)
	start := [3]f64{2382717.504, 5577904.004, 1955516.323}
	up := linalg.normalize(start)
	heading := [3]f64{-0.159894, -0.265061, 0.950882}
	heading = linalg.normalize(heading - up * linalg.dot(heading, up))
	right := linalg.cross(heading, up)
	s, c := math.sincos(f64(-0.11726))
	forward := heading * c + up * s
	camera := render.Camera{forward = forward, right = right, up = linalg.cross(right, forward), fov_y = math.to_radians(f64(60))}

	settings := render.DEFAULT_SETTINGS
	settings.atmosphere = false
	settings.anti_aliasing = .Off
	settings.render_scale = 1
	r := new(render.Renderer)
	defer free(r)
	if !testing.expect(t, render.init(r, settings)) do return
	defer render.destroy(r)
	now, before := make([]byte, W * H * 4), make([]byte, W * H * 4)
	defer delete(now)
	defer delete(before)

	// From 350 to 290 m above the ground along the view, then from 520 to 90 m.
	for leg in 0 ..< 2 {
		from, step_by := start, forward * 2
		if leg == 1 do from, step_by = start + up * 168, up * -3
		SETTLE :: 160
		STEPS :: 144
		changes: [STEPS]int
		for i in 0 ..< SETTLE + STEPS {
			camera.position = from + step_by * f64(max(0, i - SETTLE))
			gpu.autorelease_scope()
			gpu.begin_frame()
			render.render(r, camera, linalg.normalize([3]f64{0.912355, 0.003902, 0.409382}), target)
			gpu.end_frame()
			if i < SETTLE - 1 do continue
			gpu.wait_idle()
			gpu.read_texture(target, now, 4)
			if i >= SETTLE {
				changed := 0
				for y in 1 ..< H - 1 do for x in 1 ..< W - 1 {
					// The smallest difference to the neighbourhood leaves out what only moved.
					here, least := int(now[(y * W + x) * 4 + 1]), 255
					for dy in -1 ..= 1 do for dx in -1 ..= 1 do least = min(least, abs(here - int(before[((y + dy) * W + x + dx) * 4 + 1])))
					changed += int(least > 15)
				}
				changes[i - SETTLE] = changed
			}
			now, before = before, now
		}
		// Detail comes in all the time; a jump stands out from the steps around it.
		for step in 3 ..< STEPS - 2 {
			usual := (changes[step - 2] + changes[step + 2]) / 2
			testing.expectf(t, changes[step] < usual * 5 / 4 + 100, "leg %d, step %d: %d pixels jumped, usually %d", leg, step, changes[step], usual)
		}
	}
}
