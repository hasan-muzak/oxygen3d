package render

import "../environment"
import "../gpu"
import "core:math"

// Exposure of the picture. The GPU measures and adapts by itself; the CPU may look at
// the result a few frames late, for display only.

// Must match Exposure in shaders/common.slang.
Exposure_State :: struct {
	now, before, ev, metered: f32,
}

// Must match Metering in shaders/exposure.slang.
@(private)
Metering_Constants :: struct {
	a, b, c: [4]f32,
}

@(private)
Exposure :: struct {
	state:     gpu.Buffer,
	histogram: gpu.Buffer,
	clear, guess, count, adapt: gpu.Compute_Pipeline,
	started:   bool,
	settling:  int, // frames that still jump to the measured value
}

@(private)
exposure_init :: proc(e: ^Exposure, outdoors: bool) -> bool {
	e.state = gpu.create_buffer("exposure", size_of(Exposure_State), true)
	(^Exposure_State)(e.state.mapped)^ = {1, 1, 0, 0}
	if !outdoors do return true // plain colours need none
	e.histogram = gpu.create_buffer("exposure", 128 * 4, false)
	e.clear = gpu.create_compute_pipeline("exposure", "clear", {128, 1, 1}) or_return
	e.guess = gpu.create_compute_pipeline("exposure", "guess", {1, 1, 1}) or_return
	e.count = gpu.create_compute_pipeline("exposure", "count", {8, 8, 1}) or_return
	e.adapt = gpu.create_compute_pipeline("exposure", "adapt", {1, 1, 1}) or_return
	return true
}

@(private)
exposure_destroy :: proc(e: ^Exposure) {
	gpu.destroy_buffer(&e.state)
	gpu.destroy_buffer(&e.histogram)
	for p in ([]^gpu.Compute_Pipeline{&e.clear, &e.guess, &e.count, &e.adapt}) do gpu.destroy_compute_pipeline(p)
	e^ = {}
}

// EV of an outdoor scene for the height of the sun in degrees: 15 by day, 3 when civil
// twilight ends, 0 to -4 after that. Only a start for the measurement.
@(private)
usual_ev :: proc "contextless" (elevation: f64) -> f64 {
	points := [?][2]f64{{-18, -4}, {-12, -1.5}, {-6, 3.5}, {0, 10}, {6, 13}, {25, 15}}
	if elevation <= points[0].x do return points[0].y
	for i in 1 ..< len(points) {
		a, b := points[i - 1], points[i]
		if elevation < b.x do return math.lerp(a.y, b.y, (elevation - a.x) / (b.x - a.x))
	}
	return points[len(points) - 1].y
}

// A meter takes everything for middle grey. `white`: share of the land under snow, which has to come out brighter.
@(private)
metering :: proc(e: ^environment.Exposure, f_stop, dt, elevation, white: f64, jump: bool) -> Metering_Constants {
	fixed := e.metering != .Automatic
	ev := e.metering == .Camera ? camera_ev(f_stop, e.shutter, e.iso) : e.ev
	return {
		a = {f32(dt), fixed ? 1 : 0, f32(ev), f32(e.compensation + (fixed ? 0 : white * 0.9))},
		b = {f32(e.low), f32(e.high), f32(e.brighten), f32(e.darken)},
		c = {f32(e.mood), jump ? 1 : 0, f32(clamp(usual_ev(elevation), e.low, e.high)), 0},
	}
}

// Before the first frame, so that it is not black or white.
@(private)
exposure_start :: proc(x: ^Exposure, e: ^environment.Exposure, f_stop, elevation, white: f64, scene: gpu.Texture) {
	if x.started do return
	x.started = true
	x.settling = 8
	m := metering(e, f_stop, 0, elevation, white, true)
	gpu.begin_compute("exposure")
	gpu.dispatch(x.guess, {{gpu.upload(&m), {buffer = x.state}, {buffer = x.histogram}}, {scene}, {}}, {1, 1, 1})
	gpu.end_compute()
}

// Measures this frame for the next one.
@(private)
exposure_update :: proc(x: ^Exposure, e: ^environment.Exposure, f_stop, dt, elevation, white: f64, scene: gpu.Texture) {
	m := metering(e, f_stop, dt, elevation, white, x.settling > 0)
	x.settling = max(0, x.settling - 1)
	b := gpu.Bindings{{gpu.upload(&m), {buffer = x.state}, {buffer = x.histogram}}, {scene}, {}}
	gpu.begin_compute("exposure")
	gpu.dispatch(x.clear, b, {1, 1, 1})
	gpu.dispatch(x.count, b, {(scene.desc.width + 31) / 32, (scene.desc.height + 31) / 32, 1})
	gpu.dispatch(x.adapt, b, {1, 1, 1})
	gpu.end_compute()
}

// What the camera is set to, a few frames ago.
exposure_state :: proc(r: ^Renderer) -> Exposure_State {
	if r.exposure.state.mapped == nil do return {}
	return (^Exposure_State)(r.exposure.state.mapped)^
}
