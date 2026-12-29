package render

import "../gpu"
import "../planet"
import "../profile"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:slice"

// Seas, lakes and rivers. The ground's tiles also hold the level of the water,
// so the surface has the same levels of detail as the ground below it.

@(private)
WAVE_SIZE :: 256 // matches shaders/water_common.slang
@(private)
WAVE_CASCADES :: 3
// Widths of the wave textures in metres. No small multiple of each other, so
// the eye finds no repetition.
@(private)
WAVE_WIDTHS := [WAVE_CASCADES]f64{503, 89, 13}
@(private)
PATTERN :: 256.0

@(private)
Water :: struct {
	levels, flows:     gpu.Texture, // one layer per terrain tile
	waves, slopes:     gpu.Texture,
	spectrum, field:   gpu.Buffer,
	foam:              gpu.Buffer,
	sampler:           gpu.Sampler,
	turn, rows, columns, finish: gpu.Compute_Pipeline,
	pipeline:          gpu.Render_Pipeline,
	falls, spray:      gpu.Render_Pipeline,
	foam_map:          gpu.Texture, // foam, torn water, light on the bottom, clouds of spray
	rapids, fall_map:  gpu.Texture, // waves of fast water, water that falls
	fresh:             bool, // their smaller copies are still missing
	current:           [2]gpu.Texture, // see shaders/current.slang; the last step and the one before
	step:              gpu.Compute_Pipeline,
	stepped:           f64, // time of the last step
	cell:              [2]i64, // texel of the camera in that step
	flowing:           bool, // there was a step
	near:              [dynamic; MAX_FALLS]Fall_Constants, // falls to draw, the farthest first
	behind, depth:     gpu.Texture, // the scene without water, to look through and to mirror
	coarse:            gpu.Texture, // its nearest depth in squares of 8 x 8 pixels
	shrink:            gpu.Compute_Pipeline,
	east, north:       [3]f64, // axes of the wave textures
	constants:         Water_Constants,
	time:              f64, // of the last frame
}

// Must match Water in shaders/water_common.slang.
@(private)
Water_Constants :: struct {
	east:    [4]f32,
	north:   [4]f32,
	offset:  [WAVE_CASCADES][4]f32,
	pattern: [4]f32,
}

@(private)
water_init :: proc(w: ^Water, settings: Settings) -> bool {
	tiles :: proc(label: string, format: gpu.Format) -> gpu.Texture {
		return gpu.create_texture({
			label = label, width = planet.QUADS + 1, height = planet.QUADS + 1, layers = planet.TILE_COUNT,
			format = format, usage = {.Sampled, .Storage},
		})
	}
	w.levels = tiles("water levels", .RG32F)
	w.flows = tiles("water flow", .RGBA8)

	waves :: proc(label: string) -> gpu.Texture {
		return gpu.create_texture({
			label = label, width = WAVE_SIZE, height = WAVE_SIZE, layers = WAVE_CASCADES,
			format = .RGBA16F, usage = {.Sampled, .Storage}, mips = true,
		})
	}
	w.waves = waves("waves")
	w.slopes = waves("wave slopes")
	SAMPLES :: WAVE_SIZE * WAVE_SIZE * WAVE_CASCADES
	w.spectrum = gpu.create_buffer("wave spectrum", SAMPLES * size_of([4]f32), true)
	w.field = gpu.create_buffer("wave field", SAMPLES * size_of([4]f32) * 2, false)
	w.foam = gpu.create_buffer("wave foam", SAMPLES * size_of(f32), true)
	for &f in ([^]f32)(w.foam.mapped)[:SAMPLES] do f = 0
	heights := make_spectrum(([^][4]f32)(w.spectrum.mapped)[:SAMPLES], settings.wind)
	for &o, i in w.constants.offset do o = {0, 0, f32(WAVE_WIDTHS[i]), heights[i]}

	w.sampler = gpu.create_tiling_sampler()
	w.turn = gpu.create_compute_pipeline("waves", "turn", {8, 8, 1}) or_return
	w.rows = gpu.create_compute_pipeline("waves", "rows", {128, 1, 1}) or_return
	w.columns = gpu.create_compute_pipeline("waves", "columns", {128, 1, 1}) or_return
	w.finish = gpu.create_compute_pipeline("waves", "finish", {8, 8, 1}) or_return
	w.shrink = gpu.create_compute_pipeline("coarse_depth", "shrink", {8, 8, 1}) or_return
	w.foam_map = make_foam_map()
	w.rapids = make_rapids()
	w.fall_map = make_fall_map()
	// Only maps have rivers.
	rivers := settings.maps != nil && len(settings.maps.list) > 0
	for &t in w.current do t = gpu.create_texture({
		label = "current", width = rivers ? CURRENT_SIZE : 1, height = rivers ? CURRENT_SIZE : 1,
		format = .RGBA16F, usage = {.Sampled, .Storage}, mips = rivers,
	})
	if rivers do w.step = gpu.create_compute_pipeline("current", "step", {8, 8, 1}) or_return
	w.fresh = true
	desc := gpu.Render_Pipeline_Desc {
		shader      = fmt.tprintf("water_a%d_s%d", int(settings.atmosphere), int(settings.shadows)),
		vertex      = "vertex_main",
		fragment    = "fragment_main",
		color       = .RGBA16F,
		depth       = .D32F,
		depth_write = true,
	}
	w.pipeline = gpu.create_render_pipeline(desc) or_return
	desc.depth_write, desc.blend = false, .Alpha
	desc.vertex, desc.fragment = "fall_vertex", "fall_fragment"
	w.falls = gpu.create_render_pipeline(desc) or_return
	desc.vertex, desc.fragment = "spray_vertex", "spray_fragment"
	w.spray = gpu.create_render_pipeline(desc) or_return
	return true
}

