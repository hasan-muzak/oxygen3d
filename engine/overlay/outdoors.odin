package overlay

import "../environment"
import "../render"
import "core:fmt"
import "core:math"
import "core:os"
import mu "vendor:microui"

// Settings of the sun, the air, the exposure and the shadows, changed while the
// picture shows the result.
Outdoors_Panel :: struct {
	visible: bool,
	path:    string, // file for the save and load buttons
	message: string,
	quality: render.Quality, // picked here; the caller applies it
}

@(private)
Scale :: enum {
	Even,
	Powers, // the slider moves through powers of ten
}

@(private)
slide :: proc(ui: ^mu.Context, label: string, value: ^f64, low, high: f64, unit := "", scale := Scale.Even, factor := 1.0, format := "%.2f") -> (changed: bool) {
	mu.push_id(ui, label)
	defer mu.pop_id(ui)
	mu.layout_row(ui, {150, -120, -1})
	mu.label(ui, label)
	x := f32(value^ * factor)
	// The value stands beside the slider with its unit, so the slider's own number is hidden.
	shown := ui.style.colors[.TEXT]
	ui.style.colors[.TEXT].a = 0
	switch scale {
	case .Even:
		if .CHANGE in mu.slider(ui, &x, f32(low), f32(high)) do changed = true
		if changed do value^ = f64(x) / factor
	case .Powers:
		p := f32(math.log10(max(value^ * factor, low * 0.1)))
		if .CHANGE in mu.slider(ui, &p, f32(math.log10(low)), f32(math.log10(high))) {
			changed = true
			value^ = math.pow(10, f64(p)) / factor
		}
	}
	ui.style.colors[.TEXT] = shown
	mu.label(ui, fmt.tprintf(fmt.tprintf("%s %%s", format), value^ * factor, unit))
	return
}

@(private)
choose_one :: proc(ui: ^mu.Context, label: string, value: ^$T) {
	mu.push_id(ui, label)
	defer mu.pop_id(ui)
	mu.layout_row(ui, {150, 24, 130, 24})
	mu.label(ui, label)
	count := len(T)
	if .SUBMIT in mu.button(ui, "<") do value^ = T((int(value^) + count - 1) % count)
	mu.label(ui, fmt.tprintf("%v", value^))
	if .SUBMIT in mu.button(ui, ">") do value^ = T((int(value^) + 1) % count)
}

