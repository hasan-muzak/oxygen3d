package render

import "../gpu"
import "../landscape"
import "../planet"
import "../profile"
import "core:math"
import "core:math/linalg"
import "core:mem"

// A landscape that can be shaped while it is seen. It is the last of the height maps: its heights lie in memory that the CPU
// and the GPU share, and after a change only the tiles that touch it are made again.
Shown_Landscape :: struct {
	ground:  ^landscape.Landscape, // owned by the caller
	signs:   landscape.Signs,
	climate: landscape.Climate,
	maps:    ^Maps,
	number:  int, // among the maps
	water:   bool, // where water runs is out of date
}

// Adds a landscape to maps that hold nothing else. `maps` must stay where it is.
show_landscape :: proc(maps: ^Maps, ground: ^landscape.Landscape, climate: landscape.Climate, center: [3]f64, fade := 0.1, detail := 1.0) -> (s: ^Shown_Landscape, problem: string) {
	n := ground.size
	place := planet.Placement{center = center, size = f64(n) * ground.spacing, low = 0, high = 1, fade = fade, detail = detail}
	m: planet.Height_Map
	m, problem = planet.place_map(EARTH_RADIUS, place, n, n, 32, 0)
	if problem != "" do return
	heights, _ := planet.map_words(n, n, 32)
	half, _ := planet.map_words(n / 2, n / 2, 8)
	m.cover = {i32(heights), i32(heights + half), 0, 0}
	maps.values = gpu.create_buffer("landscape", (heights + 2 * half) * 4, true)
	append(&maps.list, m)
	s = new(Shown_Landscape)
	s^ = {ground = ground, signs = landscape.make_signs(ground), climate = climate, maps = maps, number = len(maps.list) - 1}
	landscape.find_water(&s.signs, ground)
	landscape.take_changed(ground)
	copy_landscape(s, landscape.whole(ground))
	return
}

hide_landscape :: proc(s: ^Shown_Landscape) {
	if s == nil do return
	landscape.destroy_signs(&s.signs)
	free(s)
}

@(private)
copy_landscape :: proc(s: ^Shown_Landscape, area: landscape.Region) -> landscape.Region {
	l := s.ground
	m := &s.maps.list[s.number]
	values := map_values(s.maps)
	for y in area.low.y ..< area.high.y {
		mem.copy(&values[int(m.origin.w) + y * l.size + area.low.x], &l.height[y * l.size + area.low.x], (area.high.x - area.low.x) * 4)
	}
	seen := landscape.find_signs(&s.signs, l, s.climate, area)
	low, high := seen.low / 2, seen.high / 2
	for y in low.y ..< high.y {
		at := y * s.signs.size + low.x
		mem.copy(&values[int(m.cover.x) + at], &s.signs.cover[at], (high.x - low.x) * 4)
		mem.copy(&values[int(m.cover.y) + at], &s.signs.marks[at], (high.x - low.x) * 4)
	}
	planet.build_mips(values, int(m.origin.w), l.size, l.size, 32, area.low, area.high)
	planet.build_mips(values, int(m.cover.x), s.signs.size, s.signs.size, 8, low, high)
	planet.build_mips(values, int(m.cover.y), s.signs.size, s.signs.size, planet.MARKS, low, high)
	return seen
}

// Shows what has changed. Call once per frame, before `render`. `done` when a stroke has ended: then water finds its new way.
update_landscape :: proc(r: ^Renderer, s: ^Shown_Landscape, done: bool) {
	area := landscape.take_changed(s.ground)
	if !landscape.is_empty(area) {
		profile.zone("landscape change")
		s.water = true
		refresh_ground(r, s, copy_landscape(s, area))
	}
	if done && s.water {
		profile.zone("landscape water")
		s.water = false
		landscape.find_water(&s.signs, s.ground)
		refresh_ground(r, s, copy_landscape(s, landscape.whole(s.ground)))
	}
}

@(private)
refresh_ground :: proc(r: ^Renderer, s: ^Shown_Landscape, area: landscape.Region) {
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