@(private)
water_destroy :: proc(w: ^Water) {
	for t in ([?]^gpu.Texture{&w.levels, &w.flows, &w.waves, &w.slopes, &w.foam_map, &w.rapids, &w.fall_map, &w.current[0], &w.current[1], &w.behind, &w.depth, &w.coarse}) do gpu.destroy_texture(t)
	for b in ([?]^gpu.Buffer{&w.spectrum, &w.field, &w.foam}) do gpu.destroy_buffer(b)
	for p in ([?]^gpu.Compute_Pipeline{&w.turn, &w.rows, &w.columns, &w.finish, &w.shrink, &w.step}) do gpu.destroy_compute_pipeline(p)
	for p in ([?]^gpu.Render_Pipeline{&w.pipeline, &w.falls, &w.spray}) do gpu.destroy_render_pipeline(p)
	gpu.destroy_sampler(&w.sampler)
	w^ = {}
}

// Waves that wind of `speed` m/s raises over 200 km of water: the JONSWAP
// spectrum, spread around the wind. Each texture holds its own range of wave
// lengths. Returns the usual height of the waves in each, in metres.
make_spectrum :: proc(out: [][4]f32, speed: f64) -> (heights: [WAVE_CASCADES]f32) {
	G :: 9.81
	FETCH :: 200_000.0
	wind := max(speed, 0.5)
	peak := 22 * math.pow(G * G / (wind * FETCH), 1.0 / 3.0)

	jonswap :: proc(omega, peak: f64) -> f64 {
		sigma := omega <= peak ? 0.07 : 0.09
		bump := math.pow(3.3, math.exp(-math.pow((omega - peak) / (sigma * peak), 2) / 2))
		return math.exp(-1.25 * math.pow(peak / omega, 4)) * bump / math.pow(omega, 5)
	}
	// The spectrum gives the shape. The height grows with the way the wind has
	// blown, until the waves run as fast as the wind.
	area := 0.0
	for i in 1 ..= 4000 do area += jonswap(f64(i) * 0.004 * peak, peak) * 0.004 * peak
	usual := min(0.0016 * math.sqrt(G * FETCH) * wind / G, 0.24 * wind * wind / G)
	alpha := math.pow(usual / 4, 2) / area

	state := rand.create(1)
	context.random_generator = rand.default_random_generator(&state)
	N :: WAVE_SIZE
	raw := make([][2]f64, N * N)
	defer delete(raw)
	for width, c in WAVE_WIDTHS {
		// Where the next texture has at least five waves side by side, it takes over.
		low := c == 0 ? 0 : 5 * 2 * math.PI / width
		high := c == WAVE_CASCADES - 1 ? 1e30 : 5 * 2 * math.PI / WAVE_WIDTHS[c + 1]
		dk := 2 * math.PI / width
		energy := 0.0
		for y in 0 ..< N do for x in 0 ..< N {
			n := [2]f64{f64(x < N / 2 ? x : x - N), f64(y < N / 2 ? y : y - N)}
			k := linalg.length(n) * dk
			draw := [2]f64{rand.norm_float64(), rand.norm_float64()}
			raw[y * N + x] = 0
			if k <= low || k > high || k == 0 do continue
			omega := math.sqrt(G * k)
			s := alpha * jonswap(omega, peak)
			// Per unit of area in k, instead of frequency.
			s *= 0.5 * math.sqrt(G / k) / k
			// Long waves run with the wind, short ones spread out.
			ratio := omega / peak
			beta := ratio < 1.6 ? 2.28 * math.pow(max(ratio, 0.95), -0.65) : 1.2
			angle := math.atan2(n.y, n.x) - WIND_ANGLE
			angle -= 2 * math.PI * math.round(angle / (2 * math.PI))
			spread := beta / (2 * math.tanh(beta * math.PI)) / math.pow(math.cosh(beta * angle), 2)
			raw[y * N + x] = draw * math.sqrt(s * spread * dk * dk / 4) * math.exp(-math.pow(k * 0.008, 2))
			energy += 2 * linalg.dot(raw[y * N + x], raw[y * N + x])
		}
		heights[c] = f32(4 * math.sqrt(energy))
		for y in 0 ..< N do for x in 0 ..< N {
			a, b := raw[y * N + x], raw[(N - y) % N * N + (N - x) % N]
			out[(c * N + y) * N + x] = {f32(a.x), f32(a.y), f32(b.x), f32(-b.y)}
		}
	}
	// Few of the longest waves fit in the texture, so chance would decide.
	correct := f32(usual) / linalg.length(heights)
	for &v in out do v *= correct
	heights *= correct
	return
}

