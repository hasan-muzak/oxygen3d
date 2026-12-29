// The outdoors as numbers: date, place, sun and air. Knows nothing about the GPU.
package environment

import "core:math"
import "core:math/linalg"

// Where the sun is, as seen from the middle of the Earth.
Solar_Position :: struct {
	direction: [3]f64, // unit vector in the planet's own axes: z north, x at longitude 0, y at 90 degrees east
	distance:  f64,    // in astronomical units; about 0.983 in January and 1.017 in July
}

// Days since the start of the Julian calendar's count, for a time in UTC.
julian_day :: proc "contextless" (year, month, day: int, hours: f64) -> f64 {
	y, m := year, month
	if m <= 2 {
		y -= 1
		m += 12
	}
	century := math.floor_div(y, 100)
	leap := 2 - century + math.floor_div(century, 4)
	return math.floor(365.25 * f64(y + 4716)) + math.floor(30.6001 * f64(m + 1)) + f64(day + leap) - 1524.5 + hours / 24
}

// After Meeus, Astronomical Algorithms, chapters 12, 22 and 25. Within 0.01 degrees
// between 1950 and 2050, a fiftieth of the sun's width.
solar_position :: proc "contextless" (jd: f64) -> Solar_Position {
	d := jd - 2451545
	t := d / 36525
	mean_longitude := 280.46646 + t * (36000.76983 + t * 0.0003032)
	anomaly := math.to_radians(357.52911 + t * (35999.05029 - t * 0.0001537))
	eccentricity := 0.016708634 - t * (0.000042037 + t * 0.0000001267)
	center := (1.914602 - t * (0.004817 + t * 0.000014)) * math.sin(anomaly) +
	          (0.019993 - t * 0.000101) * math.sin(2 * anomaly) + 0.000289 * math.sin(3 * anomaly)
	// The Moon's pull tilts the Earth's axis a little, and light takes time to arrive.
	node := math.to_radians(125.04 - 1934.136 * t)
	nutation := -0.00478 * math.sin(node)
	longitude := math.to_radians(mean_longitude + center - 0.00569 + nutation)
	tilt := math.to_radians(23.4392911 - t * (0.0130042 + t * (0.00000016 - t * 0.000000504)) + 0.00256 * math.cos(node))

	declination := math.asin(math.sin(tilt) * math.sin(longitude))
	right_ascension := math.atan2(math.cos(tilt) * math.sin(longitude), math.cos(longitude))
	sidereal := math.to_radians(math.mod(280.46061837 + 360.98564736629 * d + t * t * (0.000387933 - t / 38710000) + nutation * math.cos(tilt), 360))
	// Longitude of the place where the sun is overhead.
	s, c := math.sincos(right_ascension - sidereal)
	return {
		direction = {math.cos(declination) * c, math.cos(declination) * s, math.sin(declination)},
		distance  = 1.000001018 * (1 - eccentricity * eccentricity) / (1 + eccentricity * math.cos(anomaly + math.to_radians(center))),
	}
}

// Unit vector from the planet's centre to a place given in degrees.
place_direction :: proc "contextless" (latitude, longitude: f64) -> [3]f64 {
	sa, ca := math.sincos(math.to_radians(latitude))
	so, co := math.sincos(math.to_radians(longitude))
	return {ca * co, ca * so, sa}
}

// Latitude and longitude of a direction, in degrees.
direction_place :: proc "contextless" (d: [3]f64) -> (latitude, longitude: f64) {
	return math.to_degrees(math.asin(clamp(d.z / linalg.length(d), -1, 1))), math.to_degrees(math.atan2(d.y, d.x))
}

// East, north and up at a place.
local_axes :: proc "contextless" (up: [3]f64) -> (east, north, u: [3]f64) {
	u = linalg.normalize(up)
	east = abs(u.z) > 0.999999 ? {0, 1, 0} : linalg.normalize(linalg.cross([3]f64{0, 0, 1}, u))
	return east, linalg.cross(u, east), u
}

// Height over the horizon and compass direction (clockwise from north), in degrees.
elevation_azimuth :: proc "contextless" (direction, up: [3]f64) -> (elevation, azimuth: f64) {
	east, north, u := local_axes(up)
	elevation = math.to_degrees(math.asin(clamp(linalg.dot(direction, u), -1, 1)))
	azimuth = math.to_degrees(math.atan2(linalg.dot(direction, east), linalg.dot(direction, north)))
	if azimuth < 0 do azimuth += 360
	return
}

// How much the air lifts the sun near the horizon, in degrees, for its true
// elevation. After Saemundsson, at sea level and 10 degrees Celsius.
refraction :: proc "contextless" (elevation: f64) -> f64 {
	if elevation > 85 do return 0
	// Fades out below the horizon, where the formula has no meaning.
	e := max(elevation, -1.9)
	lift := 1.02 / 60 / math.tan(math.to_radians(e + 10.3 / (e + 5.11)))
	return lift * clamp((elevation + 6) / 4.1, 0, 1)
}
