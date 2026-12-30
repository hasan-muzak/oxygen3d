package environment

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"

Clock :: struct {
	year, month, day: int,
	hours:            f64, // local time, 0 to 24
	utc_offset:       f64, // hours ahead of UTC
	speed:            f64, // seconds of the world per real second; 0 stops the sun
}

Sun :: struct {
	illuminance:      f64, // lux above the air, at the mean distance from the Earth
	angular_diameter: f64, // degrees, at the mean distance
	temperature:      f64, // kelvin; gives the colour above the air
}

// A gas or haze that thins out with height.
Atmosphere :: struct {
	planet_radius:     f64,    // metres
	height:            f64,    // of the top of the air, metres
	rayleigh:          [3]f64, // scattering at sea level for red, green and blue, 1/m
	rayleigh_height:   f64,    // metres over which it falls to 1/e
	mie:               f64,    // scattering of aerosols at sea level, 1/m
	mie_absorption:    f64,    // 1/m
	mie_height:        f64,
	mie_anisotropy:    f64,    // 0: scatters evenly, towards 1: forwards
	ozone:             [3]f64, // absorption at the middle of its layer, 1/m
	ozone_altitude:    f64,
	ozone_width:       f64,    // half the thickness of the layer
	ground_albedo:     [3]f64, // of the land in general, for light it sends back up
	// Mist that lies near the ground.
	haze:              f64,    // scattering at its base, 1/m; 0.0001 hides things 40 km away
	haze_height:       f64,    // metres over which it falls to 1/e
	haze_base:         f64,    // altitude of its densest part
}

Metering :: enum {
	Automatic, // the eye or camera adapts to what it sees
	Manual,
	Camera, // from the f-stop, the time the shutter is open, and the ISO value
}

Exposure :: struct {
	metering:     Metering,
	ev:           f64, // manual exposure, EV at ISO 100
	iso:          f64, // for Metering.Camera, with the f-stop of the picture
	shutter:      f64, // the same, seconds
	compensation: f64, // stops added to either
	low, high:    f64, // limits of the automatic exposure, EV at ISO 100
	brighten:     f64, // stops per second when it gets darker
	darken:       f64, // when it gets brighter
	mood:         f64, // 1: dusk looks as dim as to the eye, 0: everything is exposed the same
	white:        f64, // colour temperature that looks white, kelvin; daylight like the sun above the air
}

Environment :: struct {
	clock:           Clock,
	latitude:        f64, // degrees north
	longitude:       f64, // degrees east
	sun:             Sun,
	atmosphere:      Atmosphere,
	exposure:        Exposure,
	shadow_distance: f64, // metres
	weather:         Weather,
}

// Air on a clear day in the middle latitudes of the Earth.
//
// Papers give scattering for light of 680, 550 and 440 nm. Taken as the red, green and blue of
// a screen, they turn dusk purple: screen red is near 610 nm, where ozone absorbs the most.
// The values here were fitted so that three channels give the sky colour of a calculation
// with 31 wavelengths, within 7 percent from noon to 3 degrees below the horizon. Aerosols have an
// optical depth of 0.04; one sees about 90 km.
DEFAULT :: Environment {
	clock = {year = 2026, month = 9, day = 22, hours = 9.5, utc_offset = 3, speed = 1},
	latitude = 41, longitude = 29,
	sun = {illuminance = 127_500, angular_diameter = 0.5332, temperature = 5772},
	atmosphere = {
		planet_radius = 6_371_000, height = 100_000,
		rayleigh = {6.8e-6, 13.558e-6, 31.0e-6}, rayleigh_height = 8000,
		mie = 3.0e-5, mie_absorption = 0.3e-5, mie_height = 1200, mie_anisotropy = 0.8,
		ozone = {2.4e-6, 1.86e-6, 0.15e-6}, ozone_altitude = 25_000, ozone_width = 15_000,
		ground_albedo = {0.12, 0.13, 0.09},
		haze = 0, haze_height = 150, haze_base = 0,
	},
	exposure = {metering = .Automatic, ev = 14.5, iso = 100, shutter = 1.0 / 4000, low = -4, high = 17, brighten = 1.5, darken = 3, mood = 1, white = 5772},
	shadow_distance = 20_000,
	weather = DEFAULT_WEATHER,
}