// Direction the wind blows to, counter-clockwise from east.
@(private)
WIND_ANGLE :: 1.9

// Moves the waves to `time` seconds and works out where the camera is in them.
@(private)
water_update :: proc(r: ^Renderer, view: Camera) -> gpu.Buffer_Slice {
	w, camera, time := &r.water, view.position, r.time
	up := linalg.normalize(camera)
	// The textures lie on a flat plane that touches the planet near the camera.
	// Far from there it is placed anew.
	if w.east == {} || linalg.dot(linalg.cross(w.east, w.north), up) < math.cos(200_000 / EARTH_RADIUS) {
		w.east = linalg.normalize(linalg.cross(abs(up.z) < 0.99 ? [3]f64{0, 0, 1} : [3]f64{0, 1, 0}, up))
		w.north = linalg.cross(up, w.east)
	}
	at := [2]f64{linalg.dot(camera, w.east), linalg.dot(camera, w.north)}
	step := clamp(time - w.time, 0, 0.1)
	w.time = time
	w.constants.east = vec4(w.east, math.mod(time, 3600))
	w.constants.north = vec4(w.north, step)
	for &o, i in w.constants.offset {
		o.x = f32(wrap(at.x, WAVE_WIDTHS[i]))
		o.y = f32(wrap(at.y, WAVE_WIDTHS[i]))
	}
	find_falls(r, view)
	flow := w.step.native != nil && (!w.flowing || time - w.stepped >= CURRENT_STEP || time < w.stepped)
	if flow do w.constants.pattern.w = 0
	else do w.constants.pattern.w = f32(time - w.stepped)
	w.constants.pattern.xyz = {f32(wrap(at.x, PATTERN)), f32(wrap(at.y, PATTERN)), f32(len(w.near))}
	constants := gpu.upload(&w.constants)

	b := gpu.Bindings {
		buffers  = {constants, {buffer = w.spectrum}, {buffer = w.field}, {buffer = w.foam}},
		textures = {w.waves, w.slopes},
	}
	gpu.begin_compute("waves")
	gpu.dispatch(w.turn, b, {WAVE_SIZE / 8, WAVE_SIZE / 8, WAVE_CASCADES})
	gpu.dispatch(w.rows, b, {1, WAVE_SIZE, WAVE_CASCADES})
	gpu.dispatch(w.columns, b, {1, WAVE_SIZE, WAVE_CASCADES})
	gpu.dispatch(w.finish, b, {WAVE_SIZE / 8, WAVE_SIZE / 8, WAVE_CASCADES})
	gpu.end_compute()
	gpu.generate_mips(w.waves, w.slopes)
	if w.fresh do gpu.generate_mips(w.foam_map, w.rapids, w.fall_map)
	w.fresh = false
	if flow do move_current(r, constants, camera, at)
	return constants
}

