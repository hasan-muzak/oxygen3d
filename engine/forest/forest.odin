package forest

import "../planet"
import "../render"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"

// A made-up forest, to load the engine as much as wanted without files. Its trees, grass and stones are computed here,
// from nothing but numbers. It measures the engine, and says nothing about a forest made by artists.

Forest :: struct {
	trees, grass, rocks: int, // wanted around the camera; how many there are is counted, see render.scatter_count
	tree_reach:          f64, // metres; 0 chooses for `trees`
	grass_reach:         f64, // metres; 0 chooses for `grass`
	triangles:           int, // of a tree next to the camera
	plain:               bool, // one picture per surface instead of two
}

DEFAULT :: Forest{grass = 100_000, triangles = 6000}

@(private)
SIZE :: 2048

@(private)
Layer :: enum i32 {
	Bark,
	Twig,
	Leaves,
	Grass,
	Rock,
	Moss,
	Far_Conifer,
	Far_Broadleaf,
}

@(private)
Vertex :: struct {
	place:   [3]f32,
	normal:  [2]i16,
	uv, uv2: [2]f32,
}

// `color` holds the square root of the colour and the outline, `detail` occlusion, normal y, roughness, normal x.
@(private)
Picture :: struct {
	color, detail: [][4]u8,
}

@(private)
Builder :: struct {
	vertices: [dynamic]Vertex,
	indices:  [dynamic]u32,
	seed:     u32,
}

@(private)
random :: proc(seed: ^u32) -> f32 {
	seed^ = seed^ * 1664525 + 1013904223
	v := seed^ ~ (seed^ >> 16)
	v *= 0x7feb352d
	v ~= v >> 15
	return f32(v >> 8) / 16777216
}

@(private)
between :: proc(seed: ^u32, low, high: f32) -> f32 {
	return low + (high - low) * random(seed)
}

// Smooth noise that repeats after `cells`.
@(private)
noise :: proc(p: [2]f32, cells: i32) -> f32 {
	corner :: #force_inline proc(x, y, cells: i32) -> f32 {
		h := u32(x %% cells) * 374761393 + u32(y %% cells) * 668265263 + u32(cells) * 97
		h = (h ~ (h >> 13)) * 1274126177
		return f32((h ~ (h >> 16)) & 0xffff) / 65535
	}
	q := p * f32(cells)
	x, y := i32(math.floor(q.x)), i32(math.floor(q.y))
	f := q - {f32(x), f32(y)}
	f = f * f * (3 - 2 * f)
	return math.lerp(math.lerp(corner(x, y, cells), corner(x + 1, y, cells), f.x), math.lerp(corner(x, y + 1, cells), corner(x + 1, y + 1, cells), f.x), f.y)
}

@(private)
byte_of :: #force_inline proc(v: f32) -> u8 {
	return u8(clamp(v, 0, 1) * 255 + 0.5)
}

@(private)
to_color :: proc(c: [3]f32, alpha: f32) -> [4]u8 {
	return {byte_of(math.sqrt(max(c.r, 0))), byte_of(math.sqrt(max(c.g, 0))), byte_of(math.sqrt(max(c.b, 0))), byte_of(alpha)}
}

// ---------------------------------------------------------------- pictures

@(private)
picture_start :: proc(color: [3]f32, alpha: f32) -> (p: Picture) {
	p.color, p.detail = make([][4]u8, SIZE * SIZE), make([][4]u8, SIZE * SIZE)
	slice.fill(p.color, to_color(color, alpha))
	slice.fill(p.detail, [4]u8{255, 128, 200, 128})
	return
}

