package render

import "../gpu"
import "../planet"
import "../profile"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:math/rand"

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
	w.pipeline = gpu.create_render_pipeline({
		shader      = fmt.tprintf("water_a%d_s%d", int(settings.atmosphere), int(settings.shadows)),
		vertex      = "vertex_main",
		fragment    = "fragment_main",
		color       = .RGBA16F,
		depth       = .D32F,
		depth_write = true,
		blend       = .Filter,
	}) or_return
	return true
}

@(private)
water_destroy :: proc(w: ^Water) {
	for t in ([?]^gpu.Texture{&w.levels, &w.flows, &w.waves, &w.slopes}) do gpu.destroy_texture(t)
	for b in ([?]^gpu.Buffer{&w.spectrum, &w.field, &w.foam}) do gpu.destroy_buffer(b)
	for p in ([?]^gpu.Compute_Pipeline{&w.turn, &w.rows, &w.columns, &w.finish}) do gpu.destroy_compute_pipeline(p)
	gpu.destroy_render_pipeline(&w.pipeline)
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
water_update :: proc(w: ^Water, camera: [3]f64, time: f64) -> gpu.Buffer_Slice {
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
	w.constants.pattern = {f32(wrap(at.x, PATTERN)), f32(wrap(at.y, PATTERN)), 0, 0}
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
	return constants
}

@(private)
water_draw :: proc(r: ^Renderer, frame, constants: gpu.Buffer_Slice) {
	profile.zone("water draw")
	w, t := &r.water, &r.terrain
	if len(t.planet.waters) == 0 do return
	// Same order as the declarations in shaders/water.slang.
	buffers: [dynamic; 4]gpu.Buffer_Slice
	textures: [dynamic; 10]gpu.Texture
	append(&buffers, frame, gpu.upload_slice(t.planet.waters[:]), constants)
	append(&textures, t.heights, w.levels, w.flows, w.waves, w.slopes)
	if r.settings.shadows {
		append(&buffers, gpu.upload(&r.shadows.cascades))
		append(&textures, r.shadows.map_, r.shadows.range)
	}
	if r.settings.atmosphere do append(&textures, r.atmosphere.transmittance, r.atmosphere.multi, r.atmosphere.sky)
	// Without the skirts at the end of the indices, which would show through.
	gpu.draw_indexed_u16(w.pipeline, {
		buffers  = buffers[:],
		textures = textures[:],
		samplers = {r.sampler, w.sampler},
	}, t.indices, planet.QUADS * planet.QUADS * 6, len(t.planet.waters))
}

@(private)
wrap :: proc(a, size: f64) -> f64 {
	return a - math.floor(a / size) * size
}
