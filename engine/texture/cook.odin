package texture

import "core:fmt"
import "core:hash"
import "core:image"
import _ "core:image/jpeg"
import _ "core:image/png"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Makes files of pages from pictures. Smaller copies are made from numbers that may be averaged: colours as light, normals
// as directions. What normals lose in length while they are averaged is roughness that was in the bumps, and is added to
// it (Toksvig 2005).
//
// A single picture may be one of light (.hdr), which stays linear and is kept as BC6H.
//
// Planes of a folder: colour with height (BC7; square roots of light), slope (BC5), roughness and occlusion (BC5).

Cook :: struct {
	page:     int, // 64, 128 or 256
	largest:  int, // pictures are made no larger than this
}

DEFAULT_COOK :: Cook{page = 128, largest = MAX_SIZE}

FOLDER_FILES := [4]string{"color", "normal", "arm", "height"}

// A plane while it is worked on. Colours are linear, normals from -1 to 1 with their length kept.
@(private)
Plane :: struct {
	format: Block_Format,
	pixels: [][4]f32,
}

// Files that a picture is made from. Empty when one is missing.
sources_of :: proc(path: string, kind: Kind) -> (files: [4]string, problem: string) {
	if kind != .Folder {
		if kind == .Data && is_light(path) do return files, fmt.tprintf("%s holds light, not numbers", path)
		if !os.exists(path) do return files, fmt.tprintf("cannot find %s", path)
		files[0] = path
		return
	}
	for name, i in FOLDER_FILES {
		for ending in ([3]string{"png", "jpg", "jpeg"}) {
			at := fmt.tprintf("%s/%s.%s", path, name, ending)
			if files[i] == "" && os.exists(at) do files[i] = at
		}
		if files[i] == "" do return files, fmt.tprintf("no %s.jpg or .png in %s", name, path)
	}
	return
}

// Changes with every byte of the files and with everything that decides what is made from them.
source_hash :: proc(files: [4]string, kind: Kind, how: Cook) -> (h: u64, problem: string) {
	numbers := [5]u64{VERSION, u64(kind), u64(how.page), u64(how.largest), BORDER}
	h = hash.fnv64a(mem.slice_to_bytes(numbers[:]))
	for f in files do if f != "" {
		data, err := os.read_entire_file(f, context.allocator)
		if err != nil do return 0, fmt.tprintf("cannot read %s (%v)", f, err)
		h = h * 1099511628211 ~ hash.murmur64a(data)
		delete(data)
	}
	return
}

// Name of the file for a picture, in the temporary allocator.
cooked_name :: proc(folder, path: string, kind: Kind) -> string {
	short, _ := strings.replace_all(path, "/", "-", context.temp_allocator)
	return fmt.tprintf("%s/%s-%08x.tiles", folder, filepath.base(short), hash.crc32(transmute([]byte)path, u32(kind)))
}

// Makes the file unless it is there and up to date. `problem` is empty on success and lives in the temporary allocator.
cook :: proc(path: string, kind: Kind, out: string, how := DEFAULT_COOK) -> (made: bool, problem: string) {
	files: [4]string
	if files, problem = sources_of(path, kind); problem != "" do return
	source: u64
	if source, problem = source_hash(files, kind, how); problem != "" do return
	if old, wrong := open_file(out); wrong == "" {
		same := old.header.source == source
		close_file(&old)
		if same do return false, ""
	}
	planes: [MAX_PLANES]Plane
	count, width, height: int
	defer for p in planes do delete(p.pixels)
	if planes, count, width, height, problem = import_planes(files, kind, how); problem != "" do return
	return true, write_file(out, kind, planes[:count], width, height, how.page, source)
}

// ---------------------------------------------------------------- importing

@(private)
light_of :: proc(v: f32) -> f32 { return v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4) }