// Brings every value into the range that means something. Returns what it changed,
// in the temporary allocator.
validate :: proc(e: ^Environment) -> (changed: []string) {
	out := make([dynamic]string, context.temp_allocator)
	fix :: proc(out: ^[dynamic]string, name: string, v: ^f64, low, high: f64) {
		old := v^
		v^ = math.is_nan(old) ? low : clamp(old, low, high)
		if v^ != old do append(out, fmt.tprintf("%s: %v is outside %v to %v", name, old, low, high))
	}
	fix3 :: proc(out: ^[dynamic]string, name: string, v: ^[3]f64, low, high: f64) {
		for &x in v do fix(out, name, &x, low, high)
	}
	c := &e.clock
	if c.month < 1 || c.month > 12 || c.year < 1600 || c.year > 3000 || c.day < 1 || c.day > month_days(c.year, clamp(c.month, 1, 12)) {
		append(&out, fmt.tprintf("date: %04d-%02d-%02d does not exist or is outside 1600 to 3000", c.year, c.month, c.day))
		c.year, c.month = clamp(c.year, 1600, 3000), clamp(c.month, 1, 12)
		c.day = clamp(c.day, 1, month_days(c.year, c.month))
	}
	fix(&out, "hours", &c.hours, 0, 24)
	fix(&out, "utc_offset", &c.utc_offset, -12, 14)
	fix(&out, "speed", &c.speed, -100_000, 100_000)
	fix(&out, "latitude", &e.latitude, -90, 90)
	fix(&out, "longitude", &e.longitude, -180, 180)
	fix(&out, "illuminance", &e.sun.illuminance, 0, 10_000_000)
	fix(&out, "angular_diameter", &e.sun.angular_diameter, 0.05, 10)
	fix(&out, "temperature", &e.sun.temperature, 1700, 25_000)
	a := &e.atmosphere
	fix(&out, "planet_radius", &a.planet_radius, 100_000, 100_000_000)
	fix(&out, "height", &a.height, 5_000, 1_000_000)
	fix3(&out, "rayleigh", &a.rayleigh, 0, 1e-3)
	fix(&out, "rayleigh_height", &a.rayleigh_height, 100, 100_000)
	fix(&out, "mie", &a.mie, 0, 1e-2)
	fix(&out, "mie_absorption", &a.mie_absorption, 0, 1e-2)
	fix(&out, "mie_height", &a.mie_height, 50, 100_000)
	fix(&out, "mie_anisotropy", &a.mie_anisotropy, -0.95, 0.95)
	fix3(&out, "ozone", &a.ozone, 0, 1e-3)
	fix(&out, "ozone_altitude", &a.ozone_altitude, 0, 1_000_000)
	fix(&out, "ozone_width", &a.ozone_width, 100, 1_000_000)
	fix3(&out, "ground_albedo", &a.ground_albedo, 0, 0.95)
	fix(&out, "haze", &a.haze, 0, 1e-2)
	fix(&out, "haze_height", &a.haze_height, 20, 5_000)
	fix(&out, "haze_base", &a.haze_base, -500, 10_000)
	x := &e.exposure
	fix(&out, "ev", &x.ev, -10, 22)
	fix(&out, "white", &x.white, 2000, 15_000)
	fix(&out, "compensation", &x.compensation, -10, 10)
	fix(&out, "low", &x.low, -10, 22)
	fix(&out, "high", &x.high, x.low, 22)
	fix(&out, "iso", &x.iso, 1, 1_000_000)
	fix(&out, "shutter", &x.shutter, 1e-6, 60)
	fix(&out, "brighten", &x.brighten, 0.01, 100)
	fix(&out, "darken", &x.darken, 0.01, 100)
	fix(&out, "mood", &x.mood, 0, 1)
	fix(&out, "shadow_distance", &e.shadow_distance, 200, 60_000)
	w := &e.weather
	fix(&out, "wind_from", &w.wind_from, 0, 360)
	fix(&out, "transition", &w.transition, 0, 3600)
	fix(&out, "warmer", &w.warmer, -40, 40)
	fix(&out, "wetter", &w.wetter, -1, 1)
	fix(&out, "cloud_base", &w.cloud_base, 300, 6000)
	fix(&out, "cloud_thickness", &w.cloud_thickness, 200, 4000)
	fix(&out, "cloud_density", &w.cloud_density, 0.002, 0.3)
	k := &w.chosen
	fix(&out, "temperature", &k.temperature, -60, 60)
	fix(&out, "humidity", &k.humidity, 0, 1)
	fix(&out, "pressure", &k.pressure, 870, 1085)
	for v, i in ([]^f64{&k.cover, &k.kind, &k.high, &k.storm, &k.fog, &k.dust}) {
		names := [?]string{"cover", "kind", "high", "storm", "fog", "dust"}
		fix(&out, names[i], v, 0, 1)
	}
	fix(&out, "rain", &k.rain, 0, 100)
	fix(&out, "wind", &k.wind, 0, 60)
	fix(&out, "wet", &w.wet, 0, 1)
	fix(&out, "snow", &w.snow, 0, 3)
	return out[:]
}

month_days :: proc "contextless" (year, month: int) -> int {
	switch month {
	case 4, 6, 9, 11: return 30
	case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
	}
	return 31
}

