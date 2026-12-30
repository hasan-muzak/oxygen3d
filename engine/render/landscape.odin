package render

import "../gpu"
import "../landscape"
import "../planet"
import "../profile"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"

// A landscape that can be shaped while it is seen. It is the last of the height maps: its heights lie in memory that the CPU
// and the GPU share, and after a change only the tiles that touch it are made again.
Shown_Landscape :: struct {
	ground:  ^landscape.Landscape, // owned by the caller
	signs:   landscape.Signs,
	maps:    ^Maps,
	number:  int, // among the maps
	water:   bool, // where water runs is out of date
	job:     ^Water_Job, // looks for its new way
	blocks:  [dynamic][2]int, // where signs have to be found again
	shown:   int, // so many of them are done
	windows: ^Windows, // nil when all samples are in memory
}

// Water needs up to a second on large landscapes, so another thread looks for its way, in a copy of the heights.
@(private)
Water_Job :: struct {
	worker:          ^thread.Thread,
	low, flow, lake: []f32,
	size:            int,
	wide:            f64,
	done:            bool,
	again:           bool, // the land has changed meanwhile
}

// Half as many samples along the blocks in which signs are found again.
@(private)
SIGN_BLOCK :: 64
// Milliseconds a frame may spend on that.
@(private)
SIGN_TIME :: 1.0

// Adds a landscape to maps that hold nothing else. `maps` must stay where it is.
show_landscape :: proc(maps: ^Maps, ground: ^landscape.Landscape, center: [3]f64, fade := 0.1, detail := 1.0, source: ^landscape.Source = nil) -> (s: ^Shown_Landscape, problem: string) {
	n := ground.size
	place := planet.Placement{center = center, size = f64(n) * ground.spacing, low = 0, high = 1, fade = fade, detail = detail}
	m: planet.Height_Map
	m, problem = planet.place_map(EARTH_RADIUS, place, n, n, 32, 0)
	if problem != "" do return
	heights, _ := planet.map_words(n, n, 32)
	half, _ := planet.map_words(n / 2, n / 2, 8)
	m.cover = {i32(heights), i32(heights + half), 0, 0}
	first := heights + 2 * half
	_, _, words := window_words()
	levels := source == nil ? 0 : window_levels(source)
	if first + levels * 2 * words > int(max(i32)) do return nil, "the landscape has too many samples"
	maps.values = gpu.create_buffer("landscape", (first + levels * 2 * words) * 4, true)
	append(&maps.list, m)
	// Squares lie far below the ground until they are filled.
	for _ in 0 ..< levels do append(&maps.list, planet.Height_Map{origin = {0, 0, max(i32), 0}, scale = {0, 1, 1, 1}, pixels = {1, 1, 1, 32}})
	s = new(Shown_Landscape)
	s^ = {ground = ground, signs = landscape.make_signs(ground), maps = maps, number = len(maps.list) - 1 - levels}
	if levels > 0 do s.windows = new_clone(Windows{source = source, first = first, words = words, when_ = time.tick_now()})
	landscape.find_water(&s.signs, ground)
	landscape.take_changed(ground)
	copy_landscape(s, landscape.whole(ground))
	return
}

hide_landscape :: proc(s: ^Shown_Landscape) {
	if s == nil do return
	if s.windows != nil {
		free_window_job(s.windows)
		free(s.windows)
	}
	free_water(s)
	delete(s.blocks)
	landscape.destroy_signs(&s.signs)
	free(s)
}