@(private)
import_planes :: proc(files: [4]string, kind: Kind, how: Cook) -> (planes: [MAX_PLANES]Plane, count, width, height: int, problem: string) {
	pictures: [4][][4]f32
	sizes: [4][2]int
	defer for p in pictures do delete(p)
	for f, i in files do if f != "" {
		if pictures[i], sizes[i], problem = read_pixels(f); problem != "" do return
		width, height = max(width, sizes[i].x), max(height, sizes[i].y)
	}
	// Powers of two, so that every mip is half of the one before and both ends meet.
	round :: proc(v, most: int) -> int {
		n := 4
		for n * 2 <= most && f64(n) * 1.5 <= f64(v) do n *= 2
		return n
	}
	most := clamp(how.largest, 4, MAX_SIZE)
	width, height = round(width, most), round(height, most)
	// The longer side fills a page, or the picture would be repeated in it.
	for max(width, height) < how.page do width, height = width * 2, height * 2
	n := width * height
	for f, i in files do if pictures[i] != nil {
		if i == 0 && kind != .Data && !is_light(f) do for &p in pictures[i] do p.rgb = {light_of(p.r), light_of(p.g), light_of(p.b)}
		if i == 1 do for &p in pictures[i] {
			// The third part is worked out, since files round it.
			x, y := p.r * 2 - 1, p.g * 2 - 1
			p = {x, y, math.sqrt(max(1 - x * x - y * y, 0)), 0}
			p.xyz = linalg.normalize0(p.xyz)
		}
		if sizes[i] != {width, height} {
			other := resize_pixels(pictures[i], sizes[i], {width, height})
			delete(pictures[i])
			pictures[i] = other
		}
	}
	if kind != .Folder {
		planes[0] = {is_light(files[0]) ? .BC6H : .BC7, pictures[0]}
		pictures[0] = nil
		return planes, 1, width, height, ""
	}
	for &p in planes[:3] do p.pixels = make([][4]f32, n)
	planes[0].format, planes[1].format, planes[2].format = .BC7, .BC5, .BC5
	for i in 0 ..< n {
		c := pictures[0][i]
		planes[0].pixels[i] = {c.r, c.g, c.b, pictures[3][i].r}
		planes[1].pixels[i] = pictures[1][i]
		planes[2].pixels[i] = {pictures[2][i].g, pictures[2][i].r, 0, 0}
	}
	return planes, 3, width, height, ""
}

@(private)
read_pixels :: proc(path: string) -> (out: [][4]f32, size: [2]int, problem: string) {
	if is_light(path) do return read_radiance(path)
	picture, err := image.load_from_file(path)
	if err != nil do return nil, {}, fmt.tprintf("cannot read %s (%v)", path, err)
	defer image.destroy(picture)
	w, h, channels := picture.width, picture.height, picture.channels
	if picture.depth != 8 && picture.depth != 16 || w < 1 || h < 1 || w > MAX_SIZE || h > MAX_SIZE || channels < 1 || channels > 4 {
		return nil, {}, fmt.tprintf("%s: %d x %d with %d channels of %d bits cannot be used", path, w, h, channels, picture.depth)
	}
	raw := picture.pixels[:]
	if len(raw) < w * h * channels * picture.depth / 8 do return nil, {}, fmt.tprintf("%s is damaged", path)
	at :: proc(raw: []byte, i, depth: int) -> f32 {
		return depth == 8 ? f32(raw[i]) / 255 : f32((^u16)(&raw[i * 2])^) / 65535
	}
	out = make([][4]f32, w * h)
	for &p, i in out {
		k := i * channels
		if channels < 3 do p.rgb = at(raw, k, picture.depth)
		else do for c in 0 ..< 3 do p[c] = at(raw, k + c, picture.depth)
		// Without an alpha of its own a picture is solid.
		p.a = channels % 2 == 0 ? at(raw, k + channels - 1, picture.depth) : 1
	}
	return out, {w, h}, ""
}

// Smaller: the mean of all it covers. Larger: a straight line between neighbours. Both ends meet, since pictures repeat.
@(private)
resize_pixels :: proc(from: [][4]f32, a, b: [2]int) -> [][4]f32 {
	across := make([][4]f32, b.x * a.y)
	defer delete(across)
	out := make([][4]f32, b.x * b.y)
	line :: proc(from, to: [][4]f32, n, m, step_from, step_to: int) {
		scale := f32(n) / f32(m)
		for i in 0 ..< m {
			sum: [4]f32
			if n > m {
				low, high := f32(i) * scale, f32(i + 1) * scale
				for k := int(low); f32(k) < high; k += 1 {
					part := min(f32(k + 1), high) - max(f32(k), low)
					sum += from[(k % n) * step_from] * part / scale
				}
			} else {
				at := (f32(i) + 0.5) * scale - 0.5
				k := int(math.floor(at))
				t := at - f32(k)
				sum = from[((k + n) % n) * step_from] * (1 - t) + from[((k + 1) % n) * step_from] * t
			}
			to[i * step_to] = sum
		}
	}
	for y in 0 ..< a.y do line(from[y * a.x:], across[y * b.x:], a.x, b.x, 1, 1)
	for x in 0 ..< b.x do line(across[x:], out[x:], a.y, b.y, b.x, b.x)
	return out
}

