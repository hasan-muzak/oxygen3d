package environment

import "core:math"
import "core:math/linalg"

// The weather as a function of place, time and seed. Nothing is stepped forwards, so it is
// the same on every machine and has no memory: jumping to another day or another country
// gives the weather that would have been there anyway.

// The state of the air over one place.
Conditions :: struct {
	temperature: f64, // °C at sea level
	humidity:    f64, // relative, near the ground, 0 to 1
	pressure:    f64, // hPa at sea level
	cover:       f64, // share of the sky under low clouds
	kind:        f64, // of those: 0 flat layers, 0.5 heaps, 1 thunderclouds
	high:        f64, // share under thin ice clouds
	rain:        f64, // mm of water per hour, also when it falls as snow
	storm:       f64, // 0 to 1: how likely lightning is
	fog:         f64, // 0 to 1
	dust:        f64, // 0 to 1
	wind:        f64, // m/s at 10 m
}

Weather_Mode :: enum {
	Natural, // follows from place, date and seed
	Chosen,  // goes over to `chosen` and stays there
}

Weather :: struct {
	mode:       Weather_Mode,
	seed:       int,
	chosen:     Conditions,
	wind_from:  f64, // degrees from north, for chosen weather
	transition: f64, // seconds of real time to go over to chosen weather
	// What the climate adds to the one of the latitude.
	warmer:     f64, // °C
	wetter:     f64, // -1 to 1
	// Clouds.
	cloud_base:      f64, // metres above sea level
	cloud_thickness: f64, // of ordinary heaps, metres; storms grow four times as tall
	cloud_density:   f64, // scattering inside, 1/m
	// The ground, instead of what the weather makes of it.
	fixed_ground: bool,
	wet:          f64, // 0 to 1
	snow:         f64, // metres
}

Preset :: enum {
	Clear, Fair, Broken, Overcast, Drizzle, Heavy_Rain, Thunderstorm, Mist, Dense_Fog, Snow, Dusty,
}

PRESETS := [Preset]Conditions {
	.Clear        = {temperature = 20, humidity = 0.40, pressure = 1025, cover = 0.00, kind = 0.45, high = 0.05, wind = 2},
	.Fair         = {temperature = 20, humidity = 0.55, pressure = 1018, cover = 0.35, kind = 0.50, high = 0.15, wind = 4},
	.Broken       = {temperature = 16, humidity = 0.68, pressure = 1010, cover = 0.62, kind = 0.42, high = 0.40, wind = 6},
	.Overcast     = {temperature = 12, humidity = 0.80, pressure = 1004, cover = 1.00, kind = 0.12, high = 0.50, wind = 5},
	.Drizzle      = {temperature = 11, humidity = 0.92, pressure = 1001, cover = 1.00, kind = 0.15, high = 0.50, rain = 1.5, fog = 0.12, wind = 4},
	.Heavy_Rain   = {temperature = 12, humidity = 0.96, pressure = 992,  cover = 1.00, kind = 0.55, high = 0.60, rain = 14, fog = 0.15, wind = 9},
	.Thunderstorm = {temperature = 21, humidity = 0.92, pressure = 990,  cover = 0.85, kind = 1.00, high = 0.70, rain = 28, storm = 1, fog = 0.08, wind = 12},
	.Mist         = {temperature = 8,  humidity = 0.97, pressure = 1021, cover = 0.10, kind = 0.40, high = 0.20, fog = 0.35, wind = 1},
	.Dense_Fog    = {temperature = 6,  humidity = 1.00, pressure = 1022, cover = 0.60, kind = 0.05, high = 0.20, fog = 1.00, wind = 0.5},
	.Snow         = {temperature = -4, humidity = 0.90, pressure = 1002, cover = 1.00, kind = 0.20, high = 0.50, rain = 2.5, fog = 0.15, wind = 4},
	.Dusty        = {temperature = 33, humidity = 0.12, pressure = 1008, cover = 0.05, kind = 0.40, high = 0.20, dust = 1.00, wind = 11},
}

DEFAULT_WEATHER :: Weather {
	mode = .Natural, seed = 1, transition = 20, wind_from = 285,
	chosen = {temperature = 20, humidity = 0.55, pressure = 1018, cover = 0.35, kind = 0.5, high = 0.15, wind = 4},
	cloud_base = 1500, cloud_thickness = 1800, cloud_density = 0.045,
}

