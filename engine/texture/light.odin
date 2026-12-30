package texture

import "core:bytes"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"

// Pictures of light, brighter than paper: Radiance files (.hdr), and their compression as BC6H, 16 bytes for 4 x 4 pixels
// without alpha. Of its fourteen modes the four with one line through the colours are written: the nearer both ends lie, the
// finer they are kept. All of it happens on the bits of 16-bit floats, which grow like the logarithm of the light.

is_light :: proc(path: string) -> bool { return strings.has_suffix(path, ".hdr") }

BRIGHTEST :: 65504

@(private = "file")
Light_Mode :: struct {
	number: int,
	bits:   uint, // of the first end
	step:   uint, // bits for how far off the second one is, or of the second itself
}

@(private = "file")
LIGHT_MODES := [4]Light_Mode{{0x0f, 16, 4}, {0x0b, 12, 8}, {0x07, 11, 9}, {0x03, 10, 10}}

@(private = "file")
widen :: proc(v: int, bits: uint) -> int {
	if bits >= 15 || v == 0 do return v
	return v == 1 << bits - 1 ? 0xffff : (v << 16 + 0x8000) >> bits
}

@(private = "file")
between :: proc(a, b, w: int) -> int { return ((a * (64 - w) + b * w + 32) >> 6) * 31 >> 6 }

// `pixels` are light, `width` and `height` multiples of 4.
compress_light :: proc(pixels: [][4]f32, width, height: int, out: []byte) {
	assert(width % 4 == 0 && height % 4 == 0 && len(pixels) >= width * height && len(out) >= width * height)
	at := 0
	for by := 0; by < height; by += 4 do for bx := 0; bx < width; bx += 4 {
		b: [16][3]f32
		for y in 0 ..< 4 do for x in 0 ..< 4 {
			p := pixels[(by + y) * width + bx + x]
			for k in 0 ..< 3 do b[y * 4 + x][k] = f32(transmute(u16)f16(p[k] > 0 ? min(p[k], BRIGHTEST) : 0))
		}
		write_light(out[at:], &b)
		at += 16
	}
}

decompress_light :: proc(data: []byte, width, height: int, out: [][4]f32) {
	at := 0
	for by := 0; by < height; by += 4 do for bx := 0; bx < width; bx += 4 {
		b := read_light(data[at:])
		for y in 0 ..< 4 do for x in 0 ..< 4 do out[(by + y) * width + bx + x] = b[y * 4 + x]
		at += 16
	}
}