// A tapered line, for needles, blades and twigs. Places go from 0 to 1, y down.
@(private)
stroke :: proc(p: Picture, from, to: [2]f32, wide_a, wide_b: f32, color: [3]f32) {
	a, b := from * SIZE, to * SIZE
	wa, wb := wide_a * SIZE, wide_b * SIZE
	edge := max(wa, wb) + 1
	low := [2]int{int(min(a.x, b.x) - edge), int(min(a.y, b.y) - edge)}
	high := [2]int{int(max(a.x, b.x) + edge), int(max(a.y, b.y) + edge)}
	d := b - a
	across := linalg.normalize([2]f32{-d.y, d.x})
	for y in max(low.y, 0) ..= min(high.y, SIZE - 1) do for x in max(low.x, 0) ..= min(high.x, SIZE - 1) {
		q := [2]f32{f32(x) + 0.5, f32(y) + 0.5} - a
		t := clamp(linalg.dot(q, d) / max(linalg.dot(d, d), 1e-6), 0, 1)
		wide := math.lerp(wa, wb, t)
		side := linalg.dot(q, across)
		if linalg.length(q - d * t) > wide do continue
		round := side / max(wide, 0.5) * 0.6
		i := y * SIZE + x
		p.color[i] = to_color(color * (0.75 + 0.35 * t), 1)
		p.detail[i] = {byte_of(0.6 + 0.4 * t), byte_of(0.5 - across.y * round * 0.5), 165, byte_of(0.5 + across.x * round * 0.5)}
	}
}

