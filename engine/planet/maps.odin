// Height maps laid over the planet.
package planet

import "core:math"
import "core:math/linalg"

MAX_MAPS :: 16

// Where a height map lies and how its values become metres.
Placement :: struct {
	center:    [3]f64, // direction from the planet's centre
	north:     [3]f64, // roughly where the top of the picture points; zero means the pole
	size:      f64,    // width on the ground in metres; pixels are square
	low, high: f64,    // metres above sea level for the values 0 and 1
	fade:      f64,    // share of the half width that blends into the ground around it
	detail:    f64,    // roughness added below the size of a pixel; 1 is natural, 0 is none
}

DEFAULT_PLACEMENT :: Placement{size = 10_000, high = 2600, fade = 0.15, detail = 1}

// Must match Height_Map in shaders/planet.slang.
Height_Map :: struct {
	origin: [4]i32, // xyz: centre at sea level in fixed point, w: offset of the values in words
	east:   [4]f32, // xyz: unit vector, w: half the size along it (m)
	south:  [4]f32, // xyz: unit vector, w: half the size along it (m)
	scale:  [4]f32, // x: metres for 0, y: metres from 0 to 1, z: pixels per metre, w: width of the fade (m)
	pixels: [4]i32, // xy: size, z: number of mips, w: bits per value, 16 or 32
	detail: [4]f32, // x: roughness, y: octaves whose detail one pixel can hold
	layers: [4]i32, // offsets in words, 0 for none. x: water level, y: cover, z: flow
}

// What a world knows about its ground beside the height. The water level has the
// size and scale of the heights and lies below the ground where it is dry. Cover
// (forest, moisture, cold, sand) and flow (east, south, roughness, waves) have
// four 8-bit channels and half the size.
Layer :: enum {
	Level,
	Cover,
	Flow,
}

// What the ground is made of. The zero value has no ground but the sea floor.
Ground :: struct {
	radius:     f64,
	procedural: bool, // off leaves only the maps, in an endless sea
	maps:       []Height_Map, // later ones lie on top
	values:     []u32, // heights and layers of all maps with their mips
	water:      bool, // the sea floor is visible, under water
}

// Sea floor where nothing else is.
EMPTY_GROUND :: -60.0

// Number of 32-bit words a map and its mips take; `bits` is 8 for four channels.
map_words :: proc(width, height, bits: int) -> (words, mips: int) {
	w, h := width, height
	for {
		mips += 1
		words += bits == 16 ? (w * h + 1) / 2 : w * h
		if min(w, h) < 8 do return
		w, h = (w + 1) / 2, (h + 1) / 2
	}
}

// Describes a map whose values start at word `offset`. `problem` is empty when it fits.
place_map :: proc(radius: f64, p: Placement, width, height, bits, offset: int) -> (m: Height_Map, problem: string) {
	up := linalg.normalize(p.center)
	north := p.north if p.north != {} else [3]f64{0, 0, 1}
	east := linalg.cross(north, up)
	if linalg.length(east) < 1e-6 do east = linalg.cross([3]f64{0, 1, 0}, up)
	east = linalg.normalize(east)
	south := linalg.cross(east, up)
	half := [2]f64{p.size / 2, p.size / 2 * f64(height) / f64(width)}
	top := max(p.low, p.high)
	switch {
	case !(p.size >= 1) || 2 * max(half.x, half.y) > 2_000_000: return {}, "the size must be between 1 m and 2000 km"
	case !(top <= MAX_HEIGHT) || !(min(p.low, p.high) >= -11_000): return {}, "heights must lie between -11000 m and 9000 m"
	}
	pixel := p.size / f64(width)
	origin, _ := split_position(up * radius)
	_, mips := map_words(width, height, bits)
	m = {
		origin = {origin.x, origin.y, origin.z, i32(offset)},
		east   = {f32(east.x), f32(east.y), f32(east.z), f32(half.x)},
		south  = {f32(south.x), f32(south.y), f32(south.z), f32(half.y)},
		scale  = {f32(p.low), f32(p.high - p.low), f32(1 / pixel), f32(max(clamp(p.fade, 0, 1) * min(half.x, half.y), 1e-3))},
		pixels = {i32(width), i32(height), i32(mips), i32(bits)},
		// Octave i is 2^(22 - i) m wide and needs two pixels.
		detail = {f32(p.detail), f32(math.round(22 - math.log2(pixel))), 0, 0},
	}
	return
}

// Fills the mips after the full-size values. Each is half the size of the last.
build_map_mips :: proc(m: Height_Map, values: []u32) {
	build_mips(values, int(m.origin.w), int(m.pixels.x), int(m.pixels.y), int(m.pixels.w))
	if m.layers.x > 0 do build_mips(values, int(m.layers.x), int(m.pixels.x), int(m.pixels.y), int(m.pixels.w))
	for at in ([2]i32{m.layers.y, m.layers.z}) {
		if at > 0 do build_mips(values, int(at), int(m.pixels.x) / 2, int(m.pixels.y) / 2, 8)
	}
}

