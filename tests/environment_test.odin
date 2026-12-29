package tests

import "../engine/environment"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"

// The worked example of NREL's Solar Position Algorithm (Reda and Andreas 2008).
@(test)
sun_stands_where_the_reference_says :: proc(t: ^testing.T) {
	jd := environment.julian_day(2003, 10, 17, 19 + 30.0 / 60 + 30.0 / 3600)
	testing.expect(t, abs(jd - 2452930.312847) < 1e-5)
	sun := environment.solar_position(jd)
	elevation, azimuth := environment.elevation_azimuth(sun.direction, environment.place_direction(39.742476, -105.1786))
	testing.expectf(t, abs(elevation - (90 - 50.12)) < 0.02, "elevation %f", elevation)
	testing.expectf(t, abs(azimuth - 194.34) < 0.02, "azimuth %f", azimuth)
	testing.expectf(t, abs(sun.distance - 0.9965422974) < 1e-4, "distance %f", sun.distance)
}

@(test)
seasons_tilt_the_sun :: proc(t: ^testing.T) {
	declination :: proc(year, month, day: int, hours: f64) -> f64 {
		return math.to_degrees(math.asin(environment.solar_position(environment.julian_day(year, month, day, hours)).direction.z))
	}
	// Solstices and equinox of 2026, UTC.
	testing.expect(t, abs(declination(2026, 6, 21, 8.4) - 23.436) < 0.01)
	testing.expect(t, abs(declination(2026, 12, 21, 20.8) + 23.436) < 0.01)
	testing.expect(t, abs(declination(2026, 3, 20, 14.77)) < 0.01)
}

// The place in the settings decides the light at the anchor, wherever that is.
@(test)
anchor_gets_the_light_of_its_place :: proc(t: ^testing.T) {
	e := environment.DEFAULT
	e.latitude, e.longitude = 41, 29
	home := environment.sun_state(&e, environment.place_direction(41, 29))
	away := environment.sun_state(&e, environment.place_direction(-20, 130))
	e1, a1 := environment.elevation_azimuth(home.direction, environment.place_direction(41, 29))
	e2, a2 := environment.elevation_azimuth(away.direction, environment.place_direction(-20, 130))
	testing.expect(t, abs(e1 - e2) < 1e-6 && abs(a1 - a2) < 1e-6)
	luminance := linalg.dot(home.illuminance, [3]f64{0.2126, 0.7152, 0.0722})
	testing.expectf(t, abs(luminance - 127_500) < 5_000, "%f lux", luminance)
	testing.expect(t, home.illuminance.r > home.illuminance.b) // 5772 K is warmer than the white of the screen
}

@(test)
sun_moves_without_jumps :: proc(t: ^testing.T) {
	e := environment.DEFAULT
	anchor := environment.place_direction(e.latitude, e.longitude)
	e.clock.hours = 0
	e.clock.speed = 60
	before := environment.sun_state(&e, anchor).direction
	for _ in 0 ..< 1440 {
		environment.advance(&e.clock, 1)
		now := environment.sun_state(&e, anchor).direction
		// A quarter of a degree per minute, a little more while the air bends it.
		if step := math.to_degrees(linalg.length(now - before)); step > 0.45 {
			testing.expectf(t, false, "jumps by %f degrees at %f", step, e.clock.hours)
		}
		before = now
	}
}

@(test)
clock_crosses_the_year :: proc(t: ^testing.T) {
	c := environment.Clock{year = 2027, month = 12, day = 31, hours = 23.5, speed = 3600}
	environment.advance(&c, 1)
	testing.expect_value(t, [3]int{c.year, c.month, c.day}, [3]int{2028, 1, 1})
	c.speed = -3600
	environment.advance(&c, 2)
	testing.expect_value(t, [3]int{c.year, c.month, c.day}, [3]int{2027, 12, 31})
	c = {year = 2028, month = 2, day = 28, hours = 23.5, speed = 3600}
	environment.advance(&c, 1)
	testing.expect_value(t, c.day, 29)
}

@(test)
environment_survives_a_file :: proc(t: ^testing.T) {
	e := environment.DEFAULT
	e.clock.hours = 17.25
	e.atmosphere.mie *= 3
	e.exposure.metering = .Manual
	path := "build/test-environment.json"
	testing.expect_value(t, environment.save(path, e), "")
	defer _ = os.remove(path)
	back := environment.DEFAULT
	testing.expect_value(t, environment.load(path, &back), "")
	testing.expect(t, back == e)

	// Part of a file changes only that part; nonsense changes nothing.
	_ = os.write_entire_file(path, transmute([]byte)string(`{"sun": {"temperature": 4000}}`))
	back = e
	testing.expect_value(t, environment.load(path, &back), "")
	testing.expect(t, back.sun.temperature == 4000 && back.sun.illuminance == e.sun.illuminance && back.clock == e.clock)
	_ = os.write_entire_file(path, transmute([]byte)string(`{"latitude": 400}`))
	testing.expect(t, environment.load(path, &back) != "" && back.latitude == e.latitude)
}