// What the weather depends on besides the place.
Moment :: struct {
	seconds: f64, // since the epoch of the Julian days
	season:  f64, // -1 in the northern midwinter, 1 in midsummer
	sun:     [3]f64, // towards the sun, in the axes of the latitudes and longitudes
}

moment :: proc "contextless" (e: ^Environment, hours_ago := 0.0) -> (m: Moment) {
	c := e.clock
	day := julian_day(c.year, c.month, c.day, c.hours - c.utc_offset) - hours_ago / 24
	m.seconds = day * 86400
	m.sun = solar_position(day).direction
	m.season = clamp(m.sun.z / 0.3978, -1, 1)
	return
}

@(private)
smooth :: proc "contextless" (low, high, x: f64) -> f64 {
	t := clamp((x - low) / (high - low), 0, 1)
	return t * t * (3 - 2 * t)
}

@(private)
hash :: proc "contextless" (x, y, z: i64, seed: u64) -> u64 {
	h := seed ~ (u64(x) * 0x9E3779B97F4A7C15) ~ (u64(y) * 0xC2B2AE3D27D4EB4F) ~ (u64(z) * 0x165667B19E3779F9)
	h = (h ~ (h >> 30)) * 0xBF58476D1CE4E5B9
	h = (h ~ (h >> 27)) * 0x94D049BB133111EB
	return h ~ (h >> 31)
}

// Even random number in [0, 1) for a cell.
random_of :: proc "contextless" (x, y, z: i64, seed: u64) -> f64 {
	return f64(hash(x, y, z, seed) >> 11) / f64(1 << 53)
}

// Smooth noise in about [-1, 1].
@(private)
smooth_noise :: proc "contextless" (p: [3]f64, seed: u64) -> f64 {
	c := [3]f64{math.floor(p.x), math.floor(p.y), math.floor(p.z)}
	f := p - c
	x, y, z := i64(c.x), i64(c.y), i64(c.z)
	w := f * f * f * (f * (f * 6 - 15) + 10)
	corner :: proc "contextless" (x, y, z: i64, f: [3]f64, seed: u64) -> f64 {
		h := hash(x, y, z, seed)
		// One of the twelve edges of a cube (Perlin 2002).
		u := h & 8 == 0 ? f.x : f.y
		v := h & 12 == 0 ? f.y : h & 13 == 12 ? f.x : f.z
		return (h & 1 == 0 ? u : -u) + (h & 2 == 0 ? v : -v)
	}
	lerp :: math.lerp
	a := lerp(corner(x, y, z, f, seed), corner(x + 1, y, z, f - {1, 0, 0}, seed), w.x)
	b := lerp(corner(x, y + 1, z, f - {0, 1, 0}, seed), corner(x + 1, y + 1, z, f - {1, 1, 0}, seed), w.x)
	c0 := lerp(corner(x, y, z + 1, f - {0, 0, 1}, seed), corner(x + 1, y, z + 1, f - {1, 0, 1}, seed), w.x)
	d := lerp(corner(x, y + 1, z + 1, f - {0, 1, 1}, seed), corner(x + 1, y + 1, z + 1, f - {1, 1, 1}, seed), w.x)
	return lerp(lerp(a, b, w.y), lerp(c0, d, w.y), w.z) * 1.5
}

// Noise on the globe that drifts and slowly turns into other noise. `size` in metres, `life` and
// `seconds` in seconds.
@(private)
moving_noise :: proc "contextless" (p: [3]f64, size, life, seconds: f64, seed: u64) -> f64 {
	t := seconds / life
	k := math.floor(t)
	x := smooth(0, 1, t - k)
	a := smooth_noise(p / size, seed + u64(k))
	b := smooth_noise(p / size, seed + u64(k) + 1)
	// Half-way, two unrelated values partly cancel out.
	return math.lerp(a, b, x) / math.sqrt(x * x + (1 - x) * (1 - x))
}

GLOBE :: 6_371_000.0 // metres; the weather keeps the scale of the Earth on any planet

// The whole weather drifts to the east. `place` is a direction in the axes of latitudes and longitudes.
@(private)
drifted :: proc "contextless" (place: [3]f64, seconds: f64) -> [3]f64 {
	s, c := math.sincos(-seconds * 11 / GLOBE)
	return [3]f64{place.x * c - place.y * s, place.x * s + place.y * c, place.z} * GLOBE
}