@(private)
paint :: proc(layer: Layer) -> (p: Picture) {
	seed := u32(layer) * 7919 + 11
	switch layer {
	case .Bark, .Rock, .Moss:
		p = picture_start({}, 1)
		tall := make([]f32, SIZE * SIZE)
		defer delete(tall)
		for y in 0 ..< SIZE do for x in 0 ..< SIZE {
			q := [2]f32{f32(x), f32(y)} / SIZE
			h: f32
			switch layer {
			case .Bark:
				// Long furrows: noise that is stretched upwards.
				h = abs(noise({q.x, q.y}, 24) - 0.5) + abs(noise({q.x, noise(q, 8) * 0.06 + q.y * 0.25}, 64) - 0.5) + 0.3 * noise(q, 200)
			case .Rock:
				h = 0.6 * noise(q, 8) + 0.3 * noise(q, 31) + 0.2 * noise(q, 97) + 0.1 * noise(q, 311)
			case .Moss:
				h = 0.4 * noise(q, 24) + 0.6 * noise(q, 180)
			case .Twig, .Leaves, .Grass, .Far_Conifer, .Far_Broadleaf:
			}
			tall[y * SIZE + x] = h
			c: [3]f32
			rough := f32(0.85)
			#partial switch layer {
			case .Bark: c = linalg.lerp([3]f32{0.035, 0.024, 0.016}, [3]f32{0.17, 0.125, 0.09}, clamp(h, 0, 1))
			case .Rock: c, rough = linalg.lerp([3]f32{0.10, 0.10, 0.095}, [3]f32{0.32, 0.30, 0.27}, clamp(h, 0, 1)), 0.75
			case .Moss: c, rough = linalg.lerp([3]f32{0.02, 0.035, 0.008}, [3]f32{0.10, 0.16, 0.03}, clamp(h, 0, 1)), 0.95
			}
			// Alpha says where moss lies on it, for surfaces with two pictures.
			moss := layer == .Moss ? 0 : clamp((noise(q, 6) + 0.4 * noise(q, 40) - 0.8) * 5, 0, 1)
			p.color[y * SIZE + x] = to_color(c, moss)
			p.detail[y * SIZE + x] = {byte_of(0.55 + 0.45 * h), 0, byte_of(rough), 0}
		}
		steep: f32 = layer == .Rock ? 14 : 9
		for y in 0 ..< SIZE do for x in 0 ..< SIZE {
			dx := tall[y * SIZE + (x + 1) % SIZE] - tall[y * SIZE + (x + SIZE - 1) % SIZE]
			dy := tall[((y + 1) % SIZE) * SIZE + x] - tall[((y + SIZE - 1) % SIZE) * SIZE + x]
			n := linalg.normalize([3]f32{-dx * steep, dy * steep, 1})
			d := &p.detail[y * SIZE + x]
			d.y, d.w = byte_of(n.y * 0.5 + 0.5), byte_of(n.x * 0.5 + 0.5)
		}
	case .Twig:
		// A flat branch: a stem to the right, side twigs, and needles on both sides of all of them.
		p = picture_start({0.03, 0.06, 0.02}, 0)
		needles :: proc(p: Picture, a, b: [2]f32, count: int, long: f32, seed: ^u32) {
			d := linalg.normalize(b - a)
			for i in 0 ..< count do for side in ([2]f32{-1, 1}) {
				t := (f32(i) + random(seed)) / f32(count)
				foot := linalg.lerp(a, b, t)
				lean := between(seed, 0.5, 0.8)
				tip := foot + (d * lean + [2]f32{-d.y, d.x} * side * (1 - lean * 0.4)) * long * (1 - 0.35 * t) * between(seed, 0.8, 1.1)
				shade := between(seed, 0.7, 1.25)
				stroke(p, foot, tip, 0.0024, 0.001, [3]f32{0.035, 0.085, 0.026} * shade)
			}
		}
		stroke(p, {0, 0.5}, {0.97, 0.5}, 0.008, 0.002, {0.08, 0.05, 0.03})
		for i in 0 ..< 13 do for side in ([2]f32{-1, 1}) {
			t := (f32(i) + 0.3 + 0.4 * random(&seed)) / 13.5
			long := 0.5 * (1 - t) + 0.06
			foot := [2]f32{t * 0.95, 0.5}
			tip := foot + [2]f32{0.62, 0.72 * side} * min(long, 0.62)
			tip.x = min(tip.x, 0.985)
			stroke(p, foot, tip, 0.0035, 0.0012, {0.08, 0.05, 0.03})
			needles(p, foot, tip, int(12 + 90 * long), 0.045, &seed)
		}
		needles(p, {0, 0.5}, {0.95, 0.5}, 90, 0.05, &seed)
	case .Leaves:
		p = picture_start({0.06, 0.12, 0.03}, 0)
		for i in 0 ..< 9 {
			s, c := math.sincos(f32(i) * 2 * math.PI / 9 + random(&seed) * 0.5)
			stroke(p, {0.5, 0.5}, [2]f32{0.5, 0.5} + [2]f32{c, s} * 0.4, 0.004, 0.0015, {0.07, 0.05, 0.03})
		}
		for _ in 0 ..< 420 {
			s, c := math.sincos(random(&seed) * 2 * math.PI)
			middle := [2]f32{0.5, 0.5} + [2]f32{c, s} * 0.42 * math.sqrt(random(&seed))
			turn, along := math.sincos(random(&seed) * 2 * math.PI)
			half := [2]f32{along, turn} * between(&seed, 0.02, 0.03)
			tint := between(&seed, 0.7, 1.3)
			// Two tapered halves make a leaf.
			color := [3]f32{0.075 * tint, 0.16, 0.03} * between(&seed, 0.7, 1.1)
			stroke(p, middle, middle + half, 0.011, 0.001, color)
			stroke(p, middle, middle - half, 0.011, 0.002, color)
		}
	case .Grass:
		p = picture_start({0.08, 0.13, 0.03}, 0)
		for _ in 0 ..< 70 {
			x := between(&seed, 0.12, 0.88)
			tall, bend := between(&seed, 0.35, 0.95), between(&seed, -0.2, 0.2)
			color := linalg.lerp([3]f32{0.06, 0.13, 0.025}, [3]f32{0.16, 0.19, 0.06}, random(&seed))
			from := [2]f32{x, 0.99}
			for i in 1 ..= 6 {
				t := f32(i) / 6
				to := [2]f32{clamp(x + bend * t * t, 0.02, 0.98), 0.99 - tall * t}
				stroke(p, from, to, 0.007 * (1.08 - t + 1.0 / 6), 0.007 * (1.08 - t), color * (0.45 + 0.6 * t))
				from = to
			}
		}
	case .Far_Conifer, .Far_Broadleaf: // drawn from the tree itself, see portrait
	}
	return
}

