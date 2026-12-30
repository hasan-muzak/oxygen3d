package render

import "core:math"
import "core:math/linalg"

// Makes a coarser mesh by putting all points of a small cube into one (Rossignac and Borrel 1993). Fast and never fails, for whatever
// mesh; a tool that looks at the shape keeps more of it with as many triangles. `size` is the width of the cubes in metres. The
// error is how far a point has moved at most.
simplify :: proc(vertices: []Thing_Vertex, indices: []u32, size: f32, allocator := context.allocator) -> (level: Crowd_Level) {
	Cube :: struct { at: [3]i32, side: i32 }
	cubes := make(map[Cube]u32, context.temp_allocator)
	sums := make([dynamic][3]f32, context.temp_allocator)
	normals := make([dynamic][3]f32, context.temp_allocator)
	counts := make([dynamic]int, context.temp_allocator)
	firsts := make([dynamic]int, context.temp_allocator)
	to := make([]u32, len(vertices), context.temp_allocator)
	for v, i in vertices {
		n := unpack_normal(v.normal)
		// Surfaces that face away from each other stay apart, or thin walls would lose their light.
		side := i32(0)
		for k in 0 ..< 3 do if abs(n[k]) > max(abs(n[(k + 1) % 3]), abs(n[(k + 2) % 3])) - 1e-6 do side = i32(k * 2) + (n[k] > 0 ? 1 : 0)
		at := [3]i32{i32(math.floor(v.place.x / size)), i32(math.floor(v.place.y / size)), i32(math.floor(v.place.z / size))}
		cube := Cube{at, side}
		slot, known := cubes[cube]
		if !known {
			slot = u32(len(sums))
			cubes[cube] = slot
			append(&sums, [3]f32{}); append(&normals, [3]f32{}); append(&counts, 0); append(&firsts, i)
		}
		to[i] = slot
		sums[slot] += v.place
		normals[slot] += n
		counts[slot] += 1
	}
	out := make([]Thing_Vertex, len(sums), allocator)
	for &v, i in out {
		v = vertices[firsts[i]]
		v.place = sums[i] / f32(counts[i])
		if linalg.length(normals[i]) > 1e-4 do v.normal = pack_normal(linalg.normalize(normals[i]))
	}
	kept := make([dynamic]u32, allocator)
	for i := 0; i + 2 < len(indices); i += 3 {
		a, b, c := to[indices[i]], to[indices[i + 1]], to[indices[i + 2]]
		if a != b && b != c && a != c do append(&kept, a, b, c)
	}
	for v, i in vertices do level.error = max(level.error, linalg.length(v.place - out[to[i]].place))
	level.vertices, level.indices = out, kept[:]
	return
}

unpack_normal :: proc "contextless" (p: [2]i16) -> [3]f32 {
	x, y := f32(p.x) / 32767, f32(p.y) / 32767
	n := [3]f32{x, y, 1 - abs(x) - abs(y)}
	t := max(-n.z, 0)
	n.x += n.x >= 0 ? -t : t
	n.y += n.y >= 0 ? -t : t
	return linalg.normalize(n)
}
