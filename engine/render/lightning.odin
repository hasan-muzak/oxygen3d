package render

import "../environment"
import "../gpu"
import "core:math"
import "core:math/linalg"

// Lightning. When and where it strikes follows from the time, the seed and how stormy it is
// there, so the same moment shows the same storm. A flash lights clouds, fog and ground
// by itself; nothing that is kept, such as shadow maps and probes, takes note of it.

// Heard by whoever stands at the camera.
Thunder :: struct {
	direction: [3]f64, // towards the strike
	distance:  f64,    // metres
	strength:  f64,    // 1 for a usual one
}

SOUND_SPEED :: 340.0
@(private)
STORM_CELL :: 9000.0 // metres
@(private)
STORM_REACH :: 5     // cells to each side
@(private)
STRIKE_TIME :: 0.9   // seconds until nothing of it glows

@(private)
Strike :: struct {
	at:       [3]f64, // where the light comes from
	foot:     [3]f64, // where it meets the ground
	began:    f64,    // on the clock of the renderer
	seed:     u64,
	strength: f64,
	bolt:     bool,   // the others stay inside the clouds
	heard:    bool,
}

@(private)
Lightning :: struct {
	strikes:  [dynamic; 24]Strike,
	sounds:   [dynamic; 8]Thunder, // of this frame
	slot:     i64,
	draw:     gpu.Render_Pipeline,
}

// Must match Segment in shaders/lightning.slang.
@(private)
Bolt_Segment :: struct {
	a, b: [4]f32,
}

@(private)
lightning_init :: proc(l: ^Lightning) -> bool {
	l.draw = gpu.create_render_pipeline({shader = "lightning", vertex = "vertex_main", fragment = "fragment_main", color = .RGBA16F, blend = .Brightest}) or_return
	return true
}

@(private)
lightning_destroy :: proc(l: ^Lightning) {
	gpu.destroy_render_pipeline(&l.draw)
	l^ = {}
}

// Several strokes follow each other through the same channel.
@(private)
glow_of :: proc "contextless" (s: ^Strike, now: f64) -> (glow: f64) {
	t := now - s.began
	at := 0.0
	strokes := 2 + int(environment.random_of(1, 0, 0, s.seed) * 3.99)
	for i in 0 ..< strokes {
		if t >= at do glow += math.exp(-(t - at) / 0.045) * (i == 0 ? 1 : 0.35 + 0.6 * environment.random_of(2, i64(i), 0, s.seed))
		at += 0.04 + 0.13 * environment.random_of(3, i64(i), 0, s.seed)
	}
	return
}

// Finds new strikes and tells the weather's constants about the brightest flash.
@(private)
lightning_update :: proc(l: ^Lightning, r: ^Renderer, camera: [3]f64, seconds: f64) -> (flash: [4]f32) {
	w := &r.weather
	clear(&l.sounds)
	for i := len(l.strikes) - 1; i >= 0; i -= 1 {
		s := &l.strikes[i]
		away := linalg.length(s.at - camera)
		if !s.heard && r.seconds - s.began >= away / SOUND_SPEED {
			s.heard = true
			// Thunder bends upwards and is seldom heard from farther away.
			if away < 18_000 && len(l.sounds) < cap(l.sounds) do append(&l.sounds, Thunder{linalg.normalize(s.at - camera), away, s.strength})
		}
		if s.heard && r.seconds - s.began > STRIKE_TIME || away > 80_000 do unordered_remove(&l.strikes, i)
	}
	slot := i64(math.floor(seconds * 2))
	speed := abs(r.env.clock.speed)
	// While time flies, there would be nothing but flashes.
	if slot != l.slot && speed > 0 && speed <= 10 {
		l.slot = slot
		f := &w.fields[w.new]
		at := [2]f64{linalg.dot(camera, w.plane.x), linalg.dot(camera, w.plane.y)} / STORM_CELL
		cx, cy := i64(math.floor(at.x)), i64(math.floor(at.y))
		seed := u64(r.env.weather.seed) * 104729 + 77
		for y in cy - STORM_REACH ..= cy + STORM_REACH do for x in cx - STORM_REACH ..= cx + STORM_REACH {
			s := seed + u64(slot) * 31
			place := ([2]f64{f64(x), f64(y)} + {environment.random_of(x, y, 1, s), environment.random_of(x, y, 2, s)}) * STORM_CELL
			g := ((place - f.center) / f.half * 0.5 + 0.5) * FIELD
			storm := f64(f.cells[clamp(int(g.y), 0, FIELD - 1) * FIELD + clamp(int(g.x), 0, FIELD - 1)][1].w)
			if environment.random_of(x, y, 0, s) > storm * storm * 0.009 || len(l.strikes) == cap(l.strikes) do continue
			strike(l, r, place, u64(x) * 7919 ~ u64(y) * 104729 ~ s, 0.5 + environment.random_of(x, y, 3, s))
		}
	}
	best := 0.0
	for &s in l.strikes {
		away := s.at - camera
		glow := glow_of(&s, r.seconds) * s.strength
		if seen := glow / (linalg.dot(away, away) + 4e6); seen > best && glow > 0.002 {
			best = seen
			// 1500 lux at 1 km. At night, a camera would only see white; nobody wants to look at that.
			lux := glow * 1500 * 1e6 / max(linalg.dot(away, away), 2.5e5)
			most := 5 / max(f64(exposure_state(r).now), 1e-9)
			lux = lux / (1 + lux / most)
			flash = vec4(away, lux * 4 * math.PI * max(linalg.dot(away, away), 2.5e5) / max(r.env.sun.illuminance, 1000))
		}
	}
	return
}