@(private)
halve :: proc(from: [][4]f32, w, h: int) -> [][4]f32 {
	nw, nh := max(w / 2, 1), max(h / 2, 1)
	out := make([][4]f32, nw * nh)
	for y in 0 ..< nh do for x in 0 ..< nw {
		x0, y0 := x * w / nw, y * h / nh
		x1, y1 := min(x0 + 1, w - 1), min(y0 + 1, h - 1)
		out[y * nw + x] = (from[y0 * w + x0] + from[y0 * w + x1] + from[y1 * w + x0] + from[y1 * w + x1]) / 4
	}
	return out
}

// Share of the pixels that an alpha of one half leaves standing.
@(private)
coverage :: proc(pixels: [][4]f32, scale: f32) -> f32 {
	n := 0
	for p in pixels do if p.a * scale >= 0.5 do n += 1
	return f32(n) / f32(len(pixels))
}

// What the smaller copies of leaves lose by being averaged, their alpha gets back (Castano 2010).
@(private)
keep_coverage :: proc(pixels: [][4]f32, wanted: f32) -> (scale: f32) {
	low, high: f32 = 0.25, 4
	for _ in 0 ..< 12 {
		scale = (low + high) / 2
		if coverage(pixels, scale) < wanted do low = scale
		else do high = scale
	}
	return (low + high) / 2
}

// ---------------------------------------------------------------- writing

// As they are stored: from 0 to 1, or light.
@(private)
stored :: proc(planes: []Plane, kind: Kind, plane, i: int, alpha: f32) -> (v: [4]f32) {
	p := planes[plane].pixels[i]
	switch {
	case planes[plane].format == .BC6H: return {clamp(p.r, 0, BRIGHTEST), clamp(p.g, 0, BRIGHTEST), clamp(p.b, 0, BRIGHTEST), 1}
	case plane == 1:
		n := linalg.normalize0(p.xyz)
		return {n.x * 0.5 + 0.5, n.y * 0.5 + 0.5, 0, 1}
	case plane == 2:
		// Shorter means that the normals under this pixel point apart.
		length := clamp(linalg.length(planes[1].pixels[i].xyz), 0.01, 1)
		a := p.r * p.r
		spread := (1 - length) / length
		return {clamp(math.sqrt(math.sqrt(clamp(a * a + 2 * spread, 0, 1))), 0, 1), p.g, 0, 1}
	case kind == .Data: return linalg.clamp(p, 0, 1)
	}
	c := linalg.clamp(p, 0, 1)
	return {math.sqrt(c.r), math.sqrt(c.g), math.sqrt(c.b), clamp(p.a * alpha, 0, 1)}
}