// Draws a tree from its side: what the last level of detail shows on its boards.
@(private)
portrait :: proc(b: ^Builder, parts: []render.Model_Part, height, wide: f32, pictures: ^[Layer]Picture) -> (p: Picture) {
	p = picture_start({0.05, 0.08, 0.03}, 0)
	near := make([]f32, SIZE * SIZE)
	defer delete(near)
	slice.fill(near, -1e9)
	for part in parts {
		from := pictures[Layer(part.layer)]
		for k := int(part.first); k < int(part.first + part.count); k += 3 {
			v: [3]Vertex
			q: [3][2]f32
			for &one, i in v {
				one = b.vertices[b.indices[k + i]]
				q[i] = {(one.place.x / wide * 0.5 + 0.5) * SIZE, (0.995 - one.place.y / height * 0.99) * SIZE}
			}
			area := linalg.cross(q[1] - q[0], q[2] - q[0])
			if abs(area) < 0.01 do continue
			low, high := linalg.min(q[0], q[1], q[2]), linalg.max(q[0], q[1], q[2])
			for y in max(int(low.y), 0) ..= min(int(high.y), SIZE - 1) do for x in max(int(low.x), 0) ..= min(int(high.x), SIZE - 1) {
				at := [2]f32{f32(x), f32(y)} + 0.5
				w1, w2 := linalg.cross(at - q[0], q[2] - q[0]) / area, linalg.cross(q[1] - q[0], at - q[0]) / area
				w0 := 1 - w1 - w2
				if min(w0, w1, w2) < 0 do continue
				z := v[0].place.z * w0 + v[1].place.z * w1 + v[2].place.z * w2
				i := y * SIZE + x
				if z < near[i] do continue
				uv := v[0].uv * w0 + v[1].uv * w1 + v[2].uv * w2
				uv -= linalg.floor(uv)
				source := min(int(uv.y * SIZE), SIZE - 1) * SIZE + min(int(uv.x * SIZE), SIZE - 1)
				c := from.color[source]
				if part.cutoff > 0 && c.a < 128 do continue
				near[i] = z
				// Farther inside it is darker.
				deep := clamp(0.75 + 0.25 * z / wide, 0.4, 1)
				p.color[i] = {u8(f32(c.r) * deep), u8(f32(c.g) * deep), u8(f32(c.b) * deep), 255}
				p.detail[i] = {byte_of(deep), 128, 200, 128}
			}
		}
	}
	return
}

// Appends the picture and its smaller copies as blocks. Outlines keep as much in every copy as they have in the first.
@(private)
compress :: proc(out: ^[dynamic]byte, picture: [][4]u8, outline: bool) {
	above :: proc(p: [][4]u8, cut: u8) -> (share: f64) {
		n := 0
		for c in p do n += int(c.a >= cut)
		return f64(n) / f64(len(p))
	}
	share := outline ? above(picture, 128) : 0
	now := picture
	for size := SIZE; size > 0; size /= 2 {
		shown := now
		if outline && size < SIZE {
			// Scale alpha until the same share is above the cutoff.
			low, high := 1, 255
			for low < high {
				middle := (low + high + 1) / 2
				if above(now, u8(middle)) >= share do low = middle
				else do high = middle - 1
			}
			shown = make([][4]u8, len(now))
			for &c, i in shown {
				c = now[i]
				c.a = u8(min(int(c.a) * 128 / low, 255))
			}
		}
		for y := 0; y < size; y += 4 do for x := 0; x < size; x += 4 {
			block: [16][4]int
			for &c, i in block {
				s := shown[min(y + i / 4, size - 1) * size + min(x + i % 4, size - 1)]
				c = {int(s.r), int(s.g), int(s.b), int(s.a)}
			}
			write_block(out, &block)
		}
		if outline && size < SIZE do delete(shown)
		if size > 1 {
			half := size / 2
			next := make([][4]u8, half * half)
			for &c, i in next {
				x, y := i % half * 2, i / half * 2
				sum: [4]int
				weights := 0
				for at in ([4]int{y * size + x, y * size + x + 1, (y + 1) * size + x, (y + 1) * size + x + 1}) {
					s := now[at]
					// What lies outside the outline must not tint its edge.
					w := outline ? int(s.a) + 1 : 1
					sum += {int(s.r) * w, int(s.g) * w, int(s.b) * w, int(s.a)}
					weights += w
				}
				c = {u8(sum.r / weights), u8(sum.g / weights), u8(sum.b / weights), u8(sum.a / 4)}
			}
			if size < SIZE do delete(now)
			now = next
		} else if size < SIZE do delete(now)
	}
}