// Matches shaders/water_common.slang.
@(private)
CURRENT_SIZE :: 512
@(private)
CURRENT_CELL :: PATTERN / CURRENT_SIZE
// Seconds from one step to the next. Every step blurs the foam a little, so
// more of them would not look better.
@(private)
CURRENT_STEP :: 0.1

// Must match Current in shaders/current.slang.
@(private)
Current_Constants :: struct {
	origin:       [4]i32,
	rest:         [4]f32,
	cell:         [4]i32,
	inside:       [4]f32,
}

// Carries the foam of the rivers around the camera along; `at` is the camera's
// place on the axes of the wave textures.
@(private)
move_current :: proc(r: ^Renderer, constants: gpu.Buffer_Slice, camera: [3]f64, at: [2]f64) {
	w := &r.water
	cell := [2]i64{i64(math.floor(at.x / CURRENT_CELL)), i64(math.floor(at.y / CURRENT_CELL))}
	moved := cell - w.cell
	// After a jump nothing is left of the old place; the foam then needs some
	// time to spread.
	restart := !w.flowing || abs(moved.x) >= CURRENT_SIZE || abs(moved.y) >= CURRENT_SIZE || abs(r.time - w.stepped) > 3
	steps := restart ? 40 : 1
	dt := restart ? 0.15 : r.time - w.stepped
	origin, rest := planet.split_position(camera)
	inside := [2]f64{at.x - f64(cell.x) * CURRENT_CELL, at.y - f64(cell.y) * CURRENT_CELL}
	c := Current_Constants {
		origin = {origin.x, origin.y, origin.z, i32(restart)},
		rest   = {rest.x, rest.y, rest.z, f32(dt)},
		cell   = {i32(cell.x %% CURRENT_SIZE), i32(cell.y %% CURRENT_SIZE), restart ? 0 : i32(moved.x), restart ? 0 : i32(moved.y)},
		inside = {f32(inside.x), f32(inside.y), 0, 0},
	}
	first := gpu.upload(&c)
	c.origin.w, c.cell.zw = 0, 0
	later := gpu.upload(&c)
	set := upload_map_set(&r.terrain.planet.ground)
	none := [1]Fall_Constants{}
	falls := gpu.upload_slice(len(w.near) > 0 ? w.near[:] : none[:])
	gpu.begin_compute("current")
	for i in 0 ..< steps {
		w.current = {w.current[1], w.current[0]}
		// Same order as the declarations in shaders/current.slang.
		gpu.dispatch(w.step, {
			buffers  = {set, {buffer = r.terrain.map_values}, constants, i == 0 ? first : later, falls},
			textures = {w.current[1], w.rapids, w.current[0]},
			samplers = {w.sampler},
		}, {CURRENT_SIZE / 8, CURRENT_SIZE / 8, 1})
	}
	gpu.end_compute()
	gpu.generate_mips(w.current[0])
	w.cell, w.stepped, w.flowing = cell, r.time, true
}

// A waterfall on the planet.
Waterfall :: struct {
	edge, way:     [3]f64, // middle of the edge at the upper water, and the horizontal way it falls
	width, height: f64,
}

