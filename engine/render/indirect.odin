package render

import "../environment"
import "../gpu"
import "../planet"
import "../profile"
import "core:math"
import "core:math/linalg"

// Indirect light: what the ground sends back up, bounce after bounce, and what mountains
// take away from the sky.
//
// Nested maps show the ground from above, drawn like shadow maps and kept as long. Every
// frame the light leaving one of them is renewed, and rays from one grid of probes gather it. The
// light on the maps contains the probes, so each round adds a bounce. Fog, rain and snow use the
// maps, too.
//
// A height map cannot hold a room. Buildings will need another way to trace rays; probes and
// whatever reads them can stay.

// These match shaders/indirect_common.slang.
@(private)
RELIEF_MAPS :: 5
@(private)
RELIEF_SIZE :: 256
@(private)
PROBE_GRIDS :: 4
@(private)
PROBE_LAYERS :: 3

// Metres from the middle of a map to its edge, and between the probes of a grid.
@(private)
RELIEF_RADIUS := [RELIEF_MAPS]f64{128, 512, 2048, 8192, 32_768}
@(private)
PROBE_SPACE := [PROBE_GRIDS]f64{6, 24, 96, 384}

@(private)
Relief_Constants :: struct {
	east, north, up: [4]f32,
	maps:    [RELIEF_MAPS][4]f32,
	heights: [RELIEF_MAPS][4]f32,
	grids:   [PROBE_GRIDS][4]f32,
	before:  [PROBE_GRIDS][4]f32,
	info:    [4]f32,
}

@(private)
Indirect :: struct {
	quality:  Quality_Settings,
	bounces:  bool, // probes are on; without them, only the maps are kept
	plane:    [3][3]f64,
	views:    [RELIEF_MAPS]Cascade, // as they were drawn; `sun` is up
	casters:  planet.Casters,
	chosen:   int, // map to look at in this frame
	must:     bool, // it has to be drawn
	heights, colors, normals, light: gpu.Texture,
	probes:   [3]gpu.Texture, // red, green and blue; four numbers each
	draw:     gpu.Render_Pipeline,
	light_ground, renew_probes: gpu.Compute_Pipeline,
	eyes:     [PROBE_GRIDS][3]f64, // camera at the last update of each grid
	known:    [PROBE_GRIDS]bool,
	turn:     int,
	redrawn:  int, // turn in which a map had to be drawn
	eye:      [3]f64, // camera in the last frame
	speed:    f64, // m/s
	round:    int, // of light
	rays:     int, // of a probe, in this frame
	fresh:    bool, // nothing in the probes is right
	sun:      [3]f64, // at the last update
	constants: gpu.Buffer_Slice,
}

@(private)
indirect_init :: proc(n: ^Indirect, q: Quality_Settings, s: Settings) -> bool {
	n.quality = q
	n.bounces = s.indirect
	n.fresh = true
	maps :: proc(format: gpu.Format, usage: bit_set[gpu.Usage]) -> gpu.Texture {
		return gpu.create_texture({label = "relief", width = RELIEF_SIZE, height = RELIEF_SIZE, layers = RELIEF_MAPS, format = format, usage = usage})
	}
	n.heights = maps(.D32F, {.Sampled, .Target})
	n.colors = maps(.RGBA8, {.Sampled, .Target})
	n.normals = maps(.RGB10A2, {.Sampled, .Target})
	n.draw = gpu.create_render_pipeline({
		shader = "relief", vertex = "vertex_main", fragment = "fragment_main", color = .RGBA8, more_colors = {.RGB10A2},
		depth = .D32F, depth_write = true, depth_clamp = true,
	}) or_return
	if !s.indirect do return true
	n.light = maps(.RGBA16F, {.Sampled, .Storage})
	for &p in n.probes do p = gpu.create_texture({
		label = "probes", width = q.probes, height = q.probes, depth = PROBE_GRIDS * PROBE_LAYERS, format = .RGBA16F, usage = {.Sampled, .Storage},
	})
	n.light_ground = gpu.create_compute_pipeline(s.weather ? "indirect_light_weather" : "indirect_light", "light_ground", {8, 8, 1}) or_return
	n.renew_probes = gpu.create_compute_pipeline("indirect_probes", "renew_probes", {4, 4, 3}) or_return
	return true
}

@(private)
indirect_destroy :: proc(n: ^Indirect) {
	for t in ([]^gpu.Texture{&n.heights, &n.colors, &n.normals, &n.light, &n.probes[0], &n.probes[1], &n.probes[2]}) do gpu.destroy_texture(t)
	gpu.destroy_render_pipeline(&n.draw)
	gpu.destroy_compute_pipeline(&n.light_ground)
	gpu.destroy_compute_pipeline(&n.renew_probes)
	planet.destroy_casters(&n.casters)
	n^ = {}
}