// BC3: 8 bytes of alpha, 8 of colour.
@(private)
write_block :: proc(out: ^[dynamic]byte, block: ^[16][4]int) {
	low, high := block[0], block[0]
	for c in block do low, high = linalg.min(low, c), linalg.max(high, c)
	append(out, u8(high.a), u8(low.a))
	picks: u64
	if high.a > low.a do for c, i in block {
		k := ((high.a - c.a) * 7 + (high.a - low.a) / 2) / (high.a - low.a) // steps down from the highest
		picks |= u64(k == 0 ? 0 : k == 7 ? 1 : k + 1) << uint(i * 3)
	}
	for i in 0 ..< uint(6) do append(out, u8(picks >> (i * 8)))
	// The ends of the colours are the two that lie farthest apart along the widest channel.
	wide := 0
	for k in 1 ..< 3 do if high[k] - low[k] > high[wide] - low[wide] do wide = k
	a, b := block[0], block[0]
	for c in block {
		if c[wide] > a[wide] do a = c
		if c[wide] < b[wide] do b = c
	}
	pack :: proc(c: [4]int) -> u16 {
		return u16((c.r * 31 + 127) / 255 << 11 | (c.g * 63 + 127) / 255 << 5 | (c.b * 31 + 127) / 255)
	}
	first, second := pack(a), pack(b)
	d := a.rgb - b.rgb
	swap := first < second
	if swap do first, second = second, first
	length := d.r * d.r + d.g * d.g + d.b * d.b
	choice: u32
	NUMBERS := [4]u32{1, 3, 2, 0}
	if length > 0 && first != second do for c, i in block {
		e := c.rgb - b.rgb
		k := clamp(((e.r * d.r + e.g * d.g + e.b * d.b) * 3 + length / 2) / length, 0, 3) // 3: a, 0: b
		if swap do k = 3 - k
		choice |= NUMBERS[k] << uint(i * 2)
	}
	append(out, u8(first), u8(first >> 8), u8(second), u8(second >> 8), u8(choice), u8(choice >> 8), u8(choice >> 16), u8(choice >> 24))
}

// ---------------------------------------------------------------- shapes

@(private)
vertex :: proc(b: ^Builder, place, normal: [3]f32, uv: [2]f32, uv2: [2]f32) -> u32 {
	n := normal / max(abs(normal.x) + abs(normal.y) + abs(normal.z), 1e-6)
	p := n.xz
	if n.y < 0 do p = {(1 - abs(n.z)) * (n.x >= 0 ? 1 : -1), (1 - abs(n.x)) * (n.z >= 0 ? 1 : -1)}
	append(&b.vertices, Vertex{place, {i16(p.x * 32767), i16(p.y * 32767)}, uv, uv2})
	return u32(len(b.vertices) - 1)
}

// A strip of `pieces` quads that bends down along its length. `middle` is what its leaves point away from.
@(private)
strip :: proc(b: ^Builder, foot, along, across: [3]f32, sag: f32, pieces: int, middle: [3]f32) {
	first: u32
	for i in 0 ..= pieces {
		t := f32(i) / f32(pieces)
		p := foot + along * t - {0, sag * t * t, 0}
		for side in ([2]f32{-1, 1}) {
			q := p + across * side
			n := linalg.normalize(linalg.normalize0(q - middle) + {0, 0.6, 0})
			at := vertex(b, q, n, {t * 0.98 + 0.01, side * 0.49 + 0.5}, {t, side})
			if i == 0 && side < 0 do first = at
		}
	}
	for i in 0 ..< u32(pieces) {
		k := first + i * 2
		append(&b.indices, k, k + 1, k + 3, k, k + 3, k + 2)
	}
}

@(private)
trunk :: proc(b: ^Builder, height, thick: f32, sides, rings: int) {
	first := u32(len(b.vertices))
	for y in 0 ..= rings do for x in 0 ..= sides {
		t := f32(y) / f32(rings)
		s, c := math.sincos(f32(x) / f32(sides) * 2 * math.PI)
		wide := thick * (1 - 0.92 * t) * (1 + 0.5 * math.exp(-t * 30))
		uv := [2]f32{f32(x) / f32(sides) * 2, -t * height * 0.4}
		vertex(b, {c * wide, t * height, s * wide}, {c, 0.05, s}, uv, uv * 0.7)
	}
	row := u32(sides + 1)
	for y in 0 ..< u32(rings) do for x in 0 ..< u32(sides) {
		k := first + y * row + x
		append(&b.indices, k, k + row, k + row + 1, k, k + row + 1, k + 1)
	}
}

