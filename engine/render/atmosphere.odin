package render

import "../environment"
import "../gpu"
import "core:math"

// The air, as tables. What depends on the air alone is computed when a parameter
// changes and then kept; the view of the sky follows the sun and the camera's height.

// Must match Atmosphere in shaders/atmosphere.slang.
Atmosphere_Constants :: struct {
	rayleigh: [4]f32,
	mie:      [4]f32,
	haze:     [4]f32,
	ozone:    [4]f32,
	shape:    [4]f32,
	albedo:   [4]f32,
	parts:    [4]f32,
}

// Must match Table_View in shaders/atmosphere_tables.slang.
Table_View :: struct {
	height, mu_s: f32,
	steps, unused: f32,
}

@(private)
Atmosphere :: struct {
	transmittance, multiple, irradiance: gpu.Texture,
	sky_view:   gpu.Texture,
	light:      gpu.Texture, // the volume of air in front of the camera
	through:    gpu.Texture,
	gen_transmittance, gen_multiple, gen_irradiance, gen_sky_view: gpu.Compute_Pipeline,
	fill:       [2]gpu.Compute_Pipeline, // without and with shadows in the air
	quality:    Quality_Settings,

	// What the tables were made for.
	table_key:  Atmosphere_Constants,
	view_key:   Table_View,
	view_parts: [4]f32,
	version:    int, // counts changes of the tables that depend on the air alone
}

// Farther out than this the tables lose their point and every pixel is marched.
@(private)
SPACE_HEIGHT :: 60_000.0

@(private)
atmosphere_init :: proc(a: ^Atmosphere, q: Quality_Settings, weather: bool) -> bool {
	a.quality = q
	table :: proc(label: string, size: [2]int) -> gpu.Texture {
		return gpu.create_texture({label = label, width = size.x, height = size.y, format = .RGBA16F, usage = {.Sampled, .Storage}})
	}
	a.transmittance = table("atmosphere tables", q.transmittance)
	a.multiple = table("atmosphere tables", {q.multiple, q.multiple})
	a.irradiance = table("atmosphere tables", q.irradiance)
	a.sky_view = table("atmosphere tables", q.sky_view)
	for t in ([]^gpu.Texture{&a.light, &a.through}) do t^ = gpu.create_texture({
		label = "air volume", width = q.air.x, height = q.air.y, depth = q.air.z, format = .RGBA16F, usage = {.Sampled, .Storage},
	})
	a.gen_transmittance = gpu.create_compute_pipeline("atmosphere_tables", "gen_transmittance", {8, 8, 1}) or_return
	a.gen_multiple = gpu.create_compute_pipeline("atmosphere_tables", "gen_multiple", {8, 8, 1}) or_return
	a.gen_irradiance = gpu.create_compute_pipeline("atmosphere_tables", "gen_irradiance", {8, 8, 1}) or_return
	a.gen_sky_view = gpu.create_compute_pipeline("atmosphere_tables", "gen_sky_view", {8, 8, 1}) or_return
	a.fill[0] = gpu.create_compute_pipeline(weather ? "air_volume_weather" : "air_volume", "fill", {8, 8, 1}) or_return
	if q.shafts do a.fill[1] = gpu.create_compute_pipeline(weather ? "air_volume_shafts_weather" : "air_volume_shafts", "fill", {8, 8, 1}) or_return
	return true
}

@(private)
atmosphere_destroy :: proc(a: ^Atmosphere) {
	for t in ([]^gpu.Texture{&a.transmittance, &a.multiple, &a.irradiance, &a.sky_view, &a.light, &a.through}) do gpu.destroy_texture(t)
	for p in ([]^gpu.Compute_Pipeline{&a.gen_transmittance, &a.gen_multiple, &a.gen_irradiance, &a.gen_sky_view, &a.fill[0], &a.fill[1]}) do gpu.destroy_compute_pipeline(p)
	a^ = {}
}

