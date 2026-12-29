package tests

import "../engine/environment"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:testing"

// Weather all over the year and the globe: sane numbers, and all kinds of it.
@(test)
weather_is_plausible :: proc(t: ^testing.T) {
	rand.reset(3)
	e := environment.DEFAULT
	N :: 6000
	clear, overcast, wet, storm, fog, snowy: int
	cover := 0.0
	for _ in 0 ..< N {
		e.clock.month, e.clock.day, e.clock.hours = 1 + rand.int_max(12), 1 + rand.int_max(28), rand.float64() * 24
		place := environment.place_direction(rand.float64() * 130 - 65, rand.float64() * 360 - 180)
		m := environment.moment(&e)
		c := environment.weather_at(&e.weather, place, &m)
		testing.expect(t, c.pressure > 960 && c.pressure < 1060)
		testing.expect(t, c.temperature > -60 && c.temperature < 55)
		testing.expect(t, c.humidity >= 0 && c.humidity <= 1 && c.wind > 0 && c.wind < 40)
		testing.expect(t, c.rain >= 0 && c.rain < 60)
		if c.rain > 0.3 do testing.expect(t, c.cover > 0.6) // no rain from a clear sky
		density := environment.air_density(&c)
		testing.expect(t, density > 1.0 && density < 1.7)
		cover += c.cover / N
		if c.cover < 0.1 do clear += 1
		if c.cover > 0.9 do overcast += 1
		if c.rain > 0.3 do wet += 1
		if c.storm > 0.3 do storm += 1
		if c.fog > 0.3 do fog += 1
		if c.rain > 0.3 && environment.snow_share(c.temperature) > 0.5 do snowy += 1
	}
	log.infof("mean cover %.2f; clear %.0f%%, overcast %.0f%%, rain %.0f%%, storm %.1f%%, fog %.1f%%, snow %.1f%%", cover,
		100 * f64(clear) / N, 100 * f64(overcast) / N, 100 * f64(wet) / N, 100 * f64(storm) / N, 100 * f64(fog) / N, 100 * f64(snowy) / N)
	testing.expect(t, cover > 0.3 && cover < 0.7)
	testing.expect(t, clear > N / 20 && overcast > N / 20 && wet > N / 30 && wet < N / 3)
	testing.expect(t, storm > 0 && fog > 0 && snowy > 0)
}

// Continuous in place and time, the same every time it is asked, different for another seed.
@(test)
weather_has_no_seams :: proc(t: ^testing.T) {
	e := environment.DEFAULT
	for start in ([?][2]f64{{41, 29}, {-10, 179.99}, {0, 0}, {68, -90}}) {
		before: environment.Conditions
		for i in 0 ..< 400 {
			place := environment.place_direction(start.x, start.y + f64(i) * 0.001) // about 100 m apart
			m := environment.moment(&e, f64(i) / 3600)
			c := environment.weather_at(&e.weather, place, &m)
			testing.expect(t, c == environment.weather_at(&e.weather, place, &m))
			if i > 0 {
				testing.expect(t, abs(c.cover - before.cover) < 0.02 && abs(c.rain - before.rain) < 0.6 && abs(c.temperature - before.temperature) < 0.1)
				testing.expect(t, abs(c.fog - before.fog) < 0.05 && abs(c.kind - before.kind) < 0.03)
			}
			before = c
		}
	}
	m := environment.moment(&e)
	place := environment.place_direction(41, 29)
	a := environment.weather_at(&e.weather, place, &m)
	e.weather.seed = 2
	testing.expect(t, a != environment.weather_at(&e.weather, place, &m))
	w := environment.wind_at(&e.weather, place, &m)
	testing.expect(t, abs(linalg.length(w) - environment.weather_at(&e.weather, place, &m).wind) < 1e-9)
}

// Rain soaks, sun dries, frost keeps snow and warmth melts it.
@(test)
ground_follows_the_weather :: proc(t: ^testing.T) {
	g: environment.Ground_State
	c := environment.PRESETS[.Heavy_Rain]
	environment.settle(&g, &c, 0.5)
	testing.expect(t, g.wet > 0.95 && g.snow[0] == 0)
	c = environment.PRESETS[.Clear]
	environment.settle(&g, &c, 12)
	testing.expect(t, g.wet < 0.1)
	c = environment.PRESETS[.Snow]
	environment.settle(&g, &c, 10)
	testing.expect(t, g.snow[0] > 0.1 && g.snow[0] < 0.4)
	deep := g.snow[0]
	c = environment.PRESETS[.Fair]
	environment.settle(&g, &c, 6)
	testing.expect(t, g.snow[0] < deep - 0.05 && g.snow[3] > g.snow[0])
	testing.expect(t, !math.is_nan(g.wet))
}