// Finds the place of a fall; the map lies flat on the ground at its centre.
@(private)
place_fall :: proc(m: planet.Height_Map, f: Map_Fall) -> Waterfall {
	wide :: proc(v: [4]f32) -> [3]f64 {return {f64(v.x), f64(v.y), f64(v.z)}}
	center := [3]f64{f64(m.origin.x), f64(m.origin.y), f64(m.origin.z)} / planet.UNITS
	east, south := wide(m.east), wide(m.south)
	x, y := (f.x * 2 - 1) * f64(m.east.w), (f.y * 2 - 1) * f64(m.south.w)
	at := linalg.normalize(center) * math.sqrt(EARTH_RADIUS * EARTH_RADIUS - x * x - y * y) + east * x + south * y
	up := linalg.normalize(at)
	way := east * f.east + south * f.south
	return {up * (EARTH_RADIUS + f.top), linalg.normalize(way - up * linalg.dot(way, up)), f.width, f.top - f.bottom}
}

// Must match Fall in shaders/water.slang.
@(private)
Fall_Constants :: struct {
	edge, way, up: [4]f32,
}
@(private)
MAX_FALLS :: 24
// These match shaders/water.slang.
@(private)
FALL_VERTICES :: 24 * 40 * 6
@(private)
FALL_SHEETS :: 2
@(private)
SPRAY :: 90 + 80 + 46

// The nearest falls, the farthest first, because they are see-through. 
@(private)
find_falls :: proc(r: ^Renderer, camera: Camera) {
	near_falls := &r.water.near
	clear(near_falls)
	if r.settings.maps == nil do return
	Near :: struct {
		distance: f64,
		fall:     ^Waterfall,
	}
	near := make([dynamic]Near, context.temp_allocator)
	for &f in r.settings.maps.falls {
		way := f.edge - camera.position
		distance := linalg.length(way)
		size := f.width + 2 * f.height
		// Those behind the camera still move the water in front of it.
		if distance > 9000 || distance > 300 && linalg.dot(way, camera.forward) < -size do continue
		append(&near, Near{distance, &f})
	}
	slice.sort_by(near[:], proc(a, b: Near) -> bool {return a.distance < b.distance})
	#reverse for n in near[:min(len(near), MAX_FALLS)] {
		f := n.fall
		append(near_falls, Fall_Constants {
			vec4(f.edge - camera.position, f.width), vec4(f.way, f.height),
			vec4(linalg.normalize(f.edge), math.mod(abs(f.edge.x) * 0.37, 64)),
		})
	}
}

// Water covers what it lets through itself, so it needs the finished ground.
@(private)
water_draw :: proc(r: ^Renderer, frame, constants: gpu.Buffer_Slice, camera: Camera) {
	profile.zone("water draw")
	w, t := &r.water, &r.terrain
	if len(t.planet.waters) == 0 do return
	if w.behind.desc.width != r.scene.desc.width || w.behind.desc.height != r.scene.desc.height || w.behind.native == nil {
		gpu.destroy_texture(&w.behind)
		gpu.destroy_texture(&w.depth)
		gpu.destroy_texture(&w.coarse)
		w.coarse = gpu.create_texture({
			label = "water coarse depth", width = (r.scene.desc.width + 7) / 8, height = (r.scene.desc.height + 7) / 8,
			format = .R32F, usage = {.Sampled, .Storage},
		})
		for pair in ([2]struct {to: ^gpu.Texture, from: gpu.Texture, label: string}{{&w.behind, r.scene, "water background"}, {&w.depth, r.depth, "water background depth"}}) {
			desc := pair.from.desc
			desc.label = pair.label
			pair.to^ = gpu.create_texture(desc)
		}
	}
	gpu.copy_textures({r.scene, w.behind}, {r.depth, w.depth})
	gpu.begin_compute("coarse depth")
	gpu.dispatch(w.shrink, {textures = {w.depth, w.coarse}}, {(w.coarse.desc.width + 7) / 8, (w.coarse.desc.height + 7) / 8, 1})
	gpu.end_compute()

	count := len(w.near)
	none := [1]Fall_Constants{}
	falls := gpu.upload_slice(count > 0 ? w.near[:] : none[:])

	// Same order as the declarations in shaders/water.slang.
	buffers: [dynamic; 5]gpu.Buffer_Slice
	textures: [dynamic; 17]gpu.Texture
	append(&buffers, frame, gpu.upload_slice(t.planet.waters[:]), constants, falls)
	append(&textures, t.heights, w.levels, w.flows, w.waves, w.slopes, w.foam_map, w.rapids, w.fall_map, w.current[0], w.behind, w.depth, w.coarse)
	if r.settings.shadows {
		append(&buffers, gpu.upload(&r.shadows.cascades))
		append(&textures, r.shadows.map_, r.shadows.range)
	}
	if r.settings.atmosphere do append(&textures, r.atmosphere.transmittance, r.atmosphere.multi, r.atmosphere.sky)
	b := gpu.Bindings{buffers = buffers[:], textures = textures[:], samplers = {r.sampler, w.sampler}}
	gpu.begin_render("water", r.scene, r.depth, load = .Keep, keep_depth = true)
	// Without the skirts at the end of the indices, which would show through.
	gpu.draw_indexed_u16(w.pipeline, b, t.indices, planet.QUADS * planet.QUADS * 6, len(t.planet.waters))
	if count > 0 {
		gpu.draw(w.falls, b, FALL_VERTICES, count * FALL_SHEETS)
		gpu.draw(w.spray, b, 6, count * SPRAY)
	}
	gpu.end_render()
}