// `parts` is the share shown of Rayleigh, Mie and multiple scattering, for debug views.
atmosphere_constants :: proc(e: ^environment.Atmosphere, angular_radius: f64, parts: [3]f32) -> Atmosphere_Constants {
	rgb :: proc(v: [3]f64, w: f64) -> [4]f32 { return vec4(v, w) }
	return {
		rayleigh = rgb(e.rayleigh, 1 / e.rayleigh_height),
		mie      = {f32(e.mie), f32(e.mie + e.mie_absorption), f32(1 / e.mie_height), f32(e.mie_anisotropy)},
		// Mist is drops of water, which hardly absorb.
		haze     = {f32(e.haze), f32(e.haze * 1.02), f32(1 / e.haze_height), f32(e.haze_base)},
		ozone    = rgb(e.ozone, e.ozone_altitude),
		shape    = {f32(e.planet_radius), f32(e.height), f32(1 / e.ozone_width), f32(angular_radius)},
		albedo   = rgb(e.ground_albedo, 0),
		parts    = {parts.x, parts.y, parts.z, 0},
	}
}

@(private)
groups :: proc(size: int) -> int {
	return (size + 7) / 8
}

// Brings the tables up to date. `height` is that of the camera and `mu_s` the cosine
// of the sun to the zenith there.
@(private)
atmosphere_update :: proc(a: ^Atmosphere, constants: Atmosphere_Constants, height, mu_s: f64, sampler: gpu.Sampler) {
	fill :: proc(a: ^Atmosphere, p: gpu.Compute_Pipeline, constants: ^Atmosphere_Constants, view: ^Table_View, out, multiple: gpu.Texture, sampler: gpu.Sampler) {
		gpu.dispatch(p, {{gpu.upload(constants), gpu.upload(view)}, {a.transmittance, multiple, out}, {sampler}},
			{groups(out.desc.width), groups(out.desc.height), 1})
	}
	whole := constants
	whole.parts = {1, 1, 1, 0}
	// The distance to the sun changes its width a little all the time, which no table shows.
	if abs(whole.shape.w - a.table_key.shape.w) < 0.01 * whole.shape.w do whole.shape.w = a.table_key.shape.w
	view := Table_View{height = f32(clamp(height, 0, SPACE_HEIGHT)), mu_s = f32(mu_s), steps = f32(a.quality.sky_steps)}
	if whole != a.table_key {
		a.table_key = whole
		a.version += 1
		gpu.begin_compute("atmosphere tables")
		fill(a, a.gen_transmittance, &whole, &view, a.transmittance, a.irradiance, sampler)
		fill(a, a.gen_multiple, &whole, &view, a.multiple, a.irradiance, sampler)
		fill(a, a.gen_irradiance, &whole, &view, a.irradiance, a.multiple, sampler)
		gpu.end_compute()
		a.view_key = {}
	}
	// Steps this small cannot be told apart: a thirtieth of the sun's width, a 500th of the height.
	old := a.view_key
	same := old.steps == view.steps && abs(old.mu_s - view.mu_s) < 3e-4 * max(math.sqrt(1 - view.mu_s * view.mu_s), 0.02) &&
	        abs(old.height - view.height) < max(1, view.height * 0.002) && a.view_parts == constants.parts
	if same do return
	constants := constants
	a.view_key, a.view_parts = view, constants.parts
	gpu.begin_compute("sky view")
	fill(a, a.gen_sky_view, &constants, &view, a.sky_view, a.multiple, sampler)
	gpu.end_compute()
}

// Fills the volume of air between the camera and `frame.air.x` metres.
@(private)
air_update :: proc(a: ^Atmosphere, r: ^Renderer, frame, constants, shadows: gpu.Buffer_Slice, maps: gpu.Texture) {
	shafts := a.quality.shafts && maps.native != nil
	gpu.begin_compute("air")
	size := [3]int{groups(a.light.desc.width), groups(a.light.desc.height), 1}
	buffers: [dynamic; 4]gpu.Buffer_Slice
	textures: [dynamic; 6]gpu.Texture
	append(&buffers, frame, constants)
	append(&textures, a.transmittance, a.multiple, a.light, a.through)
	if shafts {
		append(&buffers, shadows)
		append(&textures, maps)
	}
	if r.settings.weather {
		append(&buffers, r.weather.constants)
		append(&textures, r.clouds.depths)
	}
	samplers := [2]gpu.Sampler{r.sampler, r.tiling}
	gpu.dispatch(a.fill[int(shafts)], {buffers[:], textures[:], samplers[:r.settings.weather ? 2 : 1]}, size)
	gpu.end_compute()
}