// Chooses one map to look at and collects the ground in it. Between planet.select and planet.load.
@(private)
indirect_plan :: proc(n: ^Indirect, t: ^Terrain, view: ^planet.View, dt: f64) {
	profile.zone("relief plan")
	up := linalg.normalize(view.position)
	if n.plane.z == {} || linalg.dot(n.plane.z, up) < math.cos(60_000 / EARTH_RADIUS) {
		n.plane.x, n.plane.y, n.plane.z = environment.local_axes(up)
		for &v in n.views do v.drawn = false
		n.fresh = true
	}
	step := linalg.length(view.position - n.eye)
	n.speed = step > 5000 ? 0 : step / max(dt, 1e-3) // more than that is a jump, not flight
	n.eye = view.position
	n.must = false
	n.chosen = n.turn % RELIEF_MAPS // look whether something new stands in it
	for i in 0 ..< RELIEF_MAPS {
		v := &n.views[i]
		// In fast flight, the smallest maps would be old before they are of use; the next larger ones do.
		if RELIEF_RADIUS[i] < n.speed * 0.5 {
			v.drawn = false
			continue
		}
		d := view.position - v.center
		// Maps are good for a while after they should be renewed, which spreads the work.
		reach := v.radius * (n.turn - n.redrawn < 6 ? 0.34 : 0.18)
		if !v.drawn || abs(linalg.dot(d, v.right)) > reach || abs(linalg.dot(d, v.up)) > reach || abs(linalg.dot(d, v.sun)) > 10_000 {
			n.chosen, n.must = i, true
			break
		}
	}
	if !n.must && !n.views[n.chosen].drawn do n.chosen = RELIEF_MAPS - 1
	w := n.must ? place_relief(n, view.position, RELIEF_RADIUS[n.chosen]) : n.views[n.chosen]
	towards, behind := cascade_depth(w.radius)
	box := planet.Caster_View{center = w.center, right = w.right, up = w.up, sun = w.sun, radius = w.radius, towards_sun = towards, behind = behind}
	planet.collect_casters(&t.planet, view, &box, &n.casters)
	if n.must do n.views[n.chosen], n.redrawn = w, n.turn
}

@(private)
place_relief :: proc(n: ^Indirect, camera: [3]f64, radius: f64) -> (c: Cascade) {
	c.right, c.up, c.sun, c.radius = n.plane.x, n.plane.y, n.plane.z, radius
	step := 2 * radius / RELIEF_SIZE * 8
	c.center = c.right * (math.round(linalg.dot(camera, c.right) / step) * step) + c.up * (math.round(linalg.dot(camera, c.up) / step) * step) +
	           c.sun * linalg.dot(camera, c.sun)
	return
}

@(private)
relief_constants :: proc(n: ^Indirect, camera: [3]f64, level: int) -> gpu.Buffer_Slice {
	k := Relief_Constants{east = vec4(n.plane.x, 0), north = vec4(n.plane.y, 0), up = vec4(n.plane.z, 0)}
	k.info = {f32(level), f32(n.rays), n.bounces ? f32(n.quality.probes) : 0, RELIEF_SIZE}
	for &v, i in n.views {
		d := camera - v.center
		width := 2 * v.radius
		towards, behind := cascade_depth(v.radius)
		k.maps[i] = {f32(0.5 + linalg.dot(d, v.right) / width), f32(0.5 - linalg.dot(d, v.up) / width), f32(1 / width), f32(width)}
		k.heights[i] = {f32(-behind - linalg.dot(d, v.sun)), f32(towards + behind), v.drawn ? 1 : 0, 0}
	}
	for space, g in PROBE_SPACE {
		width := space * f64(n.quality.probes)
		at := [2]f64{linalg.dot(camera, n.plane.x), linalg.dot(camera, n.plane.y)} / width
		k.grids[g] = {f32(at.x - math.floor(at.x)), f32(at.y - math.floor(at.y)), f32(1 / width), f32(space)}
		d := camera - n.eyes[g]
		k.before[g] = {f32(linalg.dot(d, n.plane.x) / width), f32(linalg.dot(d, n.plane.y) / width), !n.known[g] || n.fresh ? 1 : 0, 0}
	}
	return gpu.upload(&k)
}

