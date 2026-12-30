package tests

import "../engine/environment"
import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"

// Slow frames lower the work step by step; single spikes and loads near the limit change nothing.
@(test)
frame_budget_does_not_swing :: proc(t: ^testing.T) {
	b: render.Budget
	run :: proc(b: ^render.Budget, frames: int, ms: f64) -> (share: f64) {
		for _ in 0 ..< frames do share = render.budget_step(b, ms, 10)
		return
	}
	testing.expect_value(t, run(&b, 300, 9), 1)
	for _ in 0 ..< 20 {
		run(&b, 1, 25)
		testing.expect_value(t, run(&b, 60, 8.5), 1)
	}
	testing.expect_value(t, run(&b, 25, 13), 0.75)
	low := run(&b, 400, 13)
	testing.expect(t, low == 0.35)
	testing.expect_value(t, run(&b, 1000, 9), low) // between the limits: stay
	testing.expect_value(t, run(&b, 1000, 5), 1)
	// A scene whose cost follows the work settles instead of swinging.
	b = {}
	changes, last := 0, 0
	share := 1.0
	for i in 0 ..< 3000 {
		share = render.budget_step(&b, 7 + 4 * share, 10)
		if i > 500 && b.level != last do changes += 1
		last = b.level
	}
	testing.expect_value(t, changes, 0)
	testing.expect_value(t, render.budget_step(&b, 50, 0), 1)
}

@(test)
custom_quality_survives_a_file :: proc(t: ^testing.T) {
	settings := render.DEFAULT_SETTINGS
	q := render.quality_settings(settings)
	testing.expect_value(t, len(render.validate_quality(&q)), 0)
	for quality in render.Quality {
		if quality == .Custom do continue
		settings.quality = quality
		preset := render.quality_settings(settings)
		testing.expectf(t, len(render.validate_quality(&preset)) == 0, "%v breaks its own rules", quality)
	}
	q.cloud_steps, q.fog = 99, {100, 60, 48}
	path := "build/test-quality.json"
	testing.expect_value(t, render.save_quality(path, q), "")
	defer _ = os.remove(path)
	back := render.quality_settings(render.DEFAULT_SETTINGS)
	testing.expect_value(t, render.load_quality(path, &back), "")
	testing.expect(t, back == q)
	_ = os.write_entire_file(path, transmute([]byte)string(`{"cloud_steps": 5000}`))
	testing.expect(t, render.load_quality(path, &back) != "" && back == q)
}

