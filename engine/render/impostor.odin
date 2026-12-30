package render

import "core:math"
import "core:math/linalg"
import "core:slice"

// Pictures of a plant from all sides, for where it is too far away for a mesh. See shaders/impostor.slang, which shows them.
//
// They hold what the plant is and not how it is lit: colour and outline, and in the second picture the normal in the space of the plant
// (x in alpha, y in green, z in red) and in blue how much of the sky gets to that depth of the crown.

IMPOSTOR_TILES :: 8
@(private)
IMPOSTOR_EDGE :: 0.94

// As the files hold them; matches Vertex in shaders/scatter_common.slang.
Model_Vertex :: struct {
	place:   [3]f32,
	normal:  [2]i16, // on an octahedron, y up
	uv, uv2: [2]f32,
}

// `color` holds the square root of the colour and the outline.
Impostor_Picture :: struct {
	color, detail: [][4]u8,
}

// Half the side of the square that holds the plant from every side (m).
impostor_radius :: proc(height, width: f32) -> f32 {
	return math.sqrt(height * height * 0.25 + width * width)
}

impostor_direction :: proc(tile: [2]int, tiles := IMPOSTOR_TILES) -> [3]f32 {
	p := [2]f32{f32(tile.x), f32(tile.y)} / f32(tiles - 1) * 2 - 1
	d := [3]f32{(p.x + p.y) * 0.5, 0, (p.x - p.y) * 0.5}
	d.y = 1 - abs(d.x) - abs(d.z)
	return linalg.normalize(d)
}

impostor_axes :: proc(d: [3]f32) -> (right, up: [3]f32) {
	right = linalg.normalize(linalg.cross([3]f32{0, 1, 0}, d) + {1e-5, 0, 0})
	return right, linalg.cross(d, right)
}

// The square itself, for the last level of detail: append its corners and six indices to those of the plant.
impostor_corners :: proc(height, width: f32) -> (v: [4]Model_Vertex) {
	r := impostor_radius(height, width)
	for c, i in ([4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}) {
		// How much of the picture lies on it says how large the picture has to be.
		v[i] = {place = {c.x * r, c.y * r, 0}, uv = (c * 0.5 + 0.5) * (IMPOSTOR_EDGE / f32(IMPOSTOR_TILES))}
	}
	return
}

