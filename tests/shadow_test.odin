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
