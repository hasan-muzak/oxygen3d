package render

import "../environment"
import "../gpu"
import "core:math"
import "core:math/linalg"

// Rain and snow around the camera, and what drops do where they land.

@(private)
DROP_BOXES :: 3

// Widths of the nested boxes in which drops fall, in metres.
@(private)
DROP_WIDTHS := [DROP_BOXES]f64{6, 15, 36}
@(private)
SPLASH_WIDTH :: 18.0
@(private)
SHUTTER := [2]f64{1.0 / 50, 1.0 / 160} // seconds; the eye follows flakes

// Must match Precipitation in shaders/precipitation.slang.
@(private)
Precipitation_Constants :: struct {
	boxes:              [DROP_BOXES][4]f32,
	fall, splash, info: [4]f32,
}

@(private)
Precipitation :: struct {
	drops, splashes: gpu.Render_Pipeline,
	fallen:          [2][3]f64, // how far rain and snow have come
}

@(private)
precipitation_init :: proc(p: ^Precipitation) -> bool {
	p.drops = gpu.create_render_pipeline({shader = "precipitation", vertex = "vertex_main", fragment = "fragment_main", color = .BGRA8, blend = .Alpha}) or_return
	p.splashes = gpu.create_render_pipeline({shader = "precipitation_splashes", vertex = "vertex_main", fragment = "fragment_main", color = .BGRA8, blend = .Alpha}) or_return
	return true
}

@(private)
precipitation_destroy :: proc(p: ^Precipitation) {
	gpu.destroy_render_pipeline(&p.drops)
	gpu.destroy_render_pipeline(&p.splashes)
	p^ = {}
}

// Over the finished picture, in the pass that makes it: another pass would cost more than the drops.
@(private)
precipitation_draw :: proc(p: ^Precipitation, r: ^Renderer, frame, air, shadows: gpu.Buffer_Slice, camera, moved: [3]f64, altitude, dt: f64, output: gpu.Texture) {
	w, c := &r.weather, &r.clouds
	most := int(f64(r.quality.drops) * r.work)
	rate := w.here.rain
	up := linalg.normalize(camera)
	speeds := [2]f64{5.5 + 1.3 * math.pow(min(rate, 40), 0.3), 1.3}
	falls: [2][3]f64
	for speed, i in speeds {
		falls[i] = w.wind * (i == 0 ? 0.55 : 0.8) - up * speed // the wind is weaker down here
		p.fallen[i] += falls[i] * dt
		// Keep the numbers small; every box fits a whole number of times.
		for &x in p.fallen[i] do x = wrap(x, DROP_WIDTHS[0] * DROP_WIDTHS[1] * DROP_WIDTHS[2])
	}
	if rate < 0.02 || most == 0 || altitude > r.env.weather.cloud_base + 500 do return

	maps := r.shadows.maps.native != nil ? r.shadows.maps : r.sky_light.mirror
	heights, colors := r.indirect.heights, r.indirect.colors
	if heights.native == nil do heights, colors = r.sky_light.mirror, r.sky_light.mirror
	snow := environment.snow_share(w.here.temperature - altitude * environment.LAPSE)
	past := moved / max(dt, 1e-3)
	if linalg.length(past) > 40 do past *= 40 / linalg.length(past) // longer streaks would be lines
	for share, i in ([2]f64{1 - snow, snow}) {
		count := int(f64(most) * share)
		if count < 8 do continue
		k: Precipitation_Constants
		for width, b in DROP_WIDTHS do k.boxes[b] = vec4({wrap(p.fallen[i].x - camera.x, width), wrap(p.fallen[i].y - camera.y, width), wrap(p.fallen[i].z - camera.z, width)} / width, width)
		k.fall = vec4((falls[i] - past) * SHUTTER[i], f64(i))
		plane := &r.indirect.plane
		k.splash = {f32(wrap(linalg.dot(camera, plane.x), SPLASH_WIDTH) / SPLASH_WIDTH), f32(wrap(linalg.dot(camera, plane.y), SPLASH_WIDTH) / SPLASH_WIDTH), SPLASH_WIDTH, f32(wrap(r.seconds, 3600))}
		// Snow of 3 mm of water per hour is already heavy.
		k.info = {f32(count), i == 0 ? 20 : 3, f32(output.desc.width), f32(output.desc.height)}
		b := gpu.Bindings {
			{frame, air, w.constants, r.indirect.constants, shadows, gpu.upload(&k), {buffer = r.exposure.state}, {buffer = r.sky_light.harmonics}},
			{r.depth, w.map_, c.depths, r.atmosphere.transmittance, maps, heights, colors, r.develop.table},
			{r.sampler, r.tiling},
		}
		if i == 0 && with_relief(r.settings) do gpu.draw(p.splashes, b, 3, count / 5)
		gpu.draw(p.drops, b, 3, count)
	}
}