// Moves the clock on by `seconds` of real time, across midnight and the year's end.
advance :: proc "contextless" (c: ^Clock, seconds: f64) {
	c.hours += seconds * c.speed / 3600
	for c.hours >= 24 {
		c.hours -= 24
		c.day += 1
		if c.day > month_days(c.year, c.month) {
			c.day = 1
			c.month += 1
			if c.month > 12 do c.month, c.year = 1, c.year + 1
		}
	}
	for c.hours < 0 {
		c.hours += 24
		c.day -= 1
		if c.day < 1 {
			c.month -= 1
			if c.month < 1 do c.month, c.year = 12, c.year - 1
			c.day = month_days(c.year, c.month)
		}
	}
}

// The sun as the renderer needs it.
Sun_State :: struct {
	direction:      [3]f64, // in the axes of the world
	illuminance:    [3]f64, // lux above the air, for red, green and blue
	angular_radius: f64,    // radians
}

// `anchor` is the spot of the world, from the planet's centre, that lies at the
// latitude and longitude of the environment. The rest of the planet follows from
// it, so the sun sets somewhere else while it rises here.
sun_state :: proc "contextless" (e: ^Environment, anchor: [3]f64) -> (s: Sun_State) {
	c := e.clock
	solar := solar_position(julian_day(c.year, c.month, c.day, c.hours - c.utc_offset))

	east, north, up := local_axes(place_direction(e.latitude, e.longitude))
	local := [3]f64{linalg.dot(solar.direction, east), linalg.dot(solar.direction, north), linalg.dot(solar.direction, up)}
	elevation := math.to_degrees(math.asin(clamp(local.z, -1, 1)))
	sine, cosine := math.sincos(math.to_radians(elevation + refraction(elevation)))
	if flat := math.sqrt(local.x * local.x + local.y * local.y); flat > 1e-9 {
		local = {local.x / flat * cosine, local.y / flat * cosine, sine}
	}
	east, north, up = local_axes(anchor)
	s.direction = linalg.normalize(east * local.x + north * local.y + up * local.z)
	s.illuminance = black_body_color(e.sun.temperature) * (e.sun.illuminance / (solar.distance * solar.distance))
	s.angular_radius = math.to_radians(e.sun.angular_diameter / 2 / solar.distance)
	return
}

// Linear Rec. 709 colour with luminance 1 of a glowing body. Integrates Planck's law
// against the CIE 1931 observer, in the analytic form of Wyman, Sloan and Shirley 2013.
black_body_color :: proc "contextless" (kelvin: f64) -> [3]f64 {
	lobe :: proc "contextless" (x, mean, below, above: f64) -> f64 {
		t := (x - mean) * (x < mean ? below : above)
		return math.exp(-0.5 * t * t)
	}
	xyz: [3]f64
	for nm := 380.0; nm <= 780; nm += 5 {
		m := nm * 1e-9
		power := 1 / (m * m * m * m * m * (math.exp(0.01438776877 / (m * kelvin)) - 1))
		xyz.x += power * (1.056 * lobe(nm, 599.8, 0.0264, 0.0323) + 0.362 * lobe(nm, 442.0, 0.0624, 0.0374) - 0.065 * lobe(nm, 501.1, 0.0490, 0.0382))
		xyz.y += power * (0.821 * lobe(nm, 568.8, 0.0213, 0.0247) + 0.286 * lobe(nm, 530.9, 0.0613, 0.0322))
		xyz.z += power * (1.217 * lobe(nm, 437.0, 0.0845, 0.0278) + 0.681 * lobe(nm, 459.0, 0.0385, 0.0725))
	}
	xyz /= xyz.y
	return {
		max(0,  3.2404542 * xyz.x - 1.5371385 * xyz.y - 0.4985314 * xyz.z),
		max(0, -0.9692660 * xyz.x + 1.8760108 * xyz.y + 0.0415560 * xyz.z),
		max(0,  0.0556434 * xyz.x - 0.2040259 * xyz.y + 1.0572252 * xyz.z),
	}
}

// Reads a file over `e`, so what the file leaves out keeps its value. `problem` is
// empty on success and lives in the temporary allocator.
load :: proc(path: string, e: ^Environment) -> (problem: string) {
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return fmt.tprintf("cannot read %s (%v)", path, err)
	read := e^
	if wrong := json.unmarshal(text, &read, allocator = context.temp_allocator); wrong != nil do return fmt.tprintf("%s: %v", path, wrong)
	if changed := validate(&read); len(changed) > 0 do return fmt.tprintf("%s: %s", path, changed[0])
	e^ = read
	return ""
}

save :: proc(path: string, e: Environment) -> (problem: string) {
	text, wrong := json.marshal(e, {pretty = true, use_enum_names = true}, context.temp_allocator)
	if wrong != nil do return fmt.tprintf("cannot write %s (%v)", path, wrong)
	if err := os.write_entire_file(path, text); err != nil do return fmt.tprintf("cannot write %s (%v)", path, err)
	return ""
}
