package texture

import "core:math"
import "core:math/linalg"

// Compression of 4 x 4 pixels, as Direct3D defines it: BC4 for one channel, BC5 for two, BC7 for four. Of the eight modes
// of BC7 only mode 6 is written: one line through all four channels with 16 steps, which suits smooth colours with a
// height that follows them. Macs, and PCs with Vulkan or Direct3D, read all of these; phones would need ASTC.

Block_Format :: enum u32 {
	BC4 = 1, // 8 bytes: r
	BC5,     // 16 bytes: r and g
	BC7,     // 16 bytes: rgba
	BC6H,    // 16 bytes: rgb as light, see light.odin
}

block_bytes :: proc(f: Block_Format) -> int { return f == .BC4 ? 8 : 16 }

// `pixels` are rgba, `width` and `height` multiples of 4.
compress :: proc(f: Block_Format, pixels: [][4]u8, width, height: int, out: []byte) {
	assert(width % 4 == 0 && height % 4 == 0 && len(pixels) >= width * height && len(out) >= width * height / 16 * block_bytes(f))
	at := 0
	for by := 0; by < height; by += 4 do for bx := 0; bx < width; bx += 4 {
		b: [16][4]u8
		for y in 0 ..< 4 do for x in 0 ..< 4 do b[y * 4 + x] = pixels[(by + y) * width + bx + x]
		switch f {
		case .BC4: write_line(out[at:], &b, 0)
		case .BC5:
			write_line(out[at:], &b, 0)
			write_line(out[at + 8:], &b, 1)
		case .BC7: write_mode_6(out[at:], &b)
		case .BC6H: panic("light is compressed by compress_light")
		}
		at += block_bytes(f)
	}
}

decompress :: proc(f: Block_Format, data: []byte, width, height: int, out: [][4]u8) {
	at := 0
	for by := 0; by < height; by += 4 do for bx := 0; bx < width; bx += 4 {
		b: [16][4]u8
		for &p in b do p.a = 255
		switch f {
		case .BC4: read_line(data[at:], &b, 0)
		case .BC5:
			read_line(data[at:], &b, 0)
			read_line(data[at + 8:], &b, 1)
		case .BC7: read_mode_6(data[at:], &b)
		case .BC6H: panic("light is read by decompress_light")
		}
		for y in 0 ..< 4 do for x in 0 ..< 4 do out[(by + y) * width + bx + x] = b[y * 4 + x]
		at += block_bytes(f)
	}
}

// ---------------------------------------------------------------- one channel

@(private)
line_steps :: proc(a, b: u8) -> (s: [8]int) {
	x, y := int(a), int(b)
	s[0], s[1] = x, y
	if x > y do for i in 1 ..= 6 do s[i + 1] = ((7 - i) * x + i * y + 3) / 7
	else {
		for i in 1 ..= 4 do s[i + 1] = ((5 - i) * x + i * y + 2) / 5
		s[6], s[7] = 0, 255
	}
	return
}

@(private)
write_line :: proc(out: []byte, b: ^[16][4]u8, channel: int) {
	low, high := u8(255), u8(0)
	for p in b do low, high = min(low, p[channel]), max(high, p[channel])
	best_error := max(int)
	best: [2]u8
	picks: u64
	// The ends as they are, and moved inwards a little, which often serves the pixels between better.
	for inset in 0 ..= 3 {
		move := u8(int(high - low) * inset / 32)
		if inset > 0 && move == 0 do break
		ends := [2]u8{high - move, low + move}
		steps := line_steps(ends[0], ends[1])
		error, bits := 0, u64(0)
		for p, i in b {
			nearest, off := 0, max(int)
			for s, k in steps {
				d := (int(p[channel]) - s) * (int(p[channel]) - s)
				if d < off do nearest, off = k, d
			}
			error += off
			bits |= u64(nearest) << uint(i * 3)
		}
		if error < best_error do best_error, best, picks = error, ends, bits
	}
	out[0], out[1] = best[0], best[1]
	for i in 0 ..< uint(6) do out[2 + i] = u8(picks >> (i * 8))
}

@(private)
read_line :: proc(data: []byte, b: ^[16][4]u8, channel: int) {
	steps := line_steps(data[0], data[1])
	picks: u64
	for i in 0 ..< uint(6) do picks |= u64(data[2 + i]) << (i * 8)
	for &p, i in b do p[channel] = u8(steps[picks >> uint(i * 3) & 7])
}

// ---------------------------------------------------------------- four channels

@(private)
WEIGHTS := [16]int{0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64}

@(private)
Ends :: struct {
	v: [2][4]int, // 7 bits
	p: [2]int,    // the lowest bit of all four
}