@(private)
copy_landscape :: proc(s: ^Shown_Landscape, area: landscape.Region, heights := true) -> landscape.Region {
	l := s.ground
	m := &s.maps.list[s.number]
	values := map_values(s.maps)
	if heights do for y in area.low.y ..< area.high.y {
		mem.copy(&values[int(m.origin.w) + y * l.size + area.low.x], &l.height[y * l.size + area.low.x], (area.high.x - area.low.x) * 4)
	}
	seen := landscape.find_signs(&s.signs, l, area)
	low, high := seen.low / 2, seen.high / 2
	for y in low.y ..< high.y {
		at := y * s.signs.size + low.x
		mem.copy(&values[int(m.cover.x) + at], &s.signs.cover[at], (high.x - low.x) * 4)
		mem.copy(&values[int(m.cover.y) + at], &s.signs.marks[at], (high.x - low.x) * 4)
	}
	if heights do planet.build_mips(values, int(m.origin.w), l.size, l.size, 32, area.low, area.high)
	planet.build_mips(values, int(m.cover.x), s.signs.size, s.signs.size, 8, low, high)
	planet.build_mips(values, int(m.cover.y), s.signs.size, s.signs.size, planet.MARKS, low, high)
	return seen
}

// Shows what has changed. Call once per frame, before `render`. `done` when a stroke has ended: then water looks for its new way,
// which is seen some frames later.
update_landscape :: proc(r: ^Renderer, s: ^Shown_Landscape, done: bool, position := [3]f64{}) {
	if position != {} do update_windows(r, s, position)
	area := landscape.take_changed(s.ground)
	if !landscape.is_empty(area) {
		profile.zone("landscape change")
		s.water = true
		refresh_ground(r, s, copy_landscape(s, area))
	}
	if s.job != nil && sync.atomic_load(&s.job.done) do take_water(s)
	if done && s.water && s.job == nil do start_water(s)
	else if done && s.water do s.job.again = true
	if s.shown < len(s.blocks) {
		profile.zone("landscape signs")
		start := time.tick_now()
		for s.shown < len(s.blocks) && time.duration_milliseconds(time.tick_since(start)) < SIGN_TIME {
			copy_landscape(s, block_region(s, s.blocks[s.shown]), false)
			s.shown += 1
		}
		// All of it at once, or tiles at the borders of blocks would be made again and again.
		if s.shown == len(s.blocks) {
			for b in s.blocks do refresh_ground(r, s, block_region(s, b))
			clear(&s.blocks)
			s.shown = 0
		}
	}
}

// Waits for everything that is still looked for, such as before a picture.
finish_landscape :: proc(r: ^Renderer, s: ^Shown_Landscape) {
	update_landscape(r, s, true)
	for s.job != nil || len(s.blocks) > 0 {
		if s.job != nil do thread.join(s.job.worker)
		update_landscape(r, s, false)
	}
}

// After the climate has been changed.
climate_changed :: proc(s: ^Shown_Landscape) {
	clear(&s.blocks)
	s.shown = 0
	n := (s.signs.size + SIGN_BLOCK - 1) / SIGN_BLOCK
	for y in 0 ..< n do for x in 0 ..< n do append(&s.blocks, [2]int{x, y})
}

@(private)
block_region :: proc(s: ^Shown_Landscape, b: [2]int) -> landscape.Region {
	return landscape.overlap({b * SIGN_BLOCK * 2, (b + 1) * SIGN_BLOCK * 2}, landscape.whole(s.ground))
}

@(private)
start_water :: proc(s: ^Shown_Landscape) {
	s.water = false
	j := new(Water_Job)
	j.size, j.wide = s.signs.size, s.ground.spacing * 2
	j.low, j.flow, j.lake = slice.clone(s.signs.low), make([]f32, j.size * j.size), make([]f32, j.size * j.size)
	s.job = j
	j.worker = thread.create_and_start_with_poly_data(j, proc(j: ^Water_Job) {
		landscape.water_ways(j.low, j.size, j.wide, j.flow, j.lake)
		sync.atomic_store(&j.done, true)
	}, context)
}

@(private)
free_water :: proc(s: ^Shown_Landscape) {
	j := s.job
	if j == nil do return
	thread.join(j.worker)
	thread.destroy(j.worker)
	delete(j.low)
	delete(j.flow)
	delete(j.lake)
	free(j)
	s.job = nil
}