@(private)
wrap :: proc(a, size: f64) -> f64 {
	return a - math.floor(a / size) * size
}

@(private)
FOAM_SIZE :: 512

// Makes every value from 0 to 1 equally often, in the same order.
@(private)
spread_evenly :: proc(values: []f32) {
	order := make([]int, len(values))
	defer delete(order)
	for &o, i in order do o = i
	context.user_ptr = raw_data(values)
	slice.sort_by(order, proc(a, b: int) -> bool {
		v := ([^]f32)(context.user_ptr)
		return v[a] < v[b]
	})
	for o, i in order do values[o] = f32(i) / f32(len(order) - 1)
}

// A picture that repeats without seams. Foam and torn water take every value
// equally often, so a limit of 0.7 covers exactly 30% of the water.
//   r: foam, strongest along the edges of bubbles
//   g: torn water and spray
//   b: light that waves gather on the bottom; 1/4 is the average
//   a: softer clouds of spray
@(private)
make_foam_map :: proc() -> gpu.Texture {
	N :: FOAM_SIZE
	hash :: proc(x, y, seed: int) -> u32 {
		h := u32(x) * 0x8da6b343 ~ u32(y) * 0xd8163841 ~ u32(seed) * 0xcb1ab31f
		h ~= h >> 13
		h *= 0x2c1b3c6d
		h ~= h >> 12
		h *= 0x297a2d39
		return h ~ h >> 15
	}
	// Smooth chance with `cells` cells across the picture; `at` from 0 to 1.
	smooth :: proc(at: [2]f32, cells, seed: int) -> f32 {
		p := at * f32(cells)
		fl := linalg.floor(p)
		f := p - fl
		f = f * f * (3 - 2 * f)
		x, y := int(fl.x), int(fl.y)
		v: [4]f32
		for k in 0 ..< 4 do v[k] = f32(hash((x + k & 1) %% cells, (y + k >> 1) %% cells, seed) & 0xffff) / 65535
		return math.lerp(math.lerp(v[0], v[1], f.x), math.lerp(v[2], v[3], f.x), f.y)
	}
	cloud :: proc(at: [2]f32, cells, octaves, seed: int) -> (sum: f32) {
		share: f32 = 0.5
		for i in 0 ..< octaves {
			sum += share * smooth(at, cells << uint(i), seed + i)
			share *= 0.55
		}
		return
	}
	// 1 on the walls between bubbles, falling off into them.
	wall :: proc(at: [2]f32, cells, seed: int) -> f32 {
		p := at * f32(cells)
		fl := linalg.floor(p)
		a, b: f32 = 9, 9
		for y in -1 ..= 1 do for x in -1 ..= 1 {
			h := hash((int(fl.x) + x) %% cells, (int(fl.y) + y) %% cells, seed)
			d := linalg.distance(p, fl + {f32(x), f32(y)} + {f32(h & 0xffff), f32(h >> 16)} / 65535)
			if d < a do a, b = d, a
			else if d < b do b = d
		}
		return 1 - (b - a)
	}
	foam, torn, spray := make([]f32, N * N), make([]f32, N * N), make([]f32, N * N)
	defer {
		delete(foam)
		delete(torn)
		delete(spray)
	}
	for y in 0 ..< N do for x in 0 ..< N {
		at := ([2]f32{f32(x), f32(y)} + 0.5) / N
		bent := at + 0.05 * ([2]f32{cloud(at, 5, 3, 100), cloud(at, 5, 3, 200)} - 0.5)
		i := y * N + x
		foam[i] = 0.9 * wall(bent, 11, 1) + 0.7 * wall(bent, 27, 2) + 0.45 * wall(bent, 61, 3) + 0.8 * cloud(at, 4, 4, 300)
		torn[i] = cloud(at, 8, 6, 400)
		spray[i] = cloud(at, 4, 4, 500)
	}
	spread_evenly(foam)
	spread_evenly(torn)

	// Light that falls through a few waves lands where their slopes send it.
	light := make([]f32, N * N)
	defer delete(light)
	Ripple :: struct {
		k:            [2]f32,
		phase, power: f32,
	}
	ripples: [18]Ripple
	bend: f32
	for &p, i in ripples {
		angle := 2 * math.PI * f32(hash(i, 0, 7) & 0xffff) / 65535
		length := 3 + 5 * f32(hash(i, 1, 7) & 0xffff) / 65535
		p.k = 2 * math.PI * linalg.round([2]f32{math.cos(angle), math.sin(angle)} * length)
		p.phase = 2 * math.PI * f32(hash(i, 2, 7) & 0xffff) / 65535
		p.power = 1 / math.pow(linalg.length(p.k), 1.6)
		bend += math.pow(p.power * linalg.dot(p.k, p.k), 2) / 2
	}
	bend = 0.95 / math.sqrt(bend)
	for y in 0 ..< N * 2 do for x in 0 ..< N * 2 {
		at := ([2]f32{f32(x), f32(y)} + 0.5) / (N * 2)
		slope: [2]f32
		for p in ripples do slope += p.k * p.power * math.cos(linalg.dot(p.k, at) + p.phase)
		p := (at + slope * bend) * N - 0.5
		fl := linalg.floor(p)
		f := p - fl
		u, v := int(fl.x), int(fl.y)
		for k in 0 ..< 4 {
			share := (k & 1 == 0 ? 1 - f.x : f.x) * (k >> 1 == 0 ? 1 - f.y : f.y)
			light[(v + k >> 1) %% N * N + (u + k & 1) %% N] += share / 4
		}
	}

	pixels := make([][4]u8, N * N)
	defer delete(pixels)
	for &p, i in pixels {
		for v, k in ([4]f32{foam[i], torn[i], light[i] / 4, spray[i]}) do p[k] = u8(clamp(v, 0, 1) * 255 + 0.5)
	}
	t := gpu.create_texture({label = "foam", width = N, height = N, format = .RGBA8, usage = {.Sampled}, cpu_read = true, mips = true})
	gpu.write_texture(t, slice.to_bytes(pixels), 4)
	return t
}

