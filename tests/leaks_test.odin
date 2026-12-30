package tests

import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:testing"

// Whatever a renderer takes on the GPU, it gives back, with all effects used once and after changes on the way.
@(test)
renderers_leave_nothing_behind :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	held_now :: proc() -> (count, bytes: int) {
		gpu.wait_idle()
		for m in gpu.memory() do count, bytes = count + m.count, bytes + m.bytes
		return
	}
	count, bytes := held_now()
	for round in 0 ..< 2 {
		things: render.Things
		settings := render.DEFAULT_SETTINGS
		settings.quality, settings.things = .Low, &things
		ball := render.add_ball(&things)
		s: Stage
		if !testing.expect(t, stage_start(&s, settings, 480, 270, .Broken)) do return
		append(&things.bodies, render.make_body(ball, s.camera.position + s.camera.forward * 5, 0.5, 0.1))
		append(&s.r.reflections.mirrors, render.Mirror{place = s.camera.position - s.place * 3, normal = s.place, up = s.camera.forward, size = {4, 4}})
		append(&s.r.reflections.probes, render.Reflection_Probe{place = s.camera.position, turn = 1, size = 5, fade = 1})
		p := &s.r.picture
		p.defocus, p.camera_blur, p.object_blur, p.open_shadows, p.flare, p.grain = 2, 1, 1, 0.5, 1, 0.5
		stage_draw(&s, 20)
		for v in gpu.upscalers() {
			testing.expect(t, render.set_sharpness(s.r, .Temporal, v.name, 0.6))
			stage_draw(&s, 3)
		}
		testing.expect(t, render.set_sharpness(s.r, .SMAA, "", 1))
		stage_draw(&s, 3)
		testing.expect(t, render.set_quality(s.r, .Medium))
		stage_draw(&s, 3)
		stage_end(&s)
		render.destroy_things(&things)
		c, b := held_now()
		testing.expectf(t, c == count && b == bytes, "round %d left %d things with %d bytes", round, c - count, b - bytes)
	}
}