// Only blocks in which water runs otherwise than before are shown again.
@(private)
take_water :: proc(s: ^Shown_Landscape) {
	j, n := s.job, s.signs.size
	again := j.again
	for by in 0 ..< (n + SIGN_BLOCK - 1) / SIGN_BLOCK do next: for bx in 0 ..< (n + SIGN_BLOCK - 1) / SIGN_BLOCK {
		for y in by * SIGN_BLOCK ..< min((by + 1) * SIGN_BLOCK, n) do for x in bx * SIGN_BLOCK ..< min((bx + 1) * SIGN_BLOCK, n) {
			k := y * n + x
			if j.flow[k] == s.signs.flow[k] && j.lake[k] == s.signs.lake[k] do continue
			if !slice.contains(s.blocks[s.shown:], [2]int{bx, by}) do append(&s.blocks, [2]int{bx, by})
			continue next
		}
	}
	s.signs.flow, j.flow = j.flow, s.signs.flow
	s.signs.lake, j.lake = j.lake, s.signs.lake
	free_water(s)
	if again do start_water(s)
}

@(private)
refresh_ground :: proc(r: ^Renderer, s: ^Shown_Landscape, area: landscape.Region) {
	if s.windows != nil do for &v in s.windows.levels do v.stale = true // they are made from this
	middle := (linalg.to_f64(area.low) + linalg.to_f64(area.high)) / 2 * s.ground.spacing
	radius := linalg.length(linalg.to_f64(area.high - area.low)) / 2 * s.ground.spacing + 3 * s.ground.spacing
	at := linalg.normalize(landscape_position(s, middle))
	planet.refresh(&r.terrain.planet, at, radius)
	if r.settings.scatter do scatter_refresh(&r.scatter, &r.terrain, at, radius)
}

// Between places on the planet, of any height, and metres from the first corner of the landscape.
landscape_place :: proc(s: ^Shown_Landscape, position: [3]f64) -> [2]f64 {
	m := &s.maps.list[s.number]
	d := linalg.normalize(position) * EARTH_RADIUS - linalg.to_f64(m.origin.xyz) / planet.UNITS
	return {linalg.dot(d, linalg.to_f64(m.east.xyz)), linalg.dot(d, linalg.to_f64(m.south.xyz))} + f64(m.east.w) - s.ground.spacing / 2
}

// At height zero.
landscape_position :: proc(s: ^Shown_Landscape, place: [2]f64) -> [3]f64 {
	m := &s.maps.list[s.number]
	p := place - f64(m.east.w) + s.ground.spacing / 2
	center := linalg.to_f64(m.origin.xyz) / planet.UNITS
	flat := linalg.to_f64(m.east.xyz) * p.x + linalg.to_f64(m.south.xyz) * p.y
	// The map lies flat on the planet, which falls away below it.
	up := linalg.normalize(center)
	return linalg.normalize(up * math.sqrt(max(EARTH_RADIUS * EARTH_RADIUS - linalg.dot(p, p), 0)) + flat) * EARTH_RADIUS
}

// What the ground is at a place, for steps, wheels, plants, sounds and tools. Known to the CPU, without waiting for the GPU.
Ground_Answer :: struct {
	height: f64, // metres above zero, as it is drawn
	normal: [3]f64,
	slope:  f32, // degrees
	layers: [MAX_LAYERS]f32, // shares of the auto material, together 1; without the frayed borders that are drawn
	layer:  int, // the strongest
	place:  landscape.Place,
}