@(private)
build_mips :: proc(values: []u32, offset, width, height, bits: int) {
	at, w, h := offset, width, height
	_, mips := map_words(w, h, bits)
	for _ in 1 ..< mips {
		words := bits == 16 ? (w * h + 1) / 2 : w * h
		nw, nh := (w + 1) / 2, (h + 1) / 2
		next := at + words
		if bits == 8 {
			from, to := values[at:], values[next:]
			for y in 0 ..< nh do for x in 0 ..< nw {
				a, b := y * 2 * w, min(y * 2 + 1, h - 1) * w
				l, r := x * 2, min(x * 2 + 1, w - 1)
				// Two channels at a time, sixteen bits apart.
				even, odd: u32 = 0x0002_0002, 0x0002_0002
				for v in ([4]u32{from[a + l], from[a + r], from[b + l], from[b + r]}) {
					even += v & 0x00ff_00ff
					odd += v >> 8 & 0x00ff_00ff
				}
				to[y * nw + x] = even >> 2 & 0x00ff_00ff | (odd >> 2 & 0x00ff_00ff) << 8
			}
		} else if bits == 16 {
			from, to := ([^]u16)(raw_data(values[at:])), ([^]u16)(raw_data(values[next:]))
			for y in 0 ..< nh do for x in 0 ..< nw {
				a, b := y * 2 * w, min(y * 2 + 1, h - 1) * w
				l, r := x * 2, min(x * 2 + 1, w - 1)
				to[y * nw + x] = u16((u32(from[a + l]) + u32(from[a + r]) + u32(from[b + l]) + u32(from[b + r]) + 2) / 4)
			}
		} else {
			from, to := ([^]f32)(raw_data(values[at:])), ([^]f32)(raw_data(values[next:]))
			for y in 0 ..< nh do for x in 0 ..< nw {
				a, b := y * 2 * w, min(y * 2 + 1, h - 1) * w
				l, r := x * 2, min(x * 2 + 1, w - 1)
				to[y * nw + x] = (from[a + l] + from[a + r] + from[b + l] + from[b + r]) / 4
			}
		}
		at, w, h = next, nw, nh
	}
}

// Everything below must stay identical to shaders/planet.slang.

@(private)
Map_Point :: struct {
	cell:   [2]i32, // pixel at full size
	rest:   [2]f32, // the way to the next one
	weight: f32,    // 0 outside the map, 1 where it covers everything
}

@(private)
map_point :: proc "contextless" (m: ^Height_Map, origin: [3]i32, local: [3]f32) -> (p: Map_Point) {
	// Far away the difference would not fit in 32 bits.
	about := [3]f32{f32(origin.x), f32(origin.y), f32(origin.z)}
	center := [3]f32{f32(m.origin.x), f32(m.origin.y), f32(m.origin.z)}
	if linalg.dot(about, center) < 0.8 * linalg.dot(center, center) do return
	d := origin - m.origin.xyz
	base := [3]f32{f32(d.x), f32(d.y), f32(d.z)} / UNITS
	at := [2]f32{linalg.dot(base, m.east.xyz), linalg.dot(base, m.south.xyz)}
	step := [2]f32{linalg.dot(local, m.east.xyz), linalg.dot(local, m.south.xyz)}
	half := [2]f32{m.east.w, m.south.w}
	inside := half - linalg.abs(at + step)
	edge := min(inside.x, inside.y)
	if edge <= 0 do return
	p.weight = smoothstep(0, m.scale.w, edge)
	// The part all points of a patch share is split off first, so rounding
	// moves the patch by a hair instead of roughening it.
	whole := (at + half) * m.scale.z - 0.5
	floor := [2]f32{math.floor(whole.x), math.floor(whole.y)}
	p.cell = {i32(floor.x), i32(floor.y)}
	p.rest = whole - floor + step * m.scale.z
	return
}

@(private)
map_value :: #force_inline proc "contextless" (g: ^Ground, m: ^Height_Map, at: i32, size: [2]i32, x, y: i32) -> f32 {
	i := clamp(y, 0, size.y - 1) * size.x + clamp(x, 0, size.x - 1)
	if m.pixels.w == 16 {
		word := g.values[at + i / 2]
		return f32(i & 1 == 0 ? word & 0xffff : word >> 16) * (1.0 / 65535.0)
	}
	return transmute(f32)g.values[at + i]
}

// Smooth curve through the four values around a point (Catmull-Rom).
@(private)
cubic :: #force_inline proc "contextless" (a, b, c, d, t: f32) -> f32 {
	return b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)))
}