@(private)
strike :: proc(l: ^Lightning, r: ^Renderer, place: [2]f64, seed: u64, strength: f64) {
	w := &r.weather
	up := on_sphere(&w.plane, place)
	ground := r.settings.terrain ? surface_height(&r.terrain.planet.ground, up * EARTH_RADIUS) : 0
	bolt := environment.random_of(4, 0, 0, seed) < 0.45
	base := max(r.env.weather.cloud_base, ground + 300)
	append(&l.strikes, Strike{
		foot = up * (EARTH_RADIUS + ground), at = up * (EARTH_RADIUS + base + (bolt ? 100 : 900)),
		began = r.seconds, seed = seed, strength = strength, bolt = bolt,
	})
}

// A crooked line from a to b: its middle moves aside, then the middles of both halves, and so on.
@(private)
bolt_line :: proc(out: ^[dynamic]Bolt_Segment, a, b: [3]f64, seed: u64, steps: uint, radius, light: f64, branches: bool, camera: [3]f64) {
	count := 1 << steps
	points := make([][3]f64, count + 1, context.temp_allocator)
	points[0], points[count] = a, b
	long := linalg.length(b - a)
	east, north, _ := environment.local_axes(linalg.normalize(a))
	for half := count / 2; half > 0; half /= 2 do for i := half; i < count; i += 2 * half {
		size := long * f64(2 * half) / f64(count) * 0.17
		x, y := environment.random_of(i64(i), 1, 0, seed) * 2 - 1, environment.random_of(i64(i), 2, 0, seed) * 2 - 1
		points[i] = (points[i - half] + points[i + half]) / 2 + (east * x + north * y) * size
	}
	for i in 0 ..< count do append(out, Bolt_Segment{vec4(points[i] - camera, radius), vec4(points[i + 1] - camera, light)})
	if !branches do return
	for k in 0 ..< 7 {
		i := int((0.08 + 0.75 * environment.random_of(i64(k), 3, 0, seed)) * f64(count))
		x, y := environment.random_of(i64(k), 4, 0, seed) * 2 - 1, environment.random_of(i64(k), 5, 0, seed) * 2 - 1
		size := long * (0.10 + 0.22 * environment.random_of(i64(k), 6, 0, seed))
		end := points[i] + linalg.normalize(b - a) * size * 0.8 + (east * x + north * y) * size * 0.8
		bolt_line(out, points[i], end, seed + u64(k) + 1, steps - 2, radius * 0.5, light * 0.35, false, camera)
	}
}

@(private)
lightning_draw :: proc(l: ^Lightning, r: ^Renderer, frame: gpu.Buffer_Slice, camera: [3]f64) {
	segments := make([dynamic]Bolt_Segment, context.temp_allocator)
	for &s in l.strikes {
		glow := glow_of(&s, r.seconds) * s.strength
		if !s.bolt || glow < 0.003 || linalg.length(s.at - camera) > 45_000 do continue
		bolt_line(&segments, s.at, s.foot, s.seed, 6, 0.6, glow * 2.5e6, true, camera)
	}
	if len(segments) == 0 do return
	gpu.begin_render("lightning", r.scene, load = .Keep)
	gpu.draw(l.draw, {{frame, r.weather.constants, {buffer = r.exposure.state}, gpu.upload_slice(segments[:])}, {r.depth, r.fog.sum}, {r.sampler}}, 6, len(segments))
	gpu.end_render()
}

// Makes lightning strike below a point of the world, whatever the weather is.
strike_lightning :: proc(r: ^Renderer, position: [3]f64, strength := 1.0) {
	w := &r.weather
	if !r.settings.weather || !w.ready || len(r.lightning.strikes) == cap(r.lightning.strikes) do return
	seed := u64(r.frame) * 2654435761
	for environment.random_of(4, 0, 0, seed) >= 0.45 do seed += 1 // one that leaves the cloud
	up := linalg.normalize(position)
	strike(&r.lightning, r, {linalg.dot(up, w.plane.x), linalg.dot(up, w.plane.y)} * EARTH_RADIUS, seed, strength)
}

// The thunder that reaches the camera in this frame, for whoever plays sounds.
thunder :: proc(r: ^Renderer) -> []Thunder {
	return r.lightning.sounds[:]
}