// Draws the parts of a mesh from all sides, `size` pixels wide together. `pictures` are those of the parts, `source` wide, by `layer`.
bake_impostor :: proc(vertices: []Model_Vertex, indices: []u32, parts: []Model_Part, height, width: f32, pictures: []Impostor_Picture, source, size: int) -> (p: Impostor_Picture) {
	FINE :: 2 // samples along a pixel
	n := size * size
	p = {make([][4]u8, n), make([][4]u8, n)}
	tile := size / IMPOSTOR_TILES
	wide := tile * FINE
	near := make([]f32, wide * wide)
	color := make([][4]f32, wide * wide)
	normal := make([][4]f32, wide * wide)
	defer {
		delete(near)
		delete(color)
		delete(normal)
	}
	radius := impostor_radius(height, width)
	middle := [3]f32{0, height * 0.5, 0}
	mean: [4]f64 // of all that is seen, for what lies around it
	for ty in 0 ..< IMPOSTOR_TILES do for tx in 0 ..< IMPOSTOR_TILES {
		d := impostor_direction({tx, ty})
		right, up := impostor_axes(d)
		slice.fill(near, -1e9)
		slice.fill(color, [4]f32{})
		slice.fill(normal, [4]f32{})
		for part in parts {
			from := pictures[part.layer].color
			for k := int(part.first); k < int(part.first + part.count); k += 3 {
				v: [3]Model_Vertex
				q, m: [3][3]f32 // on the picture and depth; normals
				for &one, i in v {
					one = vertices[indices[k + i]]
					o := one.place - middle
					q[i] = {(linalg.dot(o, right) / radius * 0.5 * IMPOSTOR_EDGE + 0.5) * f32(wide), (0.5 - linalg.dot(o, up) / radius * 0.5 * IMPOSTOR_EDGE) * f32(wide), linalg.dot(o, d)}
					m[i] = unpack_vertex_normal(one.normal)
				}
				area := linalg.cross(q[1].xy - q[0].xy, q[2].xy - q[0].xy)
				if abs(area) < 1e-4 do continue
				low, high := linalg.min(q[0], q[1], q[2]), linalg.max(q[0], q[1], q[2])
				for y in max(int(low.y), 0) ..= min(int(high.y), wide - 1) do for x in max(int(low.x), 0) ..= min(int(high.x), wide - 1) {
					at := [2]f32{f32(x), f32(y)} + 0.5
					w1, w2 := linalg.cross(at - q[0].xy, q[2].xy - q[0].xy) / area, linalg.cross(q[1].xy - q[0].xy, at - q[0].xy) / area
					w0 := 1 - w1 - w2
					if min(w0, w1, w2) < 0 do continue
					z := q[0].z * w0 + q[1].z * w1 + q[2].z * w2
					i := y * wide + x
					if z < near[i] do continue
					uv := v[0].uv * w0 + v[1].uv * w1 + v[2].uv * w2
					uv -= linalg.floor(uv)
					c := from[min(int(uv.y * f32(source)), source - 1) * source + min(int(uv.x * f32(source)), source - 1)]
					if part.cutoff > 0 && f32(c.a) < part.cutoff * 255 do continue
					near[i] = z
					color[i] = {f32(c.r), f32(c.g), f32(c.b), 1}
					// Leaves have two sides, and the one that is seen counts.
					s := linalg.normalize0(m[0] * w0 + m[1] * w1 + m[2] * w2)
					if part.cutoff > 0 && linalg.dot(s, d) < 0 do s = -s
					// Deep in the crown, leaves hide the sky.
					o := v[0].place * w0 + v[1].place * w1 + v[2].place * w2
					deep := part.cutoff > 0 ? 0.55 + 0.45 * clamp(math.sqrt(o.x * o.x + o.z * o.z) / width, 0, 1) : 0.6
					normal[i] = {s.x, s.y, s.z, deep}
				}
			}
		}
		for y in 0 ..< tile do for x in 0 ..< tile {
			c, s: [4]f32
			for j in 0 ..< FINE do for i in 0 ..< FINE {
				at := (y * FINE + j) * wide + x * FINE + i
				c += color[at]
				s += normal[at]
			}
			if c.a == 0 do continue
			to := (ty * tile + y) * size + tx * tile + x
			g := linalg.normalize0(s.xyz)
			p.color[to] = {u8(c.r / c.a), u8(c.g / c.a), u8(c.b / c.a), u8(c.a * 255 / (FINE * FINE))}
			p.detail[to] = {signed_byte(g.z), signed_byte(g.y), u8(clamp(s.w / c.a, 0, 1) * 255), signed_byte(g.x)}
			mean += {f64(c.r / c.a), f64(c.g / c.a), f64(c.b / c.a), 1}
		}
	}
	// Around the plant lies its mean colour, so that smaller copies have no dark edge.
	rest := [4]u8{u8(mean.r / max(mean.a, 1)), u8(mean.g / max(mean.a, 1)), u8(mean.b / max(mean.a, 1)), 0}
	for &c, i in p.color do if c.a == 0 {
		c = rest
		p.detail[i] = {128, 200, 200, 128}
	}
	return
}

@(private = "file")
signed_byte :: proc(x: f32) -> u8 { return u8(clamp(x * 0.5 + 0.5, 0, 1) * 255 + 0.5) }

@(private = "file")
unpack_vertex_normal :: proc(v: [2]i16) -> [3]f32 {
	x, z := f32(v.x) / 32767, f32(v.y) / 32767
	n := [3]f32{x, 1 - abs(x) - abs(z), z}
	if n.y < 0 do n.x, n.z = (1 - abs(z)) * (x >= 0 ? 1 : -1), (1 - abs(x)) * (z >= 0 ? 1 : -1)
	return linalg.normalize(n)
}
