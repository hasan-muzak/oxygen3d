package render

import "../environment"
import "../gpu"
import "../profile"
import "core:math"
import "core:math/linalg"

// The weather around the camera on the GPU. Everything that depends on it, from clouds to
// puddles, reads the same map and the same constants, so all of it agrees within a frame.
//
// The CPU evaluates the weather on a coarse grid, one row per frame. A finished grid
// fades in while the next one is made. The GPU then adds finer variation.

@(private)
FIELD :: 64 // cells across
@(private)
GROUND_CELLS :: 16 // the ground needs the weather of days, so it has fewer
@(private)
MAP_SIZE :: 256
@(private)
MAP_LAYERS :: 4
@(private)
LEAST_HALF :: 160_000.0 // metres from the middle of the map to its edge

// Must match the layers in shaders/weather_common.slang.
@(private)
Field_Cell :: [MAP_LAYERS][4]f32

@(private)
Field :: struct {
	cells:  [FIELD * FIELD]Field_Cell,
	center: [2]f64, // on the plane, metres
	half:   f64,
}

// Must match Weather in shaders/weather_common.slang.
Weather_Constants :: struct {
	east, north, up:         [4]f32,
	center:                  [4]f32,
	layer, high:             [4]f32,
	shape, wide, detail, large: [4]f32,
	streaks, along:          [4]f32,
	levels:                  [LIGHT_LEVELS][4]f32,
	drift:                   [4]f32,
	mist, ground, fog, flash: [4]f32,
	steps:                   [4]f32,
}

@(private)
Weather_Field :: struct {
	live:     environment.Live,
	globe:    environment.Globe,
	plane:    [3][3]f64, // east, north and up; the map lies on it
	fields:   ^[3]Field,
	old, new, next: int,
	row:      int,       // of `next`, to be made in this frame
	moment:   environment.Moment, // that `next` is made for
	ready:    bool,
	jumped:   bool,      // nothing kept from the last frame is right any more
	center:   [2]f64,    // of what shows now
	half:     f64,
	spread:   f64,       // of the light volumes, times their usual width
	tallest:  f64,       // of the clouds in reach, times the usual thickness
	here:     environment.Conditions, // at the camera
	here_wind: [2]f64,
	wind:     [3]f64,    // the same as a direction in the world
	drift:    [3]f64,    // how far the clouds have moved
	drift_step: [3]f64,  // since the last frame
	map_:     gpu.Texture,
	fill:     gpu.Compute_Pipeline,
	constants: gpu.Buffer_Slice, // of this frame
	foggy:    bool,      // somewhere on the map
	wet:      f64,       // of the ground at the camera, 0 to 1
	snow:     f64,       // that lies there, metres
	white:    f64,       // how much snow covers the land at the camera, 0 to 1
	no_history: gpu.Buffer_Slice, // the same, but nothing from earlier frames may be used
}

@(private)
weather_init :: proc(w: ^Weather_Field) -> bool {
	w.fields = new([3]Field)
	w.old, w.new, w.next = 0, 1, 2
	w.map_ = gpu.create_texture({label = "weather map", width = MAP_SIZE, height = MAP_SIZE, layers = MAP_LAYERS, format = .RGBA16F, usage = {.Sampled, .Storage}})
	w.fill = gpu.create_compute_pipeline("weather_map", "fill", {8, 8, 1}) or_return
	return true
}

@(private)
weather_destroy :: proc(w: ^Weather_Field) {
	if w.fields != nil do free(w.fields)
	gpu.destroy_texture(&w.map_)
	gpu.destroy_compute_pipeline(&w.fill)
	w^ = {}
}

// Times the usual thickness that clouds of a kind grow. The same as in the shader.
cloud_height :: proc "contextless" (kind: f64) -> f64 {
	return 0.25 * math.pow(16, kind)
}

// Direction from the planet's centre to a point of the plane.
@(private)
on_sphere :: proc "contextless" (plane: ^[3][3]f64, at: [2]f64) -> [3]f64 {
	q := at / EARTH_RADIUS
	return linalg.normalize(plane.x * q.x + plane.y * q.y + plane.z * math.sqrt(max(1 - q.x * q.x - q.y * q.y, 0.01)))
}