// Chance that is the same in every run.
@(private)
dice :: proc(i, k: int) -> f32 {
	h := u32(i) * 0x8da6b343 ~ u32(k) * 0xd8163841
	h ~= h >> 13
	h *= 0x2c1b3c6d
	h ~= h >> 12
	h *= 0x297a2d39
	return f32((h ~ h >> 15) & 0xffffff) / 0xffffff
}

// Waves with sharp crests and flat troughs that repeat without seams.
//   r: height, 1 is usual
//   gb: its slopes across and down for a picture 1 wide
//   a: slow changes from 0 to 1
@(private)
make_rapids :: proc() -> gpu.Texture {
	N :: FOAM_SIZE
	WAVES :: 56
	Wave :: struct {
		k:     [2]f32,
		power: f32,
		x, y:  [N][2]f32, // cosine and sine
	}
	waves := make([]Wave, WAVES)
	defer delete(waves)
	total: f32
	for &w, i in waves {
		angle := 2 * math.PI * dice(i, 1)
		cycles := 4 * math.pow(8, dice(i, 2)) // 4 to 32
		k := linalg.round([2]f32{math.cos(angle), math.sin(angle)} * cycles)
		phase := 2 * math.PI * dice(i, 3)
		w.k = 2 * math.PI * k
		w.power = math.pow(linalg.length(k), -1.25)
		total += w.power * w.power / 2
		for j in 0 ..< N {
			at := (f32(j) + 0.5) / N
			w.x[j] = {math.cos(w.k.x * at + phase), math.sin(w.k.x * at + phase)}
			w.y[j] = {math.cos(w.k.y * at), math.sin(w.k.y * at)}
		}
	}
	SHARP :: 0.65
	usual := 1 / math.sqrt(total)
	average := math.exp(f32(SHARP * SHARP / 2))
	size := average * math.sqrt(average * average - 1)
	pixels := make([][4]f16, N * N)
	defer delete(pixels)
	for y in 0 ..< N do for x in 0 ..< N {
		sum: f32
		slope: [2]f32
		for &w in waves {
			a, b := w.x[x], w.y[y]
			sum += w.power * (a.x * b.x - a.y * b.y)
			slope -= w.k * w.power * (a.y * b.x + a.x * b.y)
		}
		e := math.exp(SHARP * sum * usual)
		slope *= usual * SHARP * e / size
		slow := 0.5 + 0.5 * math.tanh(sum * usual * 0.8)
		pixels[y * N + x] = {f16((e - average) / size), f16(slope.x), f16(slope.y), f16(slow)}
	}
	t := gpu.create_texture({label = "rapids", width = N, height = N, format = .RGBA16F, usage = {.Sampled}, cpu_read = true, mips = true})
	gpu.write_texture(t, slice.to_bytes(pixels), 8)
	return t
}

