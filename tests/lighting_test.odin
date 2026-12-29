package tests

import "../engine/environment"
import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:testing"

// A white surface must not give back more light than it gets.
@(test)
surfaces_make_no_light :: proc(t: ^testing.T) {
	gpu.autorelease_scope()
	if !testing.expect(t, start_gpu()) do return
	context.allocator = runtime.default_allocator()
	pipeline, ok := gpu.create_compute_pipeline("test_reflection", "furnace", {8, 8, 1})
	if !testing.expect(t, ok) do return
	defer gpu.destroy_compute_pipeline(&pipeline)
	N :: 16
	out := gpu.create_texture({label = "test reflection", width = N, height = N, format = .RGBA16F, usage = {.Sampled, .Storage}, cpu_read = true})
	defer gpu.destroy_texture(&out)
	for kind in 0 ..< 3 {
		Case :: struct {
			kind: u32,
			size: f32,
			_:    [2]f32,
		}
		c := Case{kind = u32(kind), size = 0.00465}
		gpu.begin_frame()
		gpu.begin_compute("test")
		gpu.dispatch(pipeline, {{gpu.upload(&c)}, {out}, {}}, {N / 8, N / 8, 1})
		gpu.end_compute()
		gpu.end_frame()
		gpu.wait_idle()
		texels: [N * N][4]f16
		gpu.read_texture(out, ([^]byte)(&texels)[:size_of(texels)], 8)
		for x, i in texels {
			share := f64(max(x.r, x.g, x.b))
			testing.expectf(t, share > 0.65 && share < 1.05, // the fits are off by a few percent
				 "kind %d, roughness %v, view %v: gives back %v", kind, f64(i / N) / N, f64(i % N) / N, share)
		}
	}
}

// Shadows stand still: maps move in whole texels, and only once the camera leaves the middle.
@(test)
shadow_maps_move_in_whole_texels :: proc(t: ^testing.T) {
	SIZE :: 2048
	sun := linalg.normalize([3]f64{0.3, -0.5, 0.6})
	start := linalg.normalize([3]f64{0.5, 0.4, 0.7}) * 6_372_000
	along := linalg.normalize(linalg.cross(start, [3]f64{0, 0, 1}))
	for i in 0 ..< 6 {
		radius := render.cascade_radius(14, 20_000, 6, i)
		c := render.place_cascade(start, sun, radius)
		c.drawn = true
		moves := 0
		for step in 0 ..= 400 {
			camera := start + along * (radius * 0.01 * f64(step))
			place, light := render.cascade_fits(&c, camera, sun, radius)
			testing.expect(t, light)
			if !place {
				n := render.place_cascade(camera, sun, radius)
				texel := 2 * radius / SIZE
				for axis in ([?][3]f64{c.right, c.up}) {
					texels := linalg.dot(n.center - c.center, axis) / texel
					testing.expectf(t, abs(texels - math.round(texels)) < 1e-3, "map %d moved by %v texels", i, texels)
				}
				c = n
				c.drawn = true
				moves += 1
			}
			// The camera keeps most of the map around itself on all sides.
			d := camera - c.center
			testing.expect(t, max(abs(linalg.dot(d, c.right)), abs(linalg.dot(d, c.up))) < radius * 0.3)
		}
		testing.expect(t, moves > 0 && moves < 30)
	}
	testing.expect(t, abs(render.cascade_radius(14, 20_000, 6, 5) - 20_000) < 1)
}

// From high up and under a low sun, all ground across a map still lies inside its box.
@(test)
shadow_maps_reach_the_ground :: proc(t: ^testing.T) {
	R :: 6_371_000.0
	up := [3]f64{1, 0, 0}
	for altitude in ([?]f64{100, 3000, 10_000}) do for i in 0 ..< 6 {
		e := math.to_radians(f64(17))
		sun := [3]f64{math.sin(e), math.cos(e), 0}
		radius := render.cascade_radius(14, 20_000, 6, i)
		if radius < altitude * 0.3 do continue // the renderer does not use finer ones there
		camera := up * (R + altitude)
		c := render.place_cascade(camera, sun, radius)
		c.drawn = true
		k := render.cascade_constants(&c, camera, 2048)
		for a in -4 ..= 4 do for b in -4 ..= 4 {
			// Follow the light through this spot of the map down to the planet.
			p := camera + c.right * (radius * f64(a) / 4) + c.up * (radius * f64(b) / 4)
			along := linalg.dot(p, sun)
			inside := along * along - linalg.dot(p, p) + R * R
			if inside < 0 do continue
			hit := p + sun * (-along + math.sqrt(inside)) - camera
			z := linalg.dot([3]f64{f64(k.z.x), f64(k.z.y), f64(k.z.z)}, hit) + f64(k.z.w)
			testing.expectf(t, z > 0 && z < 1, "altitude %v, map %d: z %v", altitude, i, z)
		}
	}
}