// Draws the chosen map if needed, then renews the light of one map and the probes of one grid.
@(private)
indirect_update :: proc(n: ^Indirect, r: ^Renderer, frame, air, shadows: gpu.Buffer_Slice, camera: [3]f64) {
	profile.zone("indirect")
	// After a jump in time, the old light would take a second to fade, and noon outshines dusk.
	if linalg.length(r.sun.direction - n.sun) > 0.03 || r.settings.weather && r.weather.jumped do n.fresh = true
	n.sun = r.sun.direction
	view := &n.views[n.chosen]
	if n.must || n.casters.signature != view.ground {
		view.drawn = true
		view.ground = n.casters.signature
		k := cascade_constants(view, camera, RELIEF_SIZE)
		x, y, z := k.x, k.y, k.z
		m := matrix[4, 4]f32{
			 2 * x.x,  2 * x.y,  2 * x.z,  2 * x.w - 1,
			-2 * y.x, -2 * y.y, -2 * y.z, 1 - 2 * y.w,
			z.x, z.y, z.z, z.w,
			0, 0, 0, 1,
		}
		t := &r.terrain
		b := gpu.upload(&m)
		draw :: proc(n: ^Indirect, r: ^Renderer, frame, view: gpu.Buffer_Slice, patches: []planet.Patch, first, count: int) {
			if len(patches) == 0 do return
			t := &r.terrain
			gpu.draw_indexed_u16(n.draw, {buffers = {frame, view, gpu.upload_slice(patches)}, textures = {t.heights, t.albedos, t.normals}, samplers = {r.sampler}},
				t.indices, count, len(patches), first)
		}
		gpu.begin_render("relief", n.colors, n.heights, more_colors = {n.normals}, layer = n.chosen)
		draw(n, r, frame, b, n.casters.whole[:], 0, t.index_count)
		for q, i in n.casters.quarters do draw(n, r, frame, b, q[:], i * t.index_count / 4, t.index_count / 4)
		gpu.end_render()
	}
	defer {
		n.turn += 1
		n.constants = relief_constants(n, camera, 0)
	}
	if !n.bounces do return
	n.rays = max(8, int(f64(n.quality.probe_rays) * r.work))
	// Short of time, it takes twice as long to follow a change.
	if r.work <= 0.5 && !n.fresh && !n.must && n.turn % 2 == 1 do return

	maps := r.shadows.maps.native != nil ? r.shadows.maps : r.sky_light.mirror
	light :: proc(n: ^Indirect, r: ^Renderer, frame, air, shadows, relief: gpu.Buffer_Slice, maps: gpu.Texture) {
		a := &r.atmosphere
		buffers: [dynamic; 6]gpu.Buffer_Slice
		textures: [dynamic; 12]gpu.Texture
		append(&buffers, frame, air, relief, shadows)
		append(&textures, n.heights, n.colors, n.normals, maps, a.transmittance, a.irradiance, n.probes[0], n.probes[1], n.probes[2])
		if r.settings.weather {
			append(&buffers, r.weather.constants)
			append(&textures, r.clouds.depths, r.weather.map_)
		}
		append(&buffers, gpu.Buffer_Slice{buffer = r.sky_light.harmonics})
		append(&textures, n.light)
		gpu.dispatch(n.light_ground, {buffers[:], textures[:], {r.sampler, r.tiling}}, {RELIEF_SIZE / 8, RELIEF_SIZE / 8, 1})
	}
	probe :: proc(n: ^Indirect, r: ^Renderer, frame, air, shadows, relief: gpu.Buffer_Slice) {
		size := (n.quality.probes + 3) / 4
		gpu.dispatch(n.renew_probes, {{frame, air, relief, shadows, {buffer = r.sky_light.harmonics}},
			{n.heights, r.sky_light.around, n.light, n.probes[0], n.probes[1], n.probes[2]}, {r.sampler, r.tiling}}, {size, size, 1})
	}
	// The nearest ones have their turn the most often.
	ORDER := [?]int{0, 1, 0, 2, 0, 1, 0, 3, 0, 1, 0, 2, 0, 1, 0, 4}
	rounds := n.fresh ? 3 : 1 // three bounces at once, when there is nothing yet
	gpu.begin_compute("indirect light")
	for round in 0 ..< rounds {
		levels: [dynamic; RELIEF_MAPS]int
		if n.fresh do for i in 0 ..< RELIEF_MAPS do append(&levels, i)
		else {
			append(&levels, ORDER[n.round % len(ORDER)])
			if n.must && levels[0] != n.chosen do append(&levels, n.chosen)
		}
		for i in levels do light(n, r, frame, air, shadows, relief_constants(n, camera, i), maps)
		grids: [dynamic; PROBE_GRIDS]int
		if n.fresh do for i in 0 ..< PROBE_GRIDS do append(&grids, i)
		else do append(&grids, min(ORDER[(n.round + 1) % len(ORDER)], PROBE_GRIDS - 1))
		for i in grids {
			probe(n, r, frame, air, shadows, relief_constants(n, camera, i))
			if round == rounds - 1 do n.eyes[i], n.known[i] = camera, true
		}
	}
	gpu.end_compute()
	ready := true
	for v, i in n.views do ready &= v.drawn || RELIEF_RADIUS[i] < n.speed * 0.5
	if ready do n.fresh = false
	n.round += 1
}