// Water in free fall: clumps with a blunt front below and a tail of drops above
// them. Down the picture is down the fall; it repeats without seams.
//   r: how much water, every value equally often
//   g: grain, drops drawn out along the fall
@(private)
make_fall_map :: proc() -> gpu.Texture {
	N :: FOAM_SIZE
	water, grain := make([]f32, N * N), make([]f32, N * N)
	defer {
		delete(water)
		delete(grain)
	}
	drop :: proc(out: []f32, i, seed: int, wide, long: [2]f32, strength: f32) {
		at := [2]f32{dice(i, seed), dice(i, seed + 1)} * N
		size := math.pow(dice(i, seed + 2), 2)
		half := math.lerp(wide.x, wide.y, size) * N
		length := math.lerp(long.x, long.y, size * 0.6 + 0.4 * dice(i, seed + 3)) * N
		sway := (dice(i, seed + 4) - 0.5) * half * 2
		power := strength * (0.4 + 0.6 * dice(i, seed + 5))
		front := half * 1.2
		for y in int(at.y - length) ..= int(at.y + front) {
			d := f32(y) - at.y
			// Along the tail from 0 to 1; the front is round.
			tail := clamp(-d / length, 0, 1)
			here := d > 0 ? half * math.sqrt(max(1 - d * d / (front * front), 0)) : half * (1 - 0.55 * tail)
			fade := d > 0 ? 1 : math.pow(1 - tail, 1.3)
			middle := at.x + sway * math.sin(tail * 3 + f32(i))
			for x in int(middle - here) ..= int(middle + here) {
				across := (f32(x) - middle) / max(here, 0.5)
				if abs(across) >= 1 do continue
				o := &out[(y %% N) * N + x %% N]
				o^ += power * fade * (1 - across * across) * (1 - o^)
			}
		}
	}
	for i in 0 ..< 260 do drop(water, i, 10, {0.02, 0.085}, {0.10, 0.42}, 0.55)
	for i in 0 ..< 1100 do drop(water, i, 20, {0.005, 0.022}, {0.03, 0.16}, 0.55)
	for i in 0 ..< 5200 do drop(grain, i, 30, {0.002, 0.010}, {0.008, 0.055}, 0.8)
	spread_evenly(water)
	spread_evenly(grain)
	pixels := make([][4]u8, N * N)
	defer delete(pixels)
	for &p, i in pixels do p = {u8(water[i] * 255 + 0.5), u8(grain[i] * 255 + 0.5), 0, 255}
	t := gpu.create_texture({label = "falling water", width = N, height = N, format = .RGBA8, usage = {.Sampled}, cpu_read = true, mips = true})
	gpu.write_texture(t, slice.to_bytes(pixels), 4)
	return t
}