@(private)
write_file :: proc(path: string, kind: Kind, planes: []Plane, width, height, page: int, source: u64) -> (problem: string) {
	if !good_page(page) do return fmt.tprintf("pages of %d pixels are not possible", page)
	l := make_layout(width, height, page)
	defer delete_layout(l)
	h := Header{magic = MAGIC, version = VERSION, kind = kind, width = u32(width), height = u32(height), page = u32(page), planes = u32(len(planes)), pages = u32(l.pages), source = source}
	for p, i in planes {
		h.formats[i] = p.format
		h.page_bytes += u32(plane_bytes(p.format, page))
	}
	h.start = u32(mem.align_forward_int(size_of(Header) + l.pages * 4, ALIGN))

	if kind == .Folder do for i in 0 ..< width * height {
		v := stored(planes, kind, 0, i, 1)
		for k in 0 ..< 3 do h.light[k][int(v[k] * 255 + 0.5)] += 1
	}

	side := page_side(page)
	half_side := side / 2
	checks, pixels := make([]u32, l.pages), make([][4]f32, side * side)
	data := make([]byte, h.page_bytes)
	bytes := make([][4]u8, side * side)
	last, last_half := make([][4]f32, side * side * len(planes)), make([][4]f32, half_side * half_side * len(planes))
	defer { delete(checks); delete(pixels); delete(data); delete(bytes); delete(last); delete(last_half) }

	// Under another name until it is whole, so that nobody ever finds half a file.
	os.make_directory_all(filepath.dir(path))
	half := fmt.tprintf("%s.%d.new", path, os.get_pid())
	f, err := os.open(half, {.Write, .Create, .Trunc})
	if err != nil do return fmt.tprintf("cannot write %s (%v)", half, err)
	defer if problem != "" do os.remove(half)
	defer if f != nil do os.close(f)

	put_page :: proc(f: ^os.File, h: ^Header, checks: []u32, data: []byte, page: int) -> bool {
		checks[page] = hash.crc32(data)
		n, err := os.write_at(f, data, i64(h.start) + i64(page) * i64(h.page_bytes))
		return err == nil && n == len(data)
	}
	// `bytes` has room for the pixels of a page.
	press :: proc(f: Block_Format, pixels: [][4]f32, side: int, bytes: [][4]u8, out: []byte) {
		if f == .BC6H {
			compress_light(pixels, side, side, out)
			return
		}
		for v, i in pixels[:side * side] do bytes[i] = {u8(v.r * 255 + 0.5), u8(v.g * 255 + 0.5), u8(v.b * 255 + 0.5), u8(v.a * 255 + 0.5)}
		compress(f, bytes, side, side, out)
	}
	// A square out of one plane of a mip. What lies outside goes on at the other end, since pictures repeat.
	cut_out :: proc(planes: []Plane, kind: Kind, plane: int, size: [2]int, from, to: [2]int, side, row: int, alpha: f32, out: [][4]f32) {
		wrap :: proc(v, n: int) -> int { return (v % n + n) % n }
		for y in 0 ..< side do for x in 0 ..< side {
			sx, sy := wrap(from.x + x, size.x), wrap(from.y + y, size.y)
			out[(to.y + y) * row + to.x + x] = stored(planes, kind, plane, sy * size.x + sx, alpha)
		}
	}

	cut: f32 = 1
	if kind == .Picture do cut = coverage(planes[0].pixels, 1)
	next: [MAX_PLANES]Plane
	defer for p in next do delete(p.pixels)
	size := [2]int{width, height}
	alpha: f32 = 1
	for mip := 0; ; mip += 1 {
		// The next mip, since every page also holds its own smaller copy.
		smaller := [2]int{max(size.x / 2, 1), max(size.y / 2, 1)}
		for p, k in planes do next[k] = {p.format, halve(p.pixels, size.x, size.y)}
		below := next[:len(planes)]
		alpha_below: f32 = 1
		if cut > 0 && cut < 1 do alpha_below = keep_coverage(below[0].pixels, cut)
		if mip < len(l.grids) {
			grid := l.grids[mip]
			for gy in 0 ..< grid.y do for gx in 0 ..< grid.x {
				at := 0
				for p, k in planes {
					cut_out(planes, kind, k, size, {gx * page - BORDER, gy * page - BORDER}, {}, side, side, alpha, pixels)
					press(p.format, pixels, side, bytes, data[at:])
					at += level_bytes(p.format, page, 0)
					cut_out(below, kind, k, smaller, {gx * page / 2 - BORDER / 2, gy * page / 2 - BORDER / 2}, {}, half_side, half_side, alpha_below, pixels)
					press(p.format, pixels, half_side, bytes, data[at:])
					at += level_bytes(p.format, page, 1)
				}
				if !put_page(f, &h, checks, data, page_number(l, mip, gx, gy)) do return fmt.tprintf("cannot write %s", half)
			}
		} else {
			// Several mips in one page. A picture that is not square is repeated until it is.
			s := page >> uint(mip - len(l.grids) + 1)
			to := small_mip_place(page, s)
			for k in 0 ..< len(planes) {
				cut_out(planes, kind, k, size, -BORDER, to - BORDER, s + 2 * BORDER, side, alpha, last[k * side * side:])
				cut_out(below, kind, k, smaller, -BORDER / 2, to / 2 - BORDER / 2, s / 2 + BORDER, half_side, alpha_below, last_half[k * half_side * half_side:])
			}
		}
		if size == {1, 1} do break
		for &p, k in planes {
			delete(p.pixels)
			p.pixels = next[k].pixels
			next[k].pixels = nil
		}
		size, alpha = smaller, alpha_below
	}
	for k in 0 ..< len(planes) do h.mean[k] = stored(planes, kind, k, 0, 1)
	at := 0
	for p, k in planes {
		press(p.format, last[k * side * side:], side, bytes, data[at:])
		at += level_bytes(p.format, page, 0)
		press(p.format, last_half[k * half_side * half_side:], half_side, bytes, data[at:])
		at += level_bytes(p.format, page, 1)
	}
	if !put_page(f, &h, checks, data, l.pages - 1) do return fmt.tprintf("cannot write %s", half)
	h.check = header_check(h, checks)
	_, a := os.write_at(f, mem.ptr_to_bytes(&h), 0)
	_, b := os.write_at(f, mem.slice_to_bytes(checks), size_of(Header))
	if a != nil || b != nil do return fmt.tprintf("cannot write %s", half)
	os.close(f)
	f = nil
	if wrong := os.rename(half, path); wrong != nil do return fmt.tprintf("cannot write %s (%v)", path, wrong)
	return
}