@(private)
fill_row :: proc(w: ^Weather_Field, e: ^environment.Environment, f: ^Field, row: int) {
	ground: [2][GROUND_CELLS + 1]environment.Ground_State
	place :: proc(w: ^Weather_Field, f: ^Field, x, y: f64) -> [3]f64 {
		return environment.to_place(&w.globe, on_sphere(&w.plane, f.center + ([2]f64{x, y} * 2 - 1) * f.half))
	}
	gy := (f64(row) + 0.5) / FIELD * GROUND_CELLS
	for &line, k in ground do for &g, x in line {
		g = environment.live_ground(&w.live, e, place(w, f, f64(x) / GROUND_CELLS, (math.floor(gy) + f64(k)) / GROUND_CELLS))
	}
	ty := f32(gy - math.floor(gy))
	for x in 0 ..< FIELD {
		at := place(w, f, (f64(x) + 0.5) / FIELD, (f64(row) + 0.5) / FIELD)
		c, wind := environment.live_weather(&w.live, e, at, &w.moment)
		// From the east and north there to those of the plane; they part ways near the poles.
		if f.half > LEAST_HALF || abs(w.plane.z.z) > 0.9 {
			east, north, _ := environment.local_axes(at)
			v := environment.to_world(&w.globe, east * wind.x + north * wind.y)
			wind = {linalg.dot(v, w.plane.x), linalg.dot(v, w.plane.y)}
		}
		gx := (f64(x) + 0.5) / FIELD * GROUND_CELLS
		i := int(gx)
		tx := f32(gx) - f32(i)
		pack :: proc(g: ^environment.Ground_State) -> [2][4]f32 {
			return {{f32(g.wet), 0, 0, 0}, {f32(g.snow[0]), f32(g.snow[1]), f32(g.snow[2]), f32(g.snow[3])}}
		}
		low := pack(&ground[0][i]) * (1 - tx) + pack(&ground[0][i + 1]) * tx
		high := pack(&ground[1][i]) * (1 - tx) + pack(&ground[1][i + 1]) * tx
		g := low * (1 - ty) + high * ty
		f.cells[row * FIELD + x] = {
			{f32(c.cover), f32(c.kind), f32(c.high), f32(c.rain)},
			{f32(c.fog), f32(c.dust), g[0].x, f32(c.storm)},
			g[1],
			{f32(wind.x), f32(wind.y), f32(c.temperature), f32(c.humidity)},
		}
	}
}

@(private)
wrapped :: proc(p: [3]f64, tile: f64) -> [4]f32 {
	return vec4({wrap(p.x, tile), wrap(p.y, tile), wrap(p.z, tile)} / tile, 1 / tile)
}

// Tiles of the noise, in metres.
@(private)
SHAPE_TILE :: 7600.0
@(private)
WIDE_TILE :: 23_700.0
@(private)
DETAIL_TILE :: 1130.0
@(private)
LARGE_TILE :: 61_000.0
@(private)
STREAK_TILE :: 23_000.0
@(private)
MIST_TILE :: 460.0
@(private)
GROUND_TILE :: 64.0