@(private = "file")
write_light :: proc(out: []byte, b: ^[16][3]f32) {
	mean: [3]f32
	for p in b do mean += p / 16
	spread: matrix[3, 3]f32
	for p in b {
		d := p - mean
		for i in 0 ..< 3 do for k in 0 ..< 3 do spread[i, k] += d[i] * d[k]
	}
	way: [3]f32
	widest: f32 = -1
	for i in 0 ..< 3 do if spread[i, i] > widest do widest, way = spread[i, i], {spread[0, i], spread[1, i], spread[2, i]}
	for _ in 0 ..< 6 {
		n := linalg.length(way)
		if n < 1e-6 do break
		way = spread * (way / n)
	}
	way = linalg.normalize0(way)
	low, high: f32
	for p in b {
		t := linalg.dot(p - mean, way)
		low, high = min(low, t), max(high, t)
	}
	ends := [2][3]f32{mean + way * low, mean + way * high}
	// With the steps fixed, the best ends follow from least squares.
	for _ in 0 ..< 2 {
		aa, ab, bb: f32
		ax, bx: [3]f32
		for p in b {
			t := f32(WEIGHTS[nearest_step(ends[0], ends[1], p)]) / 64
			s := 1 - t
			aa += s * s; ab += s * t; bb += t * t
			ax += p * s; bx += p * t
		}
		d := aa * bb - ab * ab
		if abs(d) < 1e-6 do break
		ends = {(ax * bb - bx * ab) / d, (bx * aa - ax * ab) / d}
	}
	for m in LIGHT_MODES {
		e: [2][3]int
		wide: [2][3]f32
		for i in 0 ..< 2 do for k in 0 ..< 3 {
			x := (clamp(ends[i][k], 0, 0x7bff) + 0.5) * 64 / 31
			e[i][k] = clamp(int(x) >> (16 - m.bits), 0, 1 << m.bits - 1)
			wide[i][k] = f32(widen(e[i][k], m.bits)) * 31 / 64
		}
		picks: [16]int
		for p, i in b do picks[i] = nearest_step(wide[0], wide[1], p)
		// The first pixel has one bit less, so it has to be nearer to the first end.
		if picks[0] >= 8 {
			e[0], e[1] = e[1], e[0]
			for &p in picks do p = 15 - p
		}
		second := e[1]
		if m.step < 10 {
			second = e[1] - e[0]
			most := 1 << (m.step - 1) - 1
			if max(abs(second.x), abs(second.y), abs(second.z)) > most do continue
		}
		bits := u128(m.number)
		at: uint = 5
		put :: proc(bits: ^u128, at: ^uint, value: int, count: uint) {
			bits^ |= u128(value & (1 << count - 1)) << at^
			at^ += count
		}
		for k in 0 ..< 3 do put(&bits, &at, e[0][k], 10)
		for k in 0 ..< 3 {
			put(&bits, &at, second[k], m.step)
			// What the first end has more than ten bits, the highest first.
			for n := m.bits; n > 10; n -= 1 do put(&bits, &at, e[0][k] >> (n - 1), 1)
		}
		for p, i in picks do put(&bits, &at, p, i == 0 ? 3 : 4)
		for i in 0 ..< uint(16) do out[i] = u8(bits >> (i * 8))
		return
	}
}

@(private = "file")
nearest_step :: proc(a, b, p: [3]f32) -> int {
	d := b - a
	n := linalg.dot(d, d)
	if n < 1e-6 do return 0
	t := clamp(linalg.dot(p - a, d) / n, 0, 1)
	// The weights are fifteenths, rounded.
	return int(t * 15 + 0.5)
}

@(private = "file")
read_light :: proc(data: []byte) -> (b: [16][4]f32) {
	bits: u128
	for i in 0 ..< uint(16) do bits |= u128(data[i]) << (i * 8)
	at: uint = 5
	take :: proc(bits: u128, at: ^uint, count: uint) -> int {
		defer at^ += count
		return int(bits >> at^ & (1 << count - 1))
	}
	for m in LIGHT_MODES do if m.number == int(bits & 31) {
		e: [2][3]int
		for k in 0 ..< 3 do e[0][k] = take(bits, &at, 10)
		for k in 0 ..< 3 {
			e[1][k] = take(bits, &at, m.step)
			for n := m.bits; n > 10; n -= 1 do e[0][k] |= take(bits, &at, 1) << (n - 1)
			if m.step < 10 {
				if e[1][k] >= 1 << (m.step - 1) do e[1][k] -= 1 << m.step
				e[1][k] = (e[0][k] + e[1][k]) & (1 << m.bits - 1)
			}
		}
		for &p, i in b {
			w := WEIGHTS[take(bits, &at, i == 0 ? 3 : 4)]
			for k in 0 ..< 3 do p[k] = f32(transmute(f16)u16(between(widen(e[0][k], m.bits), widen(e[1][k], m.bits), w)))
			p.a = 1
		}
	}
	return
}

// ---------------------------------------------------------------- Radiance

@(private)
read_radiance :: proc(path: string) -> (out: [][4]f32, size: [2]int, problem: string) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return nil, {}, fmt.tprintf("cannot read %s (%v)", path, err)
	defer delete(data)
	out, size, problem = parse_radiance(data)
	if problem != "" do problem = fmt.tprintf("%s: %s", path, problem)
	return
}

