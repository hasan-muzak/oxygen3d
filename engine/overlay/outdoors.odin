package overlay

import "../environment"
import "../gpu"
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
	custom:  render.Quality_Settings, // the same, with Quality.Custom
	apply:   bool, // the custom numbers have changed
	started: bool,
	preset:  environment.Preset,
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
	// The limits are in the unit of the value, not in the one that is shown.
	least, most := low * factor, high * factor
	x := f32(value^ * factor)
	// The value stands beside the slider with its unit, so the slider's own number is hidden.
	shown := ui.style.colors[.TEXT]
	ui.style.colors[.TEXT].a = 0
	switch scale {
	case .Even:
		if .CHANGE in mu.slider(ui, &x, f32(least), f32(most)) do changed = true
		if changed do value^ = f64(x) / factor
	case .Powers:
		p := f32(math.log10(max(value^ * factor, least * 0.1)))
		if .CHANGE in mu.slider(ui, &p, f32(math.log10(least)), f32(math.log10(most))) {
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
	if !mu.begin_window(ui, OUTDOORS_TITLE, {620, 10, 460, 680}, {.NO_CLOSE}) do return
	defer mu.end_window(ui)
	e := &r.env
	p.quality = r.settings.quality
	if !p.started do p.started, p.custom = true, r.settings.custom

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
	if r.settings.weather && .ACTIVE in mu.header(ui, "Weather", {.EXPANDED}) do weather_section(ui, p, r)
	if .ACTIVE in mu.header(ui, "Exposure", {.EXPANDED}) {
		x := &e.exposure
		state := render.exposure_state(r)
		mu.layout_row(ui, {-1})
		mu.label(ui, fmt.tprintf("EV %.1f, metered %.3g cd/m2", state.ev, state.metered))
		choose_one(ui, "Metering", &x.metering)
		if x.metering == .Manual do slide(ui, "EV (ISO 100)", &x.ev, -6, 18)
		if x.metering == .Camera {
			slide(ui, "F-stop", &r.picture.f_stop, 0.7, 32, "", .Powers, format = "f/%.1f")
			slide(ui, "Shutter time", &x.shutter, 0.1, 1000, "ms", .Powers, 1000, "%.3f")
			slide(ui, "ISO", &x.iso, 25, 25_600, "", .Powers, format = "%.0f")
			mu.layout_row(ui, {-1})
			mu.label(ui, fmt.tprintf("EV %.1f at ISO 100", render.camera_ev(r.picture.f_stop, x.shutter, x.iso)))
		}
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
		slide(ui, "GPU budget (0: none)", &r.settings.frame_budget, 0, 33, "ms", format = "%.1f")
		if r.settings.frame_budget > 0 {
			mu.layout_row(ui, {-1})
			mu.label(ui, fmt.tprintf("%.1f ms, doing %.0f%% of what may vary", gpu.gpu_ms(), r.work * 100))
			lowest := f64(r.settings.lowest_scale)
			if slide(ui, "Lowest resolution (0: fixed)", &lowest, 0, 1, "%", factor = 100, format = "%.0f") do r.settings.lowest_scale = f32(lowest < 0.05 ? 0 : clamp(lowest, 0.35, 1))
			mu.layout_row(ui, {-1})
			mu.label(ui, fmt.tprintf("resolution %.0f%%, %d x %d", r.scale * 100, r.scene.desc.width, r.scene.desc.height))
		}
		if p.quality == .Custom do custom_quality(ui, p)
		slide(ui, "Shadow distance", &e.shadow_distance, 200, 60_000, "m", .Powers, format = "%.0f")
	}
	if .ACTIVE in mu.header(ui, "Look inside", {.EXPANDED}) {
		if r.settings.occlusion {
			slide(ui, "Near occlusion reaches", &r.near.reach, 0.2, 5, "m")
			slide(ui, "Near occlusion strength", &r.near.strength, 0, 2)
		}
		choose_one(ui, "Show", &r.debug)
		if r.debug == .Shadow_Map || r.debug == .Probes || r.debug == .Depth_Pyramid || r.debug == .Farthest_Depth {
			mu.layout_row(ui, {150, 90, 90})
			mu.label(ui, fmt.tprintf("%s %d", r.debug == .Probes ? "grid" : "map", r.debug_layer))
			if .SUBMIT in mu.button(ui, "finer") do r.debug_layer = max(0, r.debug_layer - 1)
			if .SUBMIT in mu.button(ui, "coarser") do r.debug_layer = min(7, r.debug_layer + 1)
		}
	}
	environment.validate(e)
}

@(private)
weather_section :: proc(ui: ^mu.Context, p: ^Outdoors_Panel, r: ^render.Renderer) {
	w := &r.env.weather
	here, wind := render.weather_here(r)
	mu.layout_row(ui, {-1})
	mu.label(ui, fmt.tprintf("Here: %.0f C, %.0f%% humid, %.0f hPa, wind %.1f m/s, rain %.1f mm/h", here.temperature, here.humidity * 100, here.pressure, math.sqrt(wind.x * wind.x + wind.y * wind.y), here.rain))
	choose_one(ui, "Weather", &w.mode)
	before := p.preset
	choose_one(ui, "Preset", &p.preset)
	if p.preset != before do w.mode, w.chosen = .Chosen, environment.PRESETS[p.preset]
	slide(ui, "Transition", &w.transition, 0, 120, "s", format = "%.0f")
	seed := f64(w.seed)
	if slide(ui, "Seed", &seed, 1, 100, format = "%.0f") do w.seed = int(seed + 0.5)
	if w.mode == .Natural {
		slide(ui, "Warmer", &w.warmer, -25, 25, "C", format = "%.0f")
		slide(ui, "Wetter", &w.wetter, -1, 1)
	} else {
		c := &w.chosen
		slide(ui, "Clouds", &c.cover, 0, 1)
		slide(ui, "Flat to towering", &c.kind, 0, 1)
		slide(ui, "Ice clouds", &c.high, 0, 1)
		slide(ui, "Rain or snow", &c.rain, 0, 50, "mm/h", format = "%.1f")
		slide(ui, "Storm", &c.storm, 0, 1)
		slide(ui, "Fog", &c.fog, 0, 1)
		slide(ui, "Dust", &c.dust, 0, 1)
		slide(ui, "Temperature", &c.temperature, -30, 45, "C", format = "%.1f")
		slide(ui, "Humidity", &c.humidity, 0, 1)
		slide(ui, "Wind", &c.wind, 0, 35, "m/s", format = "%.1f")
		slide(ui, "Wind from", &w.wind_from, 0, 360, "deg", format = "%.0f")
	}
	slide(ui, "Cloud base", &w.cloud_base, 300, 5000, "m", format = "%.0f")
	slide(ui, "Cloud thickness", &w.cloud_thickness, 300, 4000, "m", format = "%.0f")
	slide(ui, "Cloud density", &w.cloud_density, 0.003, 0.2, "1/m", .Powers, format = "%.3f")
	mu.layout_row(ui, {220, -1})
	mu.checkbox(ui, "Set the ground by hand", &w.fixed_ground)
	if .SUBMIT in mu.button(ui, "Lightning") {
		render.strike_lightning(r, r.camera.position + r.camera.forward * 2500)
	}
	if w.fixed_ground {
		slide(ui, "Wet", &w.wet, 0, 1)
		slide(ui, "Snow", &w.snow, 0, 0.5, "m")
	}
}

@(private)
custom_quality :: proc(ui: ^mu.Context, p: ^Outdoors_Panel) {
	whole :: proc(ui: ^mu.Context, label: string, v: ^int, low, high: f64) {
		x := f64(v^)
		if slide(ui, label, &x, low, high, format = "%.0f") do v^ = int(x + 0.5)
	}
	q := &p.custom
	whole(ui, "Cloud steps", &q.cloud_steps, 12, 192)
	whole(ui, "Cloud pixels (1/n)", &q.cloud_share, 1, 2)
	whole(ui, "Cloud light samples", &q.cloud_near, 0, 8)
	whole(ui, "Cloud light columns", &q.light_width, 32, 256)
	whole(ui, "Shadow map size", &q.shadow_size, 512, 4096)
	whole(ui, "Shadow maps", &q.cascades, 2, 8)
	whole(ui, "Shadow samples", &q.shadow_filter, 1, 48)
	whole(ui, "Probes per side", &q.probes, 16, 64)
	whole(ui, "Rays per probe", &q.probe_rays, 8, 192)
	whole(ui, "Fog columns", &q.fog.x, 32, 320)
	whole(ui, "Fog rows", &q.fog.y, 18, 180)
	whole(ui, "Fog slices", &q.fog.z, 16, 128)
	whole(ui, "Drops of rain", &q.drops, 0, 100_000)
	whole(ui, "Occlusion planes", &q.occlusion_planes, 1, 16)
	whole(ui, "Occlusion steps", &q.occlusion_steps, 1, 16)
	whole(ui, "Reflection steps", &q.mirror_steps, 0, 256)
	slide(ui, "Texture detail", &q.texture_detail, 0, 2)
	whole(ui, "Color table", &q.color_table, 16, 64)
	whole(ui, "Defocus rings", &q.defocus_rings, 2, 10)
	whole(ui, "Motion blur samples", &q.blur_samples, 3, 63)
	whole(ui, "Reflected sky size", &q.mirror, 16, 256)
	mu.layout_row(ui, {90, 90, 90, -1})
	path := "captures/quality.json"
	if .SUBMIT in mu.button(ui, "Apply") do p.apply = true
	if .SUBMIT in mu.button(ui, "Save") {
		_ = os.make_directory("captures")
		render.validate_quality(q)
		p.message = render.save_quality(path, q^) == "" ? "saved" : "could not save"
	}
	if .SUBMIT in mu.button(ui, "Load") {
		problem := render.load_quality(path, q)
		p.message = problem == "" ? "loaded" : "could not load"
		p.apply = problem == ""
	}
}