@(private)
weather_update :: proc(w: ^Weather_Field, r: ^Renderer, camera: [3]f64, dt: f64) {
	profile.zone("weather")
	e := &r.env
	before := w.live
	environment.live_advance(&w.live, e, dt)
	// Weather that changes at once, instead of coming over gradually.
	cut := before.started && e.weather.transition <= 0 && (w.live.chosen != before.chosen || w.live.share != before.share)
	w.globe = environment.globe(e, r.anchor)
	now := environment.moment(e)

	// Cover everything that can be seen: clouds stand higher than the horizon.
	up := linalg.normalize(camera)
	altitude := max(linalg.length(camera) - EARTH_RADIUS, 0)
	wanted := EARTH_RADIUS * math.sqrt(altitude * (2 * EARTH_RADIUS + altitude)) / (EARTH_RADIUS + altitude) + 90_000
	half := LEAST_HALF
	for half < wanted && half < EARTH_RADIUS do half *= 2
	half = min(half, EARTH_RADIUS * 0.99)

	turned := w.plane.z == {} || linalg.length(up - w.plane.z) * EARTH_RADIUS > max(200_000, half)
	drift := environment.cloud_drift(&w.live, e, &now)
	moved := w.globe.world.x * drift.x + w.globe.world.y * drift.y
	w.drift_step = moved - w.drift
	w.drift = moved
	// A jump in time puts other clouds everywhere.
	w.jumped = !w.ready || turned || cut || linalg.length(w.drift_step) > 2000
	if w.jumped do w.drift_step = 0

	at := [2]f64{linalg.dot(camera, w.plane.x), linalg.dot(camera, w.plane.y)}
	if w.jumped || max(abs(at.x - w.center.x), abs(at.y - w.center.y)) > w.half * 0.5 {
		// Nothing to fade from: make the whole field at once.
		if turned {
			east, north, _ := environment.local_axes(environment.to_place(&w.globe, up))
			w.plane = {environment.to_world(&w.globe, east), environment.to_world(&w.globe, north), up}
			at = 0
		}
		w.moment = now
		f := &w.fields[w.new]
		cell := 2 * half / FIELD
		f.center, f.half = {math.round(at.x / cell) * cell, math.round(at.y / cell) * cell}, half
		for row in 0 ..< FIELD do fill_row(w, e, f, row)
		w.fields[w.old] = f^
		w.row = 0
		w.ready = true
	}
	f := &w.fields[w.next]
	if w.row == 0 {
		cell := 2 * half / FIELD
		f.center, f.half = {math.round(at.x / cell) * cell, math.round(at.y / cell) * cell}, half
		w.moment = now
	}
	fill_row(w, e, f, w.row)
	w.row += 1

	// What shows lies between the last two finished fields, on the grid of the newer one.
	old, new := &w.fields[w.old], &w.fields[w.new]
	w.center, w.half = new.center, new.half
	share := f32(w.row) / FIELD
	cells := make([]Field_Cell, FIELD * FIELD, context.temp_allocator)
	same := old.half == new.half
	cell := 2 * new.half / FIELD
	dx, dy := int(math.round((new.center.x - old.center.x) / cell)), int(math.round((new.center.y - old.center.y) / cell))
	tallest := 0.0
	thickest: f32
	for y in 0 ..< FIELD do for x in 0 ..< FIELD {
		i := y * FIELD + x
		cells[i] = new.cells[i]
		if same {
			was := &old.cells[clamp(y + dy, 0, FIELD - 1) * FIELD + clamp(x + dx, 0, FIELD - 1)]
			for &v, k in cells[i] do v = math.lerp(was[k], v, share)
		}
		thickest = max(thickest, cells[i][1].x, cells[i][1].y, cells[i][0].w)
		if cells[i][0].x > 0.02 do tallest = max(tallest, cloud_height(f64(cells[i][0].y)))
	}
	if w.row == FIELD {
		w.old, w.new, w.next = w.new, w.next, w.old
		w.row = 0
	}
	// In steps, because the light inside the clouds is stored relative to it.
	step := tallest <= 1 ? 1.0 : tallest <= 2 ? 2.0 : 4.0
	if step != w.tallest do w.jumped = true
	w.tallest = step
	// From high up, one sees farther and less of the detail.
	spread := math.pow(2, math.floor(math.log2(max(altitude / 10_000, 1))))
	if spread != w.spread do w.jumped = true
	w.spread = spread
	w.here, w.here_wind = environment.live_weather(&w.live, e, environment.to_place(&w.globe, up), &now)
	{
		east, north, _ := environment.local_axes(environment.to_place(&w.globe, up))
		w.wind = environment.to_world(&w.globe, east * w.here_wind.x + north * w.here_wind.y)
	}

	{
		g := (at - w.center) / w.half * 0.5 + 0.5
		cell := &cells[clamp(int(g.y * FIELD), 0, FIELD - 1) * FIELD + clamp(int(g.x * FIELD), 0, FIELD - 1)]
		snow := cell[2]
		k := clamp(altitude < 2000 ? altitude / 1000 : 2 + (altitude - 2000) / 2000, 0, 2.999)
		depth := math.lerp(f64(snow[int(k)]), f64(snow[int(k) + 1]), k - math.floor(k))
		w.wet, w.snow = f64(cell[1].z), depth
		w.white = clamp(depth / 0.08, 0, 1) * clamp(2 - altitude / 5000, 0, 1)
	}
	w.foggy = thickest > 0.02 && altitude < SPACE_HEIGHT

	s := &e.weather
	base, top := s.cloud_base, s.cloud_base + s.cloud_thickness * step
	still := camera - w.drift
	// Clouds change shape because their finer parts move differently from the large ones.
	rise := w.globe.world.z * wrap(now.seconds, 1e7) + w.globe.world.y * 0.5 * wrap(now.seconds, 1e7)
	along := w.globe.world.x
	streaked := (still - along * (linalg.dot(still, along) * 0.8))
	c := Weather_Constants {
		east    = vec4(w.plane.x, at.x - w.center.x),
		north   = vec4(w.plane.y, at.y - w.center.y),
		up      = vec4(w.plane.z, w.half),
		center  = {f32(w.center.x), f32(w.center.y), f32(linalg.dot(camera, w.plane.z) - EARTH_RADIUS), f32(EARTH_RADIUS)},
		layer   = {f32(base), f32(top), f32(s.cloud_thickness), f32(s.cloud_density)},
		// Ice clouds stay above the tallest thunderclouds.
		high    = {f32(max(8500, s.cloud_base + s.cloud_thickness * 4 + 300)), 900, 0.0016, 0},
		shape   = wrapped(still - rise * 0.9, SHAPE_TILE),
		wide    = wrapped((still - rise * 0.6).zxy, WIDE_TILE),
		detail  = wrapped(still - rise * 4, DETAIL_TILE),
		large   = wrapped(still, LARGE_TILE),
		streaks = wrapped(streaked, STREAK_TILE),
		along   = vec4(along, wrap(now.seconds, 3600)),
		drift   = vec4(w.drift_step, w.jumped ? 1 : 0),
		// Near the ground, the wind is slower.
		mist    = wrapped(camera - w.drift * 0.3 - rise * 0.2, MIST_TILE),
		ground  = wrapped(camera, GROUND_TILE),
		fog     = {w.foggy ? 1 : 0, FOG_REACH, f32(r.quality.fog.z), 0},
	}
	c.flash = lightning_update(&r.lightning, r, camera, now.seconds)
	drift_on_plane := [2]f64{linalg.dot(w.drift, w.plane.x), linalg.dot(w.drift, w.plane.y)}
	for &l, i in c.levels {
		size := LIGHT_WIDTHS[i] * spread
		q := (at - drift_on_plane) / size
		l = {f32(q.x - math.floor(q.x)), f32(q.y - math.floor(q.y)), f32(1 / size), f32(size)}
	}
	q := &r.quality
	if r.temporal.motion.native != nil && !r.temporal.restart do c.fog.w = own_filter(r.settings) ? 2 : 1
	c.steps = {f32(math.round(f64(q.cloud_steps) * r.work)), f32(q.cloud_near), f32(q.cloud_share), f32(q.light_slices)}
	w.constants = gpu.upload(&c)
	c.drift.w = 1
	w.no_history = gpu.upload(&c)

	gpu.begin_compute("weather map")
	gpu.dispatch(w.fill, {{w.constants, gpu.upload_slice(cells)}, {r.clouds.shape, w.map_}, {r.tiling}}, {MAP_SIZE / 8, MAP_SIZE / 8, 1})
	gpu.end_compute()
}

// The weather where the camera is, for whoever wants to show or hear it.
weather_here :: proc(r: ^Renderer) -> (c: environment.Conditions, wind: [2]f64) {
	return r.weather.here, r.weather.here_wind
}