@(private)
boulder :: proc(b: ^Builder, sides, rings: int, own: f32) {
	first := u32(len(b.vertices))
	place :: proc(u, v, own: f32) -> [3]f32 {
		s, c := math.sincos(u * 2 * math.PI)
		sv, cv := math.sincos(v * math.PI)
		d := [3]f32{c * sv, cv, s * sv}
		wide := 0.62 + 0.28 * math.sin(d.x * 3 + own) * math.cos(d.z * 4 + own * 2) + 0.14 * math.sin(d.y * 7 + d.x * 5 + own * 3)
		return d * [3]f32{1, 0.7, 0.85} * wide + {0, 0.35, 0}
	}
	for y in 0 ..= rings do for x in 0 ..= sides {
		u, v := f32(x) / f32(sides), f32(y) / f32(rings)
		p := place(u, v, own)
		e: f32 = 0.004
		n := linalg.cross(place(u, min(v + e, 1), own) - place(u, max(v - e, 0), own), place(u + e, v, own) - place(u - e, v, own))
		if linalg.dot(n, p - {0, 0.35, 0}) < 0 do n = -n
		if linalg.length(n) < 1e-7 do n = {0, v < 0.5 ? 1 : -1, 0}
		vertex(b, p, linalg.normalize(n), {u * 2, v}, {u * 3, v * 1.5})
	}
	row := u32(sides + 1)
	for y in 0 ..< u32(rings) do for x in 0 ..< u32(sides) {
		k := first + y * row + x
		append(&b.indices, k, k + 1, k + row + 1, k, k + row + 1, k + row)
	}
}

// Two boards that cross, each `wide` to both sides.
@(private)
boards :: proc(b: ^Builder, count: int, wide, height: f32, normal_up: f32) {
	for i in 0 ..< count {
		s, c := math.sincos(f32(i) * math.PI / f32(count))
		first := u32(len(b.vertices))
		for corner in ([4][2]f32{{-1, 0}, {1, 0}, {1, 1}, {-1, 1}}) {
			p := [3]f32{c * corner.x * wide, corner.y * height, s * corner.x * wide}
			vertex(b, p, linalg.normalize([3]f32{p.x / wide, normal_up, p.z / wide} + {-s * 0.3, 0, c * 0.3}), {corner.x * 0.5 + 0.5, 0.995 - corner.y * 0.99}, {})
		}
		append(&b.indices, first, first + 1, first + 2, first, first + 2, first + 3)
	}
}