@(private)
map_height :: proc "contextless" (g: ^Ground, m: ^Height_Map, p: Map_Point, octaves: int) -> f32 {
	mip := clamp(i32(m.detail.y) - i32(octaves), 0, m.pixels.z - 1)
	at, size := m.origin.w, m.pixels.xy
	for _ in 0 ..< mip {
		at += m.pixels.w == 16 ? (size.x * size.y + 1) / 2 : size.x * size.y
		size = (size + 1) / 2
	}
	shift := uint(mip)
	mask := i32(1) << shift - 1
	left := p.cell & mask
	f := ([2]f32{f32(left.x), f32(left.y)} + p.rest + 0.5) / f32(i32(1) << shift) - 0.5
	floor := [2]f32{math.floor(f.x), math.floor(f.y)}
	f -= floor
	x := (p.cell.x >> shift) + i32(floor.x)
	y := (p.cell.y >> shift) + i32(floor.y)
	rows: [4]f32
	for &row, k in rows {
		r := y + i32(k) - 1
		row = cubic(map_value(g, m, at, size, x - 1, r), map_value(g, m, at, size, x, r),
		            map_value(g, m, at, size, x + 1, r), map_value(g, m, at, size, x + 2, r), f.x)
	}
	return m.scale.x + m.scale.y * cubic(rows[0], rows[1], rows[2], rows[3], f.y)
}

// Roughness for the octaves that are finer than the map.
@(private)
map_detail :: proc "contextless" (m: ^Height_Map, origin: [3]i32, local: [3]f32, octaves: int) -> (sum: f32) {
	if m.detail.x <= 0 do return
	for i in max(int(m.detail.y) - 1, 0) ..< min(octaves, MAX_OCTAVES) {
		sum += DETAIL * f32(i32(1) << uint(max(22 - i, 0))) * octave(origin, local, i, 97)
	}
	return sum * m.detail.x
}

// Height of detail relative to its width.
DETAIL :: 0.012

// Level of the water, between the pixels on straight lines: curves would swing
// over the level of a lake at its shore.
@(private)
map_level :: proc "contextless" (g: ^Ground, m: ^Height_Map, p: Map_Point) -> f32 {
	at, size, x, y := m.layers.x, m.pixels.xy, p.cell.x, p.cell.y
	rest := p.rest - {math.floor(p.rest.x), math.floor(p.rest.y)}
	x += i32(math.floor(p.rest.x))
	y += i32(math.floor(p.rest.y))
	top := math.lerp(map_value(g, m, at, size, x, y), map_value(g, m, at, size, x + 1, y), rest.x)
	low := math.lerp(map_value(g, m, at, size, x, y + 1), map_value(g, m, at, size, x + 1, y + 1), rest.x)
	return m.scale.x + m.scale.y * math.lerp(top, low, rest.y)
}

// Whether a map puts water on ground within `reach` metres of a direction, as
// far as ground with `octaves` octaves can show it.
@(private)
maps_wet :: proc(g: ^Ground, direction: [3]f64, reach: f64, octaves: int) -> bool {
	STEPS :: 24
	origin, rest := split_position(direction * g.radius)
	for &m in g.maps {
		if m.layers.x == 0 do continue
		middle := map_point_unbounded(&m, origin, rest)
		half := [2]f32{m.east.w, m.south.w} + f32(reach)
		if abs(middle.x) > half.x || abs(middle.y) > half.y do continue
		mip := clamp(i32(m.detail.y) - i32(octaves), 0, m.pixels.z - 1)
		skip: i32
		size := m.pixels.xy
		for _ in 0 ..< mip {
			skip += m.pixels.w == 16 ? (size.x * size.y + 1) / 2 : size.x * size.y
			size = (size + 1) / 2
		}
		pixels := m.scale.z / f32(i32(1) << uint(mip))
		for y in 0 ..= STEPS do for x in 0 ..= STEPS {
			at := middle + (([2]f32{f32(x), f32(y)} / STEPS) * 2 - 1) * f32(reach) + {m.east.w, m.south.w}
			px, py := i32(at.x * pixels), i32(at.y * pixels)
			if px < 0 || py < 0 || px >= size.x || py >= size.y do continue
			if map_value(g, &m, m.layers.x + skip, size, px, py) > map_value(g, &m, m.origin.w + skip, size, px, py) do return true
		}
	}
	return false
}

// Metres east and south of the middle of the map.
@(private)
map_point_unbounded :: proc "contextless" (m: ^Height_Map, origin: [3]i32, local: [3]f32) -> [2]f32 {
	about := [3]f32{f32(origin.x), f32(origin.y), f32(origin.z)}
	center := [3]f32{f32(m.origin.x), f32(m.origin.y), f32(m.origin.z)}
	if linalg.dot(about, center) < 0.8 * linalg.dot(center, center) do return 1e30
	d := origin - m.origin.xyz
	v := [3]f32{f32(d.x), f32(d.y), f32(d.z)} / UNITS + local
	return {linalg.dot(v, m.east.xyz), linalg.dot(v, m.south.xyz)}
}

// Level of the water at a position, in metres above the sea. It is below the
// ground where there is no water; the sea lies under everything.
water_level :: proc "contextless" (g: ^Ground, position: [3]f64) -> f64 {
	origin, rest := split_position(linalg.normalize(position) * g.radius)
	level: f32 = 0
	for &m in g.maps {
		p := map_point(&m, origin, rest)
		if p.weight <= 0 do continue
		level = math.lerp(level, m.layers.x > 0 ? map_level(g, &m, p) : 0, p.weight)
	}
	return f64(level)
}