parse_radiance :: proc(data: []byte) -> (out: [][4]f32, size: [2]int, problem: string) {
	defer if problem != "" {
		delete(out)
		out = nil
	}
	rest := data
	line :: proc(rest: ^[]byte) -> (s: string, ok: bool) {
		n := bytes.index_byte(rest^, '\n')
		if n < 0 || n > 4096 do return "", false
		s = strings.trim_right_space(string(rest[:n]))
		rest^ = rest[n + 1:]
		return s, true
	}
	first, ok := line(&rest)
	if !ok || !strings.has_prefix(first, "#?") do return nil, {}, "this is no Radiance file"
	exposure: f32 = 1
	for {
		s: string
		if s, ok = line(&rest); !ok do return nil, {}, "the header ends too soon"
		if s == "" do break
		if strings.has_prefix(s, "FORMAT=") && s != "FORMAT=32-bit_rle_rgbe" do return nil, {}, fmt.tprintf("%s cannot be read, only 32-bit_rle_rgbe", s[7:])
		if strings.has_prefix(s, "EXPOSURE=") {
			v, good := strconv.parse_f32(strings.trim_space(s[9:]))
			if !good || !(v > 0) || math.is_inf(v) do return nil, {}, "its exposure is no number"
			exposure *= v
		}
	}
	s: string
	if s, ok = line(&rest); !ok do return nil, {}, "the header ends too soon"
	parts := strings.fields(s, context.temp_allocator)
	if len(parts) != 4 || parts[0] != "-Y" || parts[2] != "+X" do return nil, {}, "only pictures that go from left to right and down can be read"
	h, a := strconv.parse_int(parts[1], 10)
	w, b := strconv.parse_int(parts[3], 10)
	if !a || !b || w < 1 || h < 1 || w > MAX_SIZE || h > MAX_SIZE do return nil, {}, fmt.tprintf("%s x %s pixels cannot be used", parts[3], parts[1])
	// Even the tightest row takes some bytes, so a short file cannot ask for much memory.
	if len(rest) < h * 4 do return nil, {}, "it ends too soon"
	size = {w, h}
	out = make([][4]f32, w * h)
	row := make([][4]u8, w)
	defer delete(row)
	for y in 0 ..< h {
		if problem = read_row(&rest, row); problem != "" do return
		for p, x in row {
			scale := p.a == 0 ? 0 : math.ldexp(f32(1), int(p.a) - 136) / exposure
			out[y * w + x] = {f32(p.r) * scale, f32(p.g) * scale, f32(p.b) * scale, 1}
		}
	}
	return
}

@(private = "file")
read_row :: proc(rest: ^[]byte, row: [][4]u8) -> (problem: string) {
	SHORT :: "it ends too soon"
	w := len(row)
	if len(rest) < 4 do return SHORT
	if w >= 8 && w < 32768 && rest[0] == 2 && rest[1] == 2 && rest[2] < 128 {
		if int(rest[2]) << 8 | int(rest[3]) != w do return "a row has another width"
		rest^ = rest[4:]
		for k in 0 ..< 4 do for x := 0; x < w; {
			if len(rest) < 2 do return SHORT
			n := int(rest[0])
			run := n > 128
			if run do n -= 128
			if n == 0 || x + n > w do return "a row is too long"
			if len(rest) < (run ? 2 : n + 1) do return SHORT
			for i in 0 ..< n do row[x + i][k] = rest[run ? 1 : i + 1]
			rest^ = rest[run ? 2 : n + 1:]
			x += n
		}
		return
	}
	// The old way: single pixels, and marks that repeat the last one.
	shift: uint
	for x := 0; x < w; {
		if len(rest) < 4 do return SHORT
		p := [4]u8{rest[0], rest[1], rest[2], rest[3]}
		rest^ = rest[4:]
		if p.r != 1 || p.g != 1 || p.b != 1 {
			row[x] = p
			x += 1
			shift = 0
			continue
		}
		if x == 0 || shift > 16 do return "a row is damaged"
		n := int(p.a) << shift
		if x + n > w do return "a row is too long"
		for i in 0 ..< n do row[x + i] = row[x - 1]
		x += n
		shift += 8
	}
	return
}