@(private)
pressure_of :: proc "contextless" (p: [3]f64, seconds: f64, seed: u64) -> f64 {
	return 1014 + 15 * moving_noise(p, 1_500_000, 190_000, seconds, seed) + 6 * moving_noise(p, 480_000, 90_000, seconds, seed + 1000)
}

// Relative humidity cannot say when dew falls: temperature moves over the day while the water stays.
@(private)
warmth :: proc "contextless" (w: ^Weather, place: [3]f64, m: ^Moment) -> (mean, now: f64) {
	latitude := math.asin(clamp(place.z, -1, 1))
	c := math.cos(latitude)
	mean = -16 + 43 * c * c + 13 * m.season * math.sin(latitude) + w.warmer
	// The ground lags behind the sun by about two hours.
	s, k := math.sincos(math.to_radians(f64(-30)))
	late := [3]f64{m.sun.x * k + m.sun.y * -s, m.sun.x * s + m.sun.y * k, m.sun.z}
	return mean, mean + 6.5 * linalg.dot(place, late) - 1.5
}

natural_weather :: proc "contextless" (w: ^Weather, place: [3]f64, m: ^Moment) -> (c: Conditions) {
	seed := u64(w.seed) * 7919
	p := drifted(place, m.seconds)
	c.pressure = pressure_of(p, m.seconds, seed)
	low := clamp((1014 - c.pressure) / 18, -1, 1)

	latitude := math.to_degrees(math.asin(clamp(place.z, -1, 1)))
	// Wet at the equator and in the middle latitudes, dry where air sinks between them.
	belt := 0.10 * math.cos(math.to_radians(latitude * 6)) - 0.02
	moist := 0.57 + belt + 0.30 * low + 0.35 * w.wetter +
		0.24 * moving_noise(p, 620_000, 120_000, m.seconds, seed + 2000) +
		0.13 * moving_noise(p, 110_000, 30_000, m.seconds, seed + 3000)

	mean, now := warmth(w, place, m)
	change := 5 * moving_noise(p, 1_100_000, 200_000, m.seconds, seed + 4000) - 3 * low
	mean += change
	now += change
	// Clouds take the edge off day and night.
	veil := smooth(0.45, 0.85, moist)
	c.temperature = math.lerp(now, mean, veil * 0.7)

	day := linalg.dot(place, m.sun)
	lively := 0.42 + 0.25 * clamp(day, -0.6, 1) + 0.012 * (mean - 10) + 0.30 * moving_noise(p, 170_000, 40_000, m.seconds, seed + 5000)
	small := 0.10 * moving_noise(p, 34_000, 9_000, m.seconds, seed + 6000)
	c.cover = smooth(0.34, 0.86, moist + small)
	c.storm = smooth(0.70, 0.92, moist + small) * smooth(0.52, 0.78, lively)
	c.kind = clamp(math.lerp(0.08 + 0.55 * clamp(lively, 0, 1), 1, c.storm), 0, 1)
	c.high = smooth(0.30, 0.80, moist + 0.25 * moving_noise(p, 260_000, 60_000, m.seconds, seed + 7000))
	c.rain = 5 * math.pow(smooth(0.72, 1.05, moist + small), 1.5) + 30 * c.storm * c.storm

	dew := mean - 2 - 22 * (1 - clamp(moist + 0.12, 0, 1))
	c.humidity = clamp(1 - (c.temperature - dew) / 24, 0.08, 1)
	wind := 2.5 + 7 * math.pow(clamp(0.5 + 0.5 * low, 0, 1), 2) + 3 * moving_noise(p, 300_000, 50_000, m.seconds, seed + 8000)
	c.wind = max(0.3, wind) + 6 * c.storm
	c.fog = smooth(0.90, 1.0, c.humidity) * (1 - smooth(3, 8, c.wind)) + 0.012 * min(c.rain, 15)
	c.dust = smooth(0.30, 0.12, c.humidity) * smooth(5, 11, c.wind)
	return
}