// Nearest ends that can be written.
@(private)
round_ends :: proc(a, b: [4]f32) -> (e: Ends) {
	for want, i in ([2][4]f32{a, b}) {
		least := max(f32)
		for p in 0 ..< 2 {
			v: [4]int
			off: f32
			for k in 0 ..< 4 {
				v[k] = clamp(int(math.round((want[k] - f32(p)) / 2)), 0, 127)
				d := f32(v[k] * 2 + p) - want[k]
				off += d * d
			}
			if off < least do least, e.v[i], e.p[i] = off, v, p
		}
	}
	return
}

@(private)
pick_steps :: proc(e: Ends, b: ^[16][4]u8) -> (picks: [16]int, error: int) {
	steps: [16][4]int
	for w, i in WEIGHTS do for k in 0 ..< 4 {
		x, y := e.v[0][k] * 2 + e.p[0], e.v[1][k] * 2 + e.p[1]
		steps[i][k] = ((64 - w) * x + w * y + 32) >> 6
	}
	for p, i in b {
		least := max(int)
		for s, k in steps {
			d := 0
			for c in 0 ..< 4 do d += (int(p[c]) - s[c]) * (int(p[c]) - s[c])
			if d < least do least, picks[i] = d, k
		}
		error += least
	}
	return
}

@(private)
write_mode_6 :: proc(out: []byte, b: ^[16][4]u8) {
	mean: [4]f32
	v: [16][4]f32
	for p, i in b {
		v[i] = {f32(p.r), f32(p.g), f32(p.b), f32(p.a)}
		mean += v[i] / 16
	}
	// The way in which the pixels differ most.
	spread: matrix[4, 4]f32
	for q in v {
		d := q - mean
		for i in 0 ..< 4 do for k in 0 ..< 4 do spread[i, k] += d[i] * d[k]
	}
	way := [4]f32{1, 1, 1, 1}
	widest: f32 = -1
	for i in 0 ..< 4 do if spread[i, i] > widest do widest, way = spread[i, i], {spread[0, i], spread[1, i], spread[2, i], spread[3, i]}
	for _ in 0 ..< 8 {
		n := linalg.length(way)
		if n < 1e-6 do break
		way = spread * (way / n)
	}
	n := linalg.length(way)
	way = n > 1e-6 ? way / n : {}
	low, high: f32
	for q in v {
		t := linalg.dot(q - mean, way)
		low, high = min(low, t), max(high, t)
	}
	e := round_ends(linalg.clamp(mean + way * low, 0, 255), linalg.clamp(mean + way * high, 0, 255))
	picks, error := pick_steps(e, b)
	// With the steps fixed, the best ends follow from least squares.
	for _ in 0 ..< 3 {
		if error == 0 do break
		aa, ab, bb: f32
		ax, bx: [4]f32
		for q, i in v {
			t := f32(WEIGHTS[picks[i]]) / 64
			s := 1 - t
			aa += s * s; ab += s * t; bb += t * t
			ax += q * s; bx += q * t
		}
		d := aa * bb - ab * ab
		if abs(d) < 1e-6 do break
		other := round_ends(linalg.clamp((ax * bb - bx * ab) / d, 0, 255), linalg.clamp((bx * aa - ax * ab) / d, 0, 255))
		p, off := pick_steps(other, b)
		if off >= error do break
		e, picks, error = other, p, off
	}
	// The first pixel has one bit less, so it has to be nearer to the first end.
	if picks[0] >= 8 {
		e.v[0], e.v[1] = e.v[1], e.v[0]
		e.p[0], e.p[1] = e.p[1], e.p[0]
		for &p in picks do p = 15 - p
	}
	bits: u128 = 1 << 6
	at: uint = 7
	put :: proc(bits: ^u128, at: ^uint, value: int, count: uint) {
		bits^ |= u128(value) << at^
		at^ += count
	}
	for k in 0 ..< 4 do for i in 0 ..< 2 do put(&bits, &at, e.v[i][k], 7)
	for i in 0 ..< 2 do put(&bits, &at, e.p[i], 1)
	for p, i in picks do put(&bits, &at, p, i == 0 ? 3 : 4)
	for i in 0 ..< uint(16) do out[i] = u8(bits >> (i * 8))
}

@(private)
read_mode_6 :: proc(data: []byte, b: ^[16][4]u8) {
	bits: u128
	for i in 0 ..< uint(16) do bits |= u128(data[i]) << (i * 8)
	at: uint = 7
	take :: proc(bits: u128, at: ^uint, count: uint) -> int {
		defer at^ += count
		return int(bits >> at^ & (1 << count - 1))
	}
	e: Ends
	for k in 0 ..< 4 do for i in 0 ..< 2 do e.v[i][k] = take(bits, &at, 7)
	for i in 0 ..< 2 do e.p[i] = take(bits, &at, 1)
	for &p, i in b {
		w := WEIGHTS[take(bits, &at, i == 0 ? 3 : 4)]
		for k in 0 ..< 4 do p[k] = u8(((64 - w) * (e.v[0][k] * 2 + e.p[0]) + w * (e.v[1][k] * 2 + e.p[1]) + 32) >> 6)
	}
}