// Models and rules for `f`, around `place` on the planet.
make_models :: proc(f: Forest, place: [3]f64, whole := false) -> (m: render.Models, problem: string) {
	f := f
	b: Builder
	b.seed = 4711
	defer {
		delete(b.vertices)
		delete(b.indices)
	}
	models := make([dynamic]render.Model, context.temp_allocator)
	part :: proc(b: ^Builder, from: int, layer: Layer, second: Layer, two: bool) -> render.Model_Part {
		cut := layer == .Bark || layer == .Rock ? f32(0) : 0.5
		return {u32(from), u32(len(b.indices) - from), i32(layer), two ? i32(second) : -1, cut}
	}

	f.triangles = clamp(f.triangles, 400, 200_000)
	TREES :: [2]struct {
		name:                string,
		height, wide, thick: f32,
	}{{"conifer", 15, 3.2, 0.21}, {"broadleaf", 12, 4.4, 0.24}}
	last: [2][]render.Model_Part // the level the boards are drawn from
	for tree, kind in TREES {
		// Every level has a quarter of the triangles of the one before, and leaves that are larger for it.
		levels := make([]render.Model_Level, render.MAX_LEVELS, context.temp_allocator)
		steps := [render.MAX_LEVELS]f32{0.55, 0.2, 0.07, 0.001}
		for &level, l in levels {
			level.height = steps[l]
			if l == render.MAX_LEVELS - 1 {
				from := len(b.indices)
				boards(&b, 3, tree.wide, tree.height, 0.7)
				level.parts = slice.clone([]render.Model_Part{part(&b, from, kind == 0 ? .Far_Conifer : .Far_Broadleaf, .Moss, false)}, context.temp_allocator)
				continue
			}
			share := 1 / f32(int(1) << uint(l * 2))
			sides, rings := max(12 >> uint(l), 4), max(8 >> uint(l), 2)
			from := len(b.indices)
			trunk(&b, tree.height * (kind == 0 ? 0.98 : 0.75), tree.thick, sides, rings)
			solid := part(&b, from, .Bark, .Moss, !f.plain && l < 2)
			from = len(b.indices)
			pieces := l == 0 ? 3 : l == 1 ? 2 : 1
			count := max(int(f32(f.triangles) * share) - sides * rings * 2, 24) / (pieces * 2)
			larger := math.pow(1 / share, 0.36) * math.pow(6000 / f32(f.triangles), 0.3)
			b.seed = u32(kind) * 977 + 5
			for i in 0 ..< count {
				t := (f32(i) + 0.5) / f32(count)
				s, c := math.sincos(f32(i) * 2.399963 + between(&b.seed, -0.3, 0.3))
				if kind == 0 {
					// More of them low, where the branches are long.
					y := 1 - math.pow(1 - t, 0.62) * 0.9
					long := tree.wide * (1.04 - y) * between(&b.seed, 0.75, 1.05)
					out := [3]f32{c, between(&b.seed, 0.05, 0.3), s}
					inside := between(&b.seed, 0, 0.35)
					foot := [3]f32{c, 0, s} * long * inside + {0, y * tree.height, 0}
					roll := between(&b.seed, -0.5, 0.5)
					wide := min(long * 0.36, 0.75) * larger
					strip(&b, foot, out * long * (1 - inside), [3]f32{-s, roll, c} * wide, long * 0.28, pieces, {0, y * tree.height - 1, 0})
				} else {
					// Clusters in the shell of an egg.
					y := 1 - 2 * t
					around := math.sqrt(max(1 - y * y, 0))
					deep := math.pow(random(&b.seed), 0.4)
					middle := [3]f32{0, tree.height * 0.62, 0}
					at := middle + [3]f32{c * around * (tree.wide - 0.7), y * (tree.height * 0.38 - 0.6), s * around * (tree.wide - 0.7)} * (0.35 + 0.65 * deep)
					a, e := between(&b.seed, 0, 2 * math.PI), between(&b.seed, -0.7, 0.7)
					along := [3]f32{math.cos(a), e, math.sin(a)} * 0.62 * larger
					across := linalg.normalize(linalg.cross(along, [3]f32{between(&b.seed, -0.6, 0.6), 1, between(&b.seed, -0.6, 0.6)})) * 0.6 * larger
					strip(&b, at - along, along * 2, across, 0.1, pieces, middle)
				}
			}
			level.parts = slice.clone([]render.Model_Part{solid, part(&b, from, kind == 0 ? .Twig : .Leaves, .Moss, false)}, context.temp_allocator)
			if l == 1 do last[kind] = level.parts
		}
		append(&models, render.Model{tree.name, tree.height, tree.wide, levels})
	}
	{
		levels := make([]render.Model_Level, 3, context.temp_allocator)
		steps := [3]f32{0.08, 0.03, 0.001}
		for &level, l in levels {
			from := len(b.indices)
			boards(&b, 3 - l, 0.3, 0.45, 2)
			level = {steps[l], slice.clone([]render.Model_Part{part(&b, from, .Grass, .Moss, false)}, context.temp_allocator)}
		}
		append(&models, render.Model{"grass", 0.45, 0.3, levels})
	}
	{
		levels := make([]render.Model_Level, 3, context.temp_allocator)
		steps := [3]f32{0.15, 0.04, 0.001}
		for &level, l in levels {
			from := len(b.indices)
			boulder(&b, 32 >> uint(l), 20 >> uint(l), 1.7)
			level = {steps[l], slice.clone([]render.Model_Part{part(&b, from, .Rock, .Moss, !f.plain && l < 2)}, context.temp_allocator)}
		}
		append(&models, render.Model{"rock", 1.05, 1, levels})
	}

	pictures: [Layer]Picture
	defer for p in pictures {
		delete(p.color)
		delete(p.detail)
	}
	for &p, layer in pictures do if layer < .Far_Conifer do p = paint(layer)
	for tree, kind in TREES do pictures[kind == 0 ? .Far_Conifer : .Far_Broadleaf] = portrait(&b, last[kind], tree.height, tree.wide, &pictures)
	colors, details: [dynamic]byte
	defer delete(colors)
	defer delete(details)
	reserve(&colors, len(Layer) * render.model_layer_bytes())
	reserve(&details, len(Layer) * render.model_layer_bytes())
	for p, layer in pictures {
		compress(&colors, p.color, layer != .Bark && layer != .Rock && layer != .Moss)
		compress(&details, p.detail, false)
	}

	// How dense the places have to be for the wanted numbers.
	grids := [render.Grid]render.Grid_Info{}
	shares: [render.Grid]f64
	cells := 0
	node_width :: proc(place: [3]f64, level: i32) -> f64 {
		_, _, half := planet.make_patch(render.EARTH_RADIUS, planet.node_at(place, level), 0)
		return half * math.SQRT_TWO
	}
	plan :: proc(place: [3]f64, count: int, reach, full: f64, coarsest, finest: i32) -> (g: render.Grid_Info, share: f64, cells: int) {
		g = {coarsest, reach, reach * full}
		for {
			wide := node_width(place, g.level)
			per_place := wide * wide / render.CELL_SPOTS
			share = f64(count) / (math.PI * reach * reach) * per_place
			edge := reach * 1.06 + wide * 1.5
			cells = int(math.PI * edge * edge / (wide * wide)) + 16
			if share <= 0.9 || g.level >= finest do break
			g.level += 1
		}
		return g, min(share, 1), cells
	}
	tree_reach := f.tree_reach > 0 ? f.tree_reach : 1500
	grass_reach := f.grass_reach > 0 ? f.grass_reach : clamp(math.sqrt(f64(f.grass) / (math.PI * 2.4)), 30, 400)
	n: int
	grids[.Trees], shares[.Trees], n = plan(place, f.trees, tree_reach, 0.28, 17, 20)
	cells += n
	grids[.Shrubs], shares[.Shrubs], n = plan(place, f.rocks, 300, 0.4, 18, 20)
	cells += n
	grids[.Herbs], shares[.Herbs], n = plan(place, f.grass, grass_reach, 0.5, 19, 22)
	cells += n

	rules := []render.Model_Rule {
		{model = "conifer", grid = "trees", share = f32(shares[.Trees] * 0.6), scale = [2]f32{0.7, 1.25}, sink = 0.15},
		{model = "broadleaf", grid = "trees", share = f32(shares[.Trees] * 0.4), scale = [2]f32{0.7, 1.2}, sink = 0.15},
		{model = "rock", grid = "shrubs", share = f32(shares[.Shrubs]), scale = [2]f32{0.3, 1.6}, sink = 0.2, tilt = 0.8},
		{model = "grass", grid = "herbs", share = f32(shares[.Herbs]), scale = [2]f32{0.7, 1.4}, sink = 0.02, tilt = 0.7},
	}
	set := render.Model_Set{SIZE, len(Layer), len(b.vertices), len(b.indices), models[:]}
	mesh := make([]byte, len(b.vertices) * size_of(Vertex) + len(b.indices) * 4)
	defer delete(mesh)
	copy(mesh, slice.to_bytes(b.vertices[:]))
	copy(mesh[len(b.vertices) * size_of(Vertex):], slice.to_bytes(b.indices[:]))
	m, problem = render.make_models("the made-up forest", set, rules, mesh, colors[:], details[:], whole)
	if problem != "" do return
	m.grids, m.slots = grids, cells
	// One view sees no more than what stands around, but shadow maps look at all of it, and levels that change over count twice.
	m.most = clamp((f.trees + f.grass + f.rocks) * 5 / 4, 65_536, 2_000_000)
	fmt.printfln("made-up forest: trees up to %.0f m, grass up to %.0f m, %d cells", tree_reach, grass_reach, cells)
	return
}