outdoors_panel :: proc(o: ^Overlay, p: ^Outdoors_Panel, r: ^render.Renderer) {
	ui := &o.ui
	if !mu.begin_window(ui, "Outdoors   F5 hide", {620, 10, 460, 680}, {.NO_CLOSE}) do return
	defer mu.end_window(ui)
	e := &r.env
	p.quality = r.settings.quality

	mu.layout_row(ui, {90, 90, 90, -1})
	if .SUBMIT in mu.button(ui, "Save") {
		if dir := os.dir(p.path); dir != "" do _ = os.make_directory(dir)
		problem := environment.save(p.path, e^)
		p.message = problem == "" ? "saved" : "could not save"
	}
	if .SUBMIT in mu.button(ui, "Load") {
		problem := environment.load(p.path, e)
		p.message = problem == "" ? "loaded" : "could not load"
	}
	if .SUBMIT in mu.button(ui, "Defaults") {
		clock, latitude, longitude := e.clock, e.latitude, e.longitude
		e^ = environment.DEFAULT
		e.clock, e.latitude, e.longitude = clock, latitude, longitude
	}
	mu.label(ui, p.message)

	if .ACTIVE in mu.header(ui, "Time and place", {.EXPANDED}) {
		c := &e.clock
		minutes := int(c.hours * 60)
		elevation, azimuth := environment.elevation_azimuth(r.sun.direction, r.anchor)
		mu.layout_row(ui, {-1})
		mu.label(ui, fmt.tprintf("%04d-%02d-%02d  %02d:%02d   sun %.1f deg high, %.0f deg from north", c.year, c.month, c.day, minutes / 60, minutes % 60, elevation, azimuth))
		slide(ui, "Time of day", &c.hours, 0, 23.99, "h")
		// The day of the year, as one slider through the seasons.
		day := f64(c.day)
		for m in 1 ..< c.month do day += f64(environment.month_days(c.year, m))
		if slide(ui, "Day of the year", &day, 1, 365, format = "%.0f") {
			left := max(1, int(day))
			c.month = 1
			for c.month < 12 && left > environment.month_days(c.year, c.month) {
				left -= environment.month_days(c.year, c.month)
				c.month += 1
			}
			c.day = left
		}
		slide(ui, "Speed of time", &c.speed, 0, 7200, "x", format = "%.0f")
		slide(ui, "Hours from UTC", &c.utc_offset, -12, 14, "h", format = "%.1f")
		slide(ui, "Latitude", &e.latitude, -90, 90, "deg")
		slide(ui, "Longitude", &e.longitude, -180, 180, "deg")
	}
	if .ACTIVE in mu.header(ui, "Sun", {.EXPANDED}) {
		slide(ui, "Illuminance", &e.sun.illuminance, 1000, 1_000_000, "lux", .Powers, format = "%.0f")
		slide(ui, "Angular diameter", &e.sun.angular_diameter, 0.05, 5, "deg", .Powers, format = "%.3f")
		slide(ui, "Temperature", &e.sun.temperature, 1700, 12_000, "K", format = "%.0f")
	}
	if .ACTIVE in mu.header(ui, "Air") {
		a := &e.atmosphere
		// One slider for the amount, which keeps the balance of the colours.
		amount := a.rayleigh.g
		if slide(ui, "Rayleigh scattering", &amount, 0.1, 1000, "1/Mm", .Powers, 1e6) do a.rayleigh *= amount / max(a.rayleigh.g, 1e-12)
		slide(ui, "Rayleigh height", &a.rayleigh_height, 1000, 30_000, "m", format = "%.0f")
		slide(ui, "Mie scattering", &a.mie, 0.1, 1000, "1/Mm", .Powers, 1e6)
		slide(ui, "Mie absorption", &a.mie_absorption, 0.01, 1000, "1/Mm", .Powers, 1e6)
		slide(ui, "Mie height", &a.mie_height, 100, 10_000, "m", format = "%.0f")
		slide(ui, "Mie anisotropy", &a.mie_anisotropy, 0, 0.95)
		amount = a.ozone.g
		if slide(ui, "Ozone absorption", &amount, 0.01, 100, "1/Mm", .Powers, 1e6) do a.ozone *= amount / max(a.ozone.g, 1e-12)
		albedo := a.ground_albedo.g
		if slide(ui, "Ground albedo", &albedo, 0.01, 0.95) {
			scale := albedo / max(a.ground_albedo.g, 1e-6)
			for &x in a.ground_albedo do x = min(x * scale, 0.95)
		}
		slide(ui, "Planet radius", &a.planet_radius, 500_000, 20_000_000, "m", .Powers, format = "%.0f")
		slide(ui, "Height of the air", &a.height, 20_000, 300_000, "m", format = "%.0f")
		slide(ui, "Mist", &a.haze, 1, 5000, "1/Mm", .Powers, 1e6)
		slide(ui, "Mist height", &a.haze_height, 20, 1000, "m", format = "%.0f")
		slide(ui, "Mist base", &a.haze_base, 0, 3000, "m", format = "%.0f")
	}
	if .ACTIVE in mu.header(ui, "Exposure", {.EXPANDED}) {
		x := &e.exposure
		state := render.exposure_state(r)
		mu.layout_row(ui, {-1})
		mu.label(ui, fmt.tprintf("EV %.1f, metered %.3g cd/m2", state.ev, state.metered))
		choose_one(ui, "Metering", &x.metering)
		if x.metering == .Manual do slide(ui, "EV (ISO 100)", &x.ev, -6, 18)
		slide(ui, "Compensation", &x.compensation, -4, 4, "stops")
		slide(ui, "White", &x.white, 2500, 12_000, "K", format = "%.0f")
		if x.metering == .Automatic {
			slide(ui, "Lowest EV", &x.low, -10, 18)
			slide(ui, "Highest EV", &x.high, -10, 18)
			slide(ui, "Dim dusk", &x.mood, 0, 1)
		}
	}
	if .ACTIVE in mu.header(ui, "Quality and shadows", {.EXPANDED}) {
		choose_one(ui, "Quality", &p.quality)
		slide(ui, "Shadow distance", &e.shadow_distance, 200, 60_000, "m", .Powers, format = "%.0f")
	}
	if .ACTIVE in mu.header(ui, "Look inside", {.EXPANDED}) {
		choose_one(ui, "Show", &r.debug)
		if r.debug == .Shadow_Map {
			mu.layout_row(ui, {150, 90, 90})
			mu.label(ui, fmt.tprintf("map %d", r.debug_layer))
			if .SUBMIT in mu.button(ui, "finer") do r.debug_layer = max(0, r.debug_layer - 1)
			if .SUBMIT in mu.button(ui, "coarser") do r.debug_layer = min(7, r.debug_layer + 1)
		}
	}
	environment.validate(e)
}