ask_ground :: proc(s: ^Shown_Landscape, ground: ^planet.Ground, m: ^Material, position: [3]f64) -> (a: Ground_Answer) {
	up := linalg.normalize(position)
	east := linalg.normalize(linalg.cross(abs(up.z) < 0.9 ? [3]f64{0, 0, 1} : [3]f64{1, 0, 0}, up))
	north := linalg.cross(up, east)
	at :: proc(g: ^planet.Ground, p: [3]f64) -> f64 { return planet.ground_height(g, linalg.normalize(p)) }
	foot := up * EARTH_RADIUS
	a.height = at(ground, foot)
	STEP :: 0.5
	de := (at(ground, foot + east * STEP) - at(ground, foot - east * STEP)) / (2 * STEP)
	dn := (at(ground, foot + north * STEP) - at(ground, foot - north * STEP)) / (2 * STEP)
	a.normal = linalg.normalize(up - east * de - north * dn)
	a.slope = f32(math.to_degrees(math.acos(clamp(linalg.dot(a.normal, up), 0, 1))))
	a.place = landscape.place_at(&s.signs, s.ground, landscape_place(s, position))
	if m == nil do return
	pole := [3]f64{0, 0, up.z < 0 ? -1 : 1}
	shade := f32(linalg.dot(a.normal, linalg.normalize(pole - up * linalg.dot(pole, up) + 1e-6)))
	p := &a.place
	a.layers = ground_layers(m, {.Slope = a.slope, .Height = f32(a.height), .Forest = p.forest, .Moisture = p.wet, .Cold = p.cold, .Sand = p.sand, .Hollow = p.hollow, .Flow = p.flow, .Shade = shade})
	if share := f32(p.paint.amount) / 255; share > 0 && int(p.paint.kind) < MAX_LAYERS {
		for &x in a.layers do x *= 1 - share
		a.layers[p.paint.kind] += share
	}
	for x, i in a.layers do if x > a.layers[a.layer] do a.layer = i
	return
}

// Where a straight line in space meets the ground of the landscape.
raycast_ground :: proc(s: ^Shown_Landscape, ground: ^planet.Ground, from, to: [3]f64) -> (position: [3]f64, hit: bool) {
	flat :: proc(s: ^Shown_Landscape, p: [3]f64) -> [3]f64 {
		at := landscape_place(s, p)
		return {at.x, at.y, linalg.length(p) - EARTH_RADIUS}
	}
	above :: proc(g: ^planet.Ground, p: [3]f64) -> f64 { return linalg.length(p) - EARTH_RADIUS - planet.ground_height(g, linalg.normalize(p)) }
	// The planet is round: over pieces of this length, a line bends away from it by less than a centimetre.
	PIECE :: 500.0
	pieces := clamp(int(linalg.length(to - from) / PIECE) + 1, 1, 4096)
	for i in 0 ..< pieces {
		a, b := math.lerp(from, to, f64(i) / f64(pieces)), math.lerp(from, to, f64(i + 1) / f64(pieces))
		share := landscape.raycast(s.ground, flat(s, a), flat(s, b)) or_continue
		// What is drawn is finer than the samples: look for it around this place.
		way := linalg.length(b - a)
		reach := min(4 * s.ground.spacing / way, 1)
		low, high := max(share - reach, 0), min(share + reach, 1)
		STEPS :: 32
		last := low
		for k in 0 ..= STEPS {
			t := math.lerp(low, high, f64(k) / STEPS)
			if above(ground, math.lerp(a, b, t)) > 0 {
				last = t
				continue
			}
			for _ in 0 ..< 24 {
				middle := (last + t) / 2
				if above(ground, math.lerp(a, b, middle)) > 0 do last = middle
				else do t = middle
			}
			return math.lerp(a, b, t), true
		}
		return math.lerp(a, b, share), true
	}
	return
}

// Lets a body look like the ground where it goes into it, up to `width` metres. Call again after either has moved.
rest_on_ground :: proc(s: ^Shown_Landscape, ground: ^planet.Ground, m: ^Material, b: ^Body, width: f32) {
	a := ask_ground(s, ground, m, b.place)
	b.soil = {width = width, up = a.normal, place = linalg.normalize(b.place) * (EARTH_RADIUS + a.height)}
	if m != nil do for share, k in a.layers do b.soil.color += m.layers[k].average.rgb * share
	else do b.soil.color = {0.12, 0.1, 0.07}
}