// Jumps over the planet, through the year and between kinds of weather, at once and while time flies.
// The light has to be that of the new place within a second, and nothing may turn into nonsense.
@(test)
jumps_leave_nothing_behind :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	target := gpu.create_texture({label = "test output", width = 320, height = 180, format = .BGRA8, usage = {.Target}, cpu_read = true})
	defer gpu.destroy_texture(&target)
	settings := render.DEFAULT_SETTINGS
	settings.quality = .Low
	ground := render.make_ground(settings)
	view :: proc(ground: ^$G, place: [3]f64, height: f64) -> (c: render.Camera) {
		up := linalg.normalize(place)
		c = {position = up * (render.EARTH_RADIUS + render.surface_height(ground, up * render.EARTH_RADIUS) + height), fov_y = 1}
		c.right = linalg.normalize(linalg.cross([3]f64{0.1, 0.2, 1}, up))
		c.forward = linalg.normalize(linalg.cross(up, c.right) - up * 0.1)
		c.up = linalg.cross(c.right, c.forward)
		return
	}
	draw :: proc(r: ^render.Renderer, c: render.Camera, target: gpu.Texture, frames: int) -> f64 {
		for _ in 0 ..< frames {
			gpu.autorelease_scope()
			gpu.begin_frame()
			environment.advance(&r.env.clock, 1.0 / 60)
			render.render(r, c, target, 1.0 / 60)
			gpu.end_frame()
		}
		gpu.wait_idle()
		return f64(render.exposure_state(r).metered)
	}
	Stop :: struct {
		place:   [3]f64,
		height:  f64,
		hours:   f64,
		weather: environment.Preset,
		speed:   f64,
		room:    f64, // difference allowed, in stops
	}
	stops := [?]Stop {
		{{1, 0, 0}, 50, 12, .Thunderstorm, 1, 0.15},
		{{1, 0, 0}, 50, 17.6, .Clear, 1, 0.15},
		{{0.7, 0.5, 0.5}, 3000, 11, .Dense_Fog, 600, 0.15},
		{{1, 0, 0}, 9_000_000, 12, .Broken, 1, 0.15},
		{{0.99, 0.1, 0}, 5, 9, .Snow, 3600, 0.15},
		{{1, 0, 0}, 1800, 13, .Overcast, 1, 0.6}, // inside the clouds, which are not the same ones
	}
	start :: proc(settings: render.Settings, s: Stop) -> (r: ^render.Renderer, ok: bool) {
		env := environment.DEFAULT
		env.latitude, env.longitude, env.clock.utc_offset, env.clock.hours, env.clock.speed = 0, 0, 0, s.hours, s.speed
		env.weather.mode, env.weather.chosen, env.weather.transition = .Chosen, environment.PRESETS[s.weather], 0
		env.exposure.brighten, env.exposure.darken = 1000, 1000
		r = new(render.Renderer)
		return r, render.init(r, settings, env, [3]f64{1, 0, 0})
	}
	travelling, ok := start(settings, stops[0])
	if !testing.expect(t, ok) do return
	for s, i in stops {
		travelling.env.clock.hours, travelling.env.clock.speed = s.hours, s.speed
		travelling.env.weather.chosen = environment.PRESETS[s.weather]
		travelling.env.weather.fixed_ground, travelling.env.weather.snow = true, s.weather == .Snow ? 0.2 : 0
		c := view(&ground, s.place, s.height)
		jumped := draw(travelling, c, target, 90)
		fresh, fresh_ok := start(settings, s)
		if !testing.expect(t, fresh_ok) do return
		fresh.env.weather.fixed_ground, fresh.env.weather.snow = true, travelling.env.weather.snow
		there := draw(fresh, c, target, 90)
		render.destroy(fresh)
		free(fresh)
		testing.expectf(t, jumped > 0 && !math.is_nan(jumped) && !math.is_inf(jumped), "stop %d: metered %v", i, jumped)
		testing.expectf(t, abs(math.log2(jumped / there)) < s.room, "stop %d: %v after a jump, %v when starting there", i, jumped, there)
	}
	render.destroy(travelling)
	free(travelling)
}

// A GPU whose time is partly fixed and partly goes with the pixels.
@(test)
resolution_settles_below_the_target :: proc(t: ^testing.T) {
	for load in ([?]f64{4, 9, 14, 20, 60}) { // ms at full resolution
		s: render.Resolution
		history := [3]f64{1, 1, 1} // times arrive late
		last := 0
		for i in 0 ..< 1500 {
			// It never is quite steady.
			noise := 1 + 0.04 * f64((i * 7919) % 11 - 5) / 5
			ms := load * (0.3 + 0.7 * history[0] * history[0]) * noise
			history = {history[1], history[2], render.resolution_step(&s, ms, 10, 0.5, 1)}
			if i == 900 do last = s.changes
			testing.expect(t, s.scale >= 0.5 && s.scale <= 1)
		}
		testing.expectf(t, s.changes == last, "%v ms: still changing after 900 frames", load)
		ms := load * (0.3 + 0.7 * s.scale * s.scale)
		testing.expectf(t, ms <= 10.2 || s.scale == 0.5, "%v ms: stays at %.2f, which takes %.1f ms", load, s.scale, ms)
		if load < 9 do testing.expect_value(t, s.scale, 1)
	}
	// One slow frame is no reason.
	s: render.Resolution
	for i in 0 ..< 300 do render.resolution_step(&s, i == 200 ? 18 : 5, 10, 0.5, 1)
	testing.expect(t, s.scale == 1 && s.changes == 0)
	testing.expect_value(t, render.resolution_step(&s, 50, 0, 0.5, 1), 1)
}
