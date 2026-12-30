package planet

import "core:math"
import "core:math/linalg"

UNITS       :: 256.0 // fixed-point units per metre
MAX_OCTAVES :: 23
// Ridge octaves only ever add height. Without this share of the missing ones,
// mountains would be metres lower from afar and would grow as the camera comes
// closer. Measured as the best fit at every level of detail.
RIDGE_REST  :: 0.6

@(private)
hash3 :: #force_inline proc "contextless" (c: [3]i32, seed: u32) -> u32 {
	h := u32(c.x) * 0x8da6b343 ~ u32(c.y) * 0xd8163841 ~ u32(c.z) * 0xcb1ab31f ~ seed * 0x9e3779b9
	h ~= h >> 15; h *= 0x2c1b3c6d
	h ~= h >> 12; h *= 0x297a2d39
	h ~= h >> 15
	return h
}

@(private)
corner :: #force_inline proc "contextless" (c: [3]i32, f: [3]f32, seed: u32) -> f32 {
	h := hash3(c, seed)
	g := [3]f32{f32(h & 1023), f32((h >> 10) & 1023), f32((h >> 20) & 1023)} * (2.0 / 1023.0) - 1
	return g.x * f.x + g.y * f.y + g.z * f.z
}

@(private)
noise :: proc "contextless" (cell: [3]i32, pos: [3]f32, seed: u32) -> f32 {
	fl := [3]f32{math.floor(pos.x), math.floor(pos.y), math.floor(pos.z)}
	c := cell + [3]i32{i32(fl.x), i32(fl.y), i32(fl.z)}
	f := pos - fl
	w := f * f * f * (f * (f * 6 - 15) + 10)
	at :: #force_inline proc "contextless" (c: [3]i32, f: [3]f32, x, y, z: i32, seed: u32) -> f32 {
		return corner(c + {x, y, z}, f - {f32(x), f32(y), f32(z)}, seed)
	}
	x00 := math.lerp(at(c, f, 0, 0, 0, seed), at(c, f, 1, 0, 0, seed), w.x)
	x10 := math.lerp(at(c, f, 0, 1, 0, seed), at(c, f, 1, 1, 0, seed), w.x)
	x01 := math.lerp(at(c, f, 0, 0, 1, seed), at(c, f, 1, 0, 1, seed), w.x)
	x11 := math.lerp(at(c, f, 0, 1, 1, seed), at(c, f, 1, 1, 1, seed), w.x)
	return math.lerp(math.lerp(x00, x10, w.y), math.lerp(x01, x11, w.y), w.z) * 1.4
}

@(private)
octave :: proc "contextless" (origin: [3]i32, local: [3]f32, i: int, seed: u32) -> f32 {
	shift := uint(30 - i)
	size := i32(1) << shift
	cell := [3]i32{origin.x >> shift, origin.y >> shift, origin.z >> shift}
	rest := [3]f32{f32(origin.x & (size - 1)), f32(origin.y & (size - 1)), f32(origin.z & (size - 1))}
	return noise(cell, (rest + local * UNITS) / f32(size), seed)
}

@(private)
smoothstep :: #force_inline proc "contextless" (a, b, x: f32) -> f32 {
	t := clamp((x - a) / (b - a), 0, 1)
	return t * t * (3 - 2 * t)
}

// Ground height in metres; what is negative is drawn as a plain at zero.
// Must stay identical to height_at() in shaders/planet.slang.
height_at :: proc "contextless" (g: ^Ground, origin: [3]i32, local: [3]f32, octaves: int) -> f32 {
	points: [MAX_MAPS]Map_Point
	bare: f32 = 1 // share of the ground no map covers
	first := 0 // the last one that hides those below
	for &m, i in g.maps {
		points[i] = map_point(&m, origin, local)
		bare *= 1 - points[i].weight
		if points[i].weight >= 1 do first = i
	}
	height: f32 = EMPTY_GROUND
	if g.procedural && bare > 0 do height = procedural_height(origin, local, octaves)
	for &m, i in g.maps {
		if i < first || points[i].weight <= 0 do continue
		over := map_height(g, &m, points[i], octaves) + map_detail(&m, origin, local, octaves)
		height = math.lerp(height, over, points[i].weight)
	}
	return height
}

@(private)
procedural_height :: proc "contextless" (origin: [3]i32, local: [3]f32, octaves: int) -> f32 {
	land, mountain, hill, mask: f32
	amp, ridge_amp, hill_amp, mask_amp, weight: f32 = 0.5, 0.5, 0.5, 0.6, 1
	for i in 0 ..< min(octaves, MAX_OCTAVES) {
		if i < 12 {
			land += amp * octave(origin, local, i, 11)
			amp *= 0.5
		}
		if i >= 2 && i < 8 {
			mask += mask_amp * octave(origin, local, i, 23)
			mask_amp *= 0.5
		}
		if i >= 8 {
			r := 1 - abs(octave(origin, local, i, 37))
			r *= r
			mountain += ridge_amp * r * weight
			weight = clamp(r * weight * 1.6, 0, 1)
			ridge_amp *= 0.5
		}
		if i >= 9 {
			hill += hill_amp * octave(origin, local, i, 53)
			hill_amp *= 0.48
		}
	}
	mountain += RIDGE_REST * 2 * ridge_amp * weight
	base := land * 5200 + 150
	inland := smoothstep(-100, 900, base)
	ranges := smoothstep(0.02, 0.42, mask) * inland
	ground := base < 0 ? base : base * 0.35
	return ground + ranges * mountain * 5200 + hill * math.lerp(f32(60), f32(260), ranges) * inland
}

// Splits a position on the sphere of height zero into fixed point plus remainder.
split_position :: proc "contextless" (p: [3]f64) -> (origin: [3]i32, rest: [3]f32) {
	for i in 0 ..< 3 {
		r := math.round(p[i] * UNITS)
		origin[i] = i32(r)
		rest[i] = f32(p[i] - r / UNITS)
	}
	return
}

// Full-detail ground height below or above a planet-centred position.
ground_height :: proc "contextless" (g: ^Ground, position: [3]f64, octaves := MAX_OCTAVES) -> f64 {
	origin, rest := split_position(linalg.normalize(position) * g.radius)
	return f64(height_at(g, origin, rest, octaves))
}
