package heightmap

import "core:compress/deflate"
import "core:encoding/endian"
import "core:fmt"

@(private)
Tiff :: struct {
	data:  []byte,
	order: endian.Byte_Order,
}

@(private)
Field :: struct {
	type, count: int,
	at:          int, // where the values start in the file
}

@(private)
Tag :: enum {
	Width = 256, Height = 257, Bits = 258, Compression = 259, Photometric = 262,
	Strip_Offsets = 273, Samples = 277, Rows_Per_Strip = 278, Strip_Sizes = 279,
	Planar = 284, Predictor = 317, Tile_Width = 322, Tile_Height = 323,
	Tile_Offsets = 324, Tile_Sizes = 325, Sample_Format = 339,
}

@(private)
u16_at :: proc(t: ^Tiff, at: int) -> int {
	if at < 0 || at + 2 > len(t.data) do return 0
	return int(endian.unchecked_get_u16le(t.data[at:]) if t.order == .Little else endian.unchecked_get_u16be(t.data[at:]))
}

@(private)
u32_at :: proc(t: ^Tiff, at: int) -> int {
	if at < 0 || at + 4 > len(t.data) do return 0
	return int(endian.unchecked_get_u32le(t.data[at:]) if t.order == .Little else endian.unchecked_get_u32be(t.data[at:]))
}

@(private)
value :: proc(t: ^Tiff, f: Field, i := 0) -> int {
	if i >= f.count do return 0
	return f.type == 3 ? u16_at(t, f.at + i * 2) : u32_at(t, f.at + i * 4)
}

read_tiff :: proc(data: []byte, allocator := context.allocator) -> (m: Image, problem: string) {
	t := Tiff{data = data}
	switch {
	case len(data) < 8: return {}, "not a valid TIFF"
	case data[0] == 'I' && data[1] == 'I': t.order = .Little
	case data[0] == 'M' && data[1] == 'M': t.order = .Big
	case: return {}, "not a valid TIFF"
	}
	switch u16_at(&t, 2) {
	case 42:
	case 43: return {}, "BigTIFF is not supported; export as EXR or RAW"
	case: return {}, "not a valid TIFF"
	}

	fields: map[Tag]Field
	defer delete(fields)
	directory := u32_at(&t, 4)
	for i in 0 ..< u16_at(&t, directory) {
		at := directory + 2 + i * 12
		f := Field{type = u16_at(&t, at + 2), count = u32_at(&t, at + 4), at = at + 8}
		if f.type != 3 && f.type != 4 do continue // only whole numbers matter here
		if f.count * (f.type == 3 ? 2 : 4) > 4 do f.at = u32_at(&t, at + 8)
		fields[Tag(u16_at(&t, at))] = f
	}
	get :: proc(t: ^Tiff, fields: map[Tag]Field, tag: Tag, fallback: int) -> int {
		f, found := fields[tag]
		return found ? value(t, f) : fallback
	}
	w, h := get(&t, fields, .Width, 0), get(&t, fields, .Height, 0)
	if !valid_size(w, h) do return {}, BAD_SIZE
	bits := get(&t, fields, .Bits, 1)
	format := get(&t, fields, .Sample_Format, 1) // 1 whole, 2 signed, 3 real
	samples := get(&t, fields, .Planar, 1) == 1 ? get(&t, fields, .Samples, 1) : 1
	compression := get(&t, fields, .Compression, 1)
	predictor := get(&t, fields, .Predictor, 1)
	switch {
	case format == 1 && (bits == 8 || bits == 16 || bits == 32):
	case format == 2 && (bits == 16 || bits == 32):
	case format == 3 && (bits == 32 || bits == 64):
	case: return {}, fmt.tprintf("%d-bit TIFF of this kind is not supported", bits)
	}
	if samples < 1 || samples > 16 do return {}, "is damaged"
	if predictor == 3 && format != 3 || predictor < 1 || predictor > 3 do return {}, "is damaged"

	tiled := .Tile_Offsets in fields
	bw, bh := w, min(h, get(&t, fields, .Rows_Per_Strip, h))
	offsets, sizes := fields[tiled ? Tag.Tile_Offsets : Tag.Strip_Offsets], fields[tiled ? Tag.Tile_Sizes : Tag.Strip_Sizes]
	if tiled do bw, bh = get(&t, fields, .Tile_Width, 0), get(&t, fields, .Tile_Height, 0)
	if bw < 1 || bh < 1 || bw > MAX_SIDE + 16 || bh > MAX_SIDE + 16 do return {}, "is damaged"

	m = {width = w, height = h, bits = bits}
	if format == 1 && bits <= 16 do m.whole = make([]u16, w * h, allocator)
	else do m.real = make([]f32, w * h, allocator)

	size := bits / 8
	row := bw * samples * size
	block := make([]byte, row * bh)
	defer delete(block)
	across := (w + bw - 1) / bw
	for y0 := 0; y0 < h; y0 += bh {
		for x0 := 0; x0 < w; x0 += bw {
			i := y0 / bh * across + x0 / bw
			from, length := value(&t, offsets, i), value(&t, sizes, i)
			if from <= 0 || length <= 0 || from + length > len(data) do return m, "is cut short"
			rows := tiled ? bh : min(bh, h - y0)
			if p := unpack(data[from:][:length], block[:row * rows], compression); p != "" do return m, p
			for y in 0 ..< min(rows, h - y0) {
				line := block[y * row:][:row]
				order := t.order
				switch predictor {
				case 2: undo_differences(line, size, samples, order)
				case 3:
					undo_float_differences(line, size, samples)
					order = .Little
				}
				for x in 0 ..< min(bw, w - x0) {
					p := line[x * samples * size:]
					at := (y0 + y) * w + x0 + x
					switch {
					case bits == 8:                  m.whole[at] = u16(p[0]) * 257
					case bits == 16 && format == 1:  m.whole[at] = read16(p, order)
					case bits == 16:                 m.real[at] = f32(i16(read16(p, order)))
					case bits == 32 && format == 1:  m.real[at] = f32(f64(read32(p, order)) / f64(max(u32)))
					case bits == 32 && format == 2:  m.real[at] = f32(i32(read32(p, order)))
					case bits == 32:                 m.real[at] = transmute(f32)read32(p, order)
					case:
						v, _ := endian.get_f64(p, order)
						m.real[at] = f32(v)
					}
				}
			}
		}
	}
	// Some writers store white as zero.
	if get(&t, fields, .Photometric, 1) == 0 do for &v in m.whole do v = 65535 - v
	return
}