// `place` is a direction in the axes of latitudes and longitudes, see place_direction.
weather_at :: proc "contextless" (w: ^Weather, place: [3]f64, m: ^Moment) -> Conditions {
	return w.mode == .Natural ? natural_weather(w, place, m) : w.chosen
}

// Where the wind blows to, as a part to the east and one to the north, m/s at 10 m. It
// follows the lines of equal pressure, turned a little towards the low.
wind_at :: proc "contextless" (w: ^Weather, place: [3]f64, m: ^Moment) -> [2]f64 {
	speed := weather_at(w, place, m).wind
	if w.mode == .Chosen {
		s, c := math.sincos(math.to_radians(w.wind_from))
		return {-s, -c} * speed
	}
	east, north, _ := local_axes(place)
	STEP :: 0.012
	seed := u64(w.seed) * 7919
	at :: proc "contextless" (p: [3]f64, seconds: f64, seed: u64) -> f64 { return pressure_of(drifted(linalg.normalize(p), seconds), seconds, seed) }
	slope := [2]f64{at(place + east * STEP, m.seconds, seed) - at(place - east * STEP, m.seconds, seed),
	                at(place + north * STEP, m.seconds, seed) - at(place - north * STEP, m.seconds, seed)}
	// Low pressure on the left in the north, on the right in the south.
	along := [2]f64{-slope.y, slope.x} * (place.z >= 0 ? 1 : -1) - 0.35 * slope
	along += {0.6, 0} // the westerlies keep it from being still or random where the pressure is even
	return linalg.normalize(along) * speed
}

// kg/m3 of moist air, from pressure and temperature.
air_density :: proc "contextless" (c: ^Conditions) -> f64 {
	kelvin := c.temperature + 273.15
	vapour := c.humidity * 6.112 * math.exp(17.62 * c.temperature / (243.12 + c.temperature)) // hPa, Magnus
	return ((c.pressure - vapour) / 287.05 + vapour / 461.5) * 100 / kelvin
}

// Water and snow that lie on open ground.
Ground_State :: struct {
	wet:  f64,    // 0 dry, 1 soaked with puddles
	snow: [4]f64, // metres, at the heights in SNOW_HEIGHTS
}

SNOW_HEIGHTS :: [4]f64{0, 1000, 2000, 4000}
LAPSE :: 0.0065 // °C per metre of height

// Share of what falls that is snow.
snow_share :: proc "contextless" (temperature: f64) -> f64 {
	return 1 - smooth(-0.5, 2.0, temperature)
}

// Hours until the ground loses two thirds of its water.
drying_hours :: proc "contextless" (c: ^Conditions) -> f64 {
	return clamp(3.5 / (0.25 + max(c.temperature, 0) * 0.05) / max(1.15 - c.humidity, 0.15) / (0.6 + c.wind * 0.12), 0.7, 40)
}

// Moves the state on by some hours of weather.
settle :: proc "contextless" (g: ^Ground_State, c: ^Conditions, hours: f64) {
	heights := SNOW_HEIGHTS
	thaw := 0.0
	for &s, i in g.snow {
		t := c.temperature - heights[i] * LAPSE
		s += c.rain * 0.001 * 8 * snow_share(t) * hours // fresh snow takes eight times the room of water
		melt := (max(t, 0) * 0.0006 + 0.00002) * (1 + 0.25 * c.rain) * hours
		if i == 0 do thaw = min(melt, s) * 125
		s = clamp(s - melt, 0, 3)
	}
	rain := c.rain * (1 - snow_share(c.temperature))
	// 1.5 mm soak the ground.
	g.wet = clamp(1 - (1 - g.wet) * math.exp(-(rain * hours + thaw) / 1.5), 0, 1)
	if rain < 0.05 do g.wet *= math.exp(-hours / drying_hours(c))
}

// The ground at a place, from the weather it had over the last days.
ground_state :: proc "contextless" (e: ^Environment, place: [3]f64) -> (g: Ground_State) {
	ages := [?]f64{72, 60, 48, 40, 32, 25, 19, 14, 10, 7, 4.5, 2.5, 1, 0}
	if e.weather.mode == .Chosen do return
	for i in 0 ..< len(ages) - 1 {
		m := moment(e, (ages[i] + ages[i + 1]) / 2)
		c := natural_weather(&e.weather, place, &m)
		settle(&g, &c, ages[i] - ages[i + 1])
	}
	return
}
