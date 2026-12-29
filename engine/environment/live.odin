package environment

import "core:math"
import "core:math/linalg"

// The weather that shows. It follows the settings without jumps: chosen weather comes over
// gradually, and so does the way back to natural weather.
Live :: struct {
	started: bool,
	share:   f64,          // of the chosen weather; the rest is natural
	chosen:  Conditions,   // on its way to the chosen ones
	wind:    [2]f64,       // of the chosen weather, to the east and to the north, m/s at 10 m
	ground:  Ground_State, // under chosen weather
	drift:   [2]f64,       // metres that clouds went farther than natural weather takes them
}

// Speed of the clouds with natural weather: that of the weather itself.
WEATHER_SPEED :: 11.0

// Wind where the clouds are, compared with that near the ground.
ALOFT :: 2.2

@(private)
chosen_wind :: proc "contextless" (w: ^Weather) -> [2]f64 {
	s, c := math.sincos(math.to_radians(w.wind_from))
	return {-s, -c} * w.chosen.wind
}

// Moves on by `dt` seconds of real time.
live_advance :: proc "contextless" (l: ^Live, e: ^Environment, dt: f64) {
	w := &e.weather
	target := w.mode == .Chosen ? 1.0 : 0.0
	if !l.started {
		l^ = {started = true, share = target, chosen = w.chosen, wind = chosen_wind(w)}
		// As if this weather had been there for a while.
		settle(&l.ground, &l.chosen, 6)
	}
	// 98 percent of the way within the transition.
	near := w.transition <= 0 ? 1 : 1 - math.exp(-4 * dt / w.transition)
	l.share += (target - l.share) * near
	if abs(target - l.share) < 1e-4 do l.share = target
	from := transmute([size_of(Conditions) / 8]f64)l.chosen
	to := transmute([size_of(Conditions) / 8]f64)w.chosen
	l.chosen = transmute(Conditions)(from + (to - from) * near)
	l.wind += (chosen_wind(w) - l.wind) * near
	// Besides the time of the world, a transition counts as an hour for the ground. Otherwise one
	// would have to wait for minutes to see it get wet.
	hours := dt * abs(e.clock.speed) / 3600 + (w.transition > 0 ? dt / w.transition : 0)
	settle(&l.ground, &l.chosen, min(hours, 6))
	if w.fixed_ground do l.ground = {w.wet, {w.snow, w.snow, w.snow, w.snow}}
	natural := [2]f64{WEATHER_SPEED * math.cos(math.to_radians(e.latitude)), 0}
	l.drift += (l.wind * ALOFT - natural) * l.share * dt * e.clock.speed
}

// How the axes of the world lie to those of the latitudes and longitudes.
Globe :: struct {
	world, place: [3][3]f64, // east, north and up at the anchor
}

globe :: proc "contextless" (e: ^Environment, anchor: [3]f64) -> (g: Globe) {
	g.world.x, g.world.y, g.world.z = local_axes(anchor)
	g.place.x, g.place.y, g.place.z = local_axes(place_direction(e.latitude, e.longitude))
	return
}

@(private)
turn_axes :: proc "contextless" (v: [3]f64, from, to: ^[3][3]f64) -> [3]f64 {
	return to.x * linalg.dot(v, from.x) + to.y * linalg.dot(v, from.y) + to.z * linalg.dot(v, from.z)
}

to_place :: proc "contextless" (g: ^Globe, v: [3]f64) -> [3]f64 { return turn_axes(v, &g.world, &g.place) }
to_world :: proc "contextless" (g: ^Globe, v: [3]f64) -> [3]f64 { return turn_axes(v, &g.place, &g.world) }

// Conditions and wind (to the east and to the north) at a place.
live_weather :: proc "contextless" (l: ^Live, e: ^Environment, place: [3]f64, m: ^Moment) -> (c: Conditions, wind: [2]f64) {
	if l.share >= 1 do return l.chosen, l.wind
	w := e.weather
	w.mode = .Natural
	c = natural_weather(&w, place, m)
	wind = wind_at(&w, place, m)
	if l.share > 0 {
		a, b := transmute([size_of(Conditions) / 8]f64)c, transmute([size_of(Conditions) / 8]f64)l.chosen
		c = transmute(Conditions)(a + (b - a) * l.share)
		wind += (l.wind - wind) * l.share
	}
	return
}

live_ground :: proc "contextless" (l: ^Live, e: ^Environment, place: [3]f64) -> (g: Ground_State) {
	if l.share >= 1 do return l.ground
	natural := e^
	natural.weather.mode = .Natural
	g = ground_state(&natural, place)
	g.wet += (l.ground.wet - g.wet) * l.share
	g.snow += (l.ground.snow - g.snow) * l.share
	return
}

// Metres that the clouds have moved to the east and to the north of the anchor.
cloud_drift :: proc "contextless" (l: ^Live, e: ^Environment, m: ^Moment) -> [2]f64 {
	return {m.seconds * WEATHER_SPEED * math.cos(math.to_radians(e.latitude)), 0} + l.drift
}