@(private)
read16 :: #force_inline proc(p: []byte, order: endian.Byte_Order) -> u16 {
	return order == .Little ? endian.unchecked_get_u16le(p) : endian.unchecked_get_u16be(p)
}

@(private)
read32 :: #force_inline proc(p: []byte, order: endian.Byte_Order) -> u32 {
	return order == .Little ? endian.unchecked_get_u32le(p) : endian.unchecked_get_u32be(p)
}

// Every value was stored as the difference to the one before.
@(private)
undo_differences :: proc(line: []byte, size, samples: int, order: endian.Byte_Order) {
	step := size * samples
	for i := step; i + size <= len(line); i += size {
		switch size {
		case 1: line[i] += line[i - step]
		case 2: endian.put_u16(line[i:], order, read16(line[i:], order) + read16(line[i - step:], order))
		case 4: endian.put_u32(line[i:], order, read32(line[i:], order) + read32(line[i - step:], order))
		}
	}
}

// Bytes were split into planes, highest first, and then stored as differences.
// Leaves little-endian numbers.
@(private)
undo_float_differences :: proc(line: []byte, size, samples: int) {
	for i in samples ..< len(line) do line[i] += line[i - samples]
	planes := make([]byte, len(line), context.temp_allocator)
	copy(planes, line)
	count := len(line) / size
	for i in 0 ..< count {
		for b in 0 ..< size do line[i * size + b] = planes[(size - 1 - b) * count + i]
	}
}

@(private)
unpack :: proc(packed, out: []byte, compression: int) -> string {
	SHORT :: "is cut short"
	switch compression {
	case 1:
		if len(packed) < len(out) do return SHORT
		copy(out, packed)
	case 8, 32946:
		unpacked: [dynamic]byte
		defer delete(unpacked)
		if err := deflate.decompress_zlib(&unpacked, packed); err != nil do return fmt.tprintf("cannot be unpacked (%v)", err)
		if len(unpacked) < len(out) do return SHORT
		copy(out, unpacked[:])
	case 32773:
		n := 0
		for i := 0; i < len(packed) && n < len(out); {
			code := int(i8(packed[i]))
			i += 1
			if code >= 0 {
				count := min(code + 1, len(packed) - i, len(out) - n)
				copy(out[n:], packed[i:][:count])
				n += count
				i += code + 1
			} else if code != -128 && i < len(packed) {
				for _ in 0 ..< min(1 - code, len(out) - n) {
					out[n] = packed[i]
					n += 1
				}
				i += 1
			}
		}
		if n < len(out) do return SHORT
	case 5:
		if !unpack_lzw(packed, out) do return SHORT
	case:
		return fmt.tprintf("TIFF compression %d is not supported; export without compression", compression)
	}
	return ""
}

@(private)
unpack_lzw :: proc(packed, out: []byte) -> bool {
	CLEAR :: 256
	END   :: 257
	// A string is an earlier string in `out`, one byte longer.
	starts, lengths: [4097]int
	next, width, previous := 258, uint(9), -1
	last_start, last_length := 0, 0
	bits, have: uint
	n := 0
	for i := 0; n < len(out); {
		for have < width {
			if i >= len(packed) do return false
			bits = bits << 8 | uint(packed[i])
			have += 8
			i += 1
		}
		code := int(bits >> (have - width)) & (1 << width - 1)
		have -= width
		if code == END do break
		if code == CLEAR {
			next, width, previous = 258, 9, -1
			continue
		}
		start := n
		length: int
		if code < 256 {
			out[n] = byte(code)
			length = 1
		} else {
			if previous < 0 || code > next || code == next && next > 4095 do return false
			from: int
			if code == next do from, length = last_start, last_length + 1
			else do from, length = starts[code], lengths[code]
			length = min(length, len(out) - n)
			for k in 0 ..< length do out[n + k] = out[from + k] // may overlap
		}
		if previous >= 0 && next < 4096 {
			starts[next], lengths[next] = last_start, last_length + 1
			next += 1
		}
		n += length
		last_start, last_length, previous = start, length, code
		if next >= 1 << width - 1 && width < 12 do width += 1
	}
	return n == len(out)
}