// Every preset draws the same scene about equally bright, at any hour, and gives its memory back.
@(test)
all_presets_agree :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	used :: proc() -> (total: int) {
		for m in gpu.memory() do total += m.bytes
		return
	}
	W, H :: 320, 180
	target := gpu.create_texture({label = "test output", width = W, height = H, format = .BGRA8, usage = {.Target}, cpu_read = true})
	defer gpu.destroy_texture(&target)
	before := used()

	place := [3]f64{1, 0, 0}
	camera := render.Camera{forward = linalg.normalize([3]f64{-0.15, 1, 0.2}), fov_y = 1}
	camera.right = linalg.normalize(linalg.cross(camera.forward, place))
	camera.up = linalg.cross(camera.right, camera.forward)

	// Hour, and the luminance a meter may read there (cd/m2).
	Hour :: struct {
		time, low, high: f64,
	}
	hours := [?]Hour{{12, 1000, 20_000}, {6.5, 100, 6000}, {18.35, 0.1, 40}, {0, 0, 1e-4}}
	first: [len(hours)]f64
	for quality in render.Quality {
		settings := render.DEFAULT_SETTINGS
		settings.quality = quality
		settings.terrain = true
		env := environment.DEFAULT
		env.latitude, env.longitude, env.clock.utc_offset = 0, 0, 0
		// Some clouds, the same ones at any date: the limits below are for an open sky.
		env.weather.mode, env.weather.chosen = .Chosen, environment.PRESETS[.Fair]
		r := new(render.Renderer)
		defer free(r)
		if !testing.expect(t, render.init(r, settings, env, place)) do return
		ground := render.make_ground(settings)
		camera.position = place * (render.EARTH_RADIUS + render.surface_height(&ground, place * render.EARTH_RADIUS) + 200)
		for hour, k in hours {
			r.env.clock.hours = hour.time
			r.env.exposure.brighten, r.env.exposure.darken = 1000, 1000
			for _ in 0 ..< 30 {
				gpu.autorelease_scope()
				gpu.begin_frame()
				render.render(r, camera, target, 0.1)
				gpu.end_frame()
			}
			gpu.wait_idle()
			state := render.exposure_state(r)
			metered := f64(state.metered)
			testing.expectf(t, state.now > 0 && math.is_nan(state.now) == false && math.is_inf(state.now) == false, "%v at %v: exposure %v", quality, hour.time, state.now)
			if hour.high > 1e-3 {
				testing.expectf(t, metered > hour.low && metered < hour.high, "%v at %v: metered %v", quality, hour.time, metered)
				if quality == .Low do first[k] = metered
				else do testing.expectf(t, abs(math.log2(metered / first[k])) < 0.35, "%v at %v: metered %v, Low %v", quality, hour.time, metered, first[k])
			}
		}
		// Changing the preset while running costs what the new one costs, nothing more.
		held := used()
		testing.expect(t, render.set_quality(r, quality == .Low ? .High : .Low))
		testing.expect(t, used() != held)
		testing.expect(t, render.set_quality(r, quality))
		{
			gpu.autorelease_scope()
			gpu.begin_frame()
			render.render(r, camera, target)
			gpu.end_frame()
			gpu.wait_idle()
		}
		testing.expect_value(t, used(), held)
		render.destroy(r)
		testing.expect_value(t, used(), before)
	}
}

// On an endless plain, no surface sees another: indirect light must not add to that of the sky,
// or something would count twice.
@(test)
a_plain_has_no_indirect_light :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	target := gpu.create_texture({label = "test output", width = 320, height = 180, format = .BGRA8, usage = {.Target}, cpu_read = true})
	defer gpu.destroy_texture(&target)
	place := [3]f64{1, 0, 0}
	camera := render.Camera{position = place * (render.EARTH_RADIUS + 30), forward = linalg.normalize([3]f64{-1, 1, 0.1}), fov_y = 1}
	camera.right = linalg.normalize(linalg.cross(camera.forward, place))
	camera.up = linalg.cross(camera.right, camera.forward)
	for hours in ([?]f64{12, 17.7}) {
		metered: [2]f64
		for &m, i in metered {
			settings := render.DEFAULT_SETTINGS
			settings.procedural = false // flat at sea level
			settings.indirect = i == 1
			env := environment.DEFAULT
			env.latitude, env.longitude, env.clock.utc_offset, env.clock.hours = 0, 0, 0, hours
			env.weather.mode, env.weather.chosen = .Chosen, environment.PRESETS[.Clear]
			env.exposure.brighten, env.exposure.darken = 1000, 1000
			r := new(render.Renderer)
			defer free(r)
			if !testing.expect(t, render.init(r, settings, env, place)) do return
			for _ in 0 ..< 60 {
				gpu.autorelease_scope()
				gpu.begin_frame()
				render.render(r, camera, target, 0.1)
				gpu.end_frame()
			}
			gpu.wait_idle()
			m = f64(render.exposure_state(r).metered)
			render.destroy(r)
		}
		testing.expectf(t, abs(metered[1] / metered[0] - 1) < 0.02, "at %v: %v without, %v with indirect light", hours, metered[0], metered[1])
	}
}
