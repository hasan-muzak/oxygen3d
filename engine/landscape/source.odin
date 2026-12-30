package landscape

import "core:fmt"
import "core:hash"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"

// Landscapes that are too large to be in memory with all their samples. One landscape of coarse samples always is; finer ones
// are asked for in squares around the eye. They are made from the coarse ones, or read from a file that was made before.
// Level 0 has the spacing of the coarse samples, and each next one half of it.

Source :: struct {
	coarse: ^Landscape,
	signs:  ^Signs, // of the coarse one
	levels: int, // finer than the coarse one
	seed:   u32,
	file:   ^os.File, // nil when squares are made
	places: []i64, // where each level begins in the file
}

level_size :: proc(s: ^Source, level: int) -> int { return s.coarse.size << uint(level) }
level_spacing :: proc(s: ^Source, level: int) -> f64 { return s.coarse.spacing / f64(int(1) << uint(level)) }

// Fills a square of `size` samples from `low` on, and its signs at half the size. What lies outside repeats the edge.
fill_square :: proc(s: ^Source, level: int, low: [2]int, size: int, heights: []f32, cover, marks: [][4]u8) -> bool {
	if s.file != nil do return read_square(s, level, low, size, heights, cover, marks)
	Square :: struct {
		s:            ^Source,
		level, size:  int,
		low:          [2]int,
		heights:      []f32,
		cover, marks: [][4]u8,
	}
	q := Square{s, level, size, low, heights, cover, marks}
	share_work(size / 2, &q, proc(q: ^Square, row: int) {
		n := level_size(q.s, q.level)
		spacing := level_spacing(q.s, q.level)
		for y in row * 2 ..< row * 2 + 2 do for x in 0 ..< q.size {
			at := [2]int{clamp(q.low.x + x, 0, n - 1), clamp(q.low.y + y, 0, n - 1)}
			q.heights[y * q.size + x] = fine_height(q.s, q.level, linalg.to_f64(at) * spacing)
		}
		for x in 0 ..< q.size / 2 {
			at := ([2]f64{f64(clamp(q.low.x + x * 2, 0, n - 2)), f64(clamp(q.low.y + row * 2, 0, n - 2))} + 0.5) * spacing
			q.cover[row * (q.size / 2) + x], q.marks[row * (q.size / 2) + x] = fine_signs(q.s, q.level, at)
		}
	})
	return true
}

// Depends on nothing but the place, so squares agree wherever they meet. What is finer than the samples of a level is left out.
@(private)
fine_height :: proc(s: ^Source, level: int, at: [2]f64) -> f32 {
	l := s.coarse
	// Samples of finer levels lie between those of the coarse one, which keep their places.
	h := smooth_sample(l.height, l.size, at / l.spacing)
	if level == 0 do return h
	d := l.spacing
	slope := [2]f32{sample(l.height, l.size, (at + {d, 0}) / d) - sample(l.height, l.size, (at - {d, 0}) / d), sample(l.height, l.size, (at + {0, d}) / d) - sample(l.height, l.size, (at - {0, d}) / d)} / f32(2 * d)
	steep := min(linalg.length(slope), 1.5)
	wide := d * 2
	for i in 0 ..< level {
		rough := value(at / wide, s.seed + 60 + u32(i))
		// Rocks have edges, meadows are soft.
		rough = math.lerp(rough, 1 - 2 * abs(rough), clamp(steep * 1.4 - 0.4, 0, 1))
		h += rough * f32(wide) * (0.006 + 0.07 * steep * steep)
		wide /= 2
	}
	return h
}

@(private)
fine_signs :: proc(s: ^Source, level: int, at: [2]f64) -> (cover, marks: [4]u8) {
	n := s.signs.size
	wide := s.coarse.spacing * 2
	// Borders of coarse signs would be straight lines from close by.
	q := at / wide - 0.5
	if level > 0 do q += [2]f64{f64(value(at / (wide * 0.7), s.seed + 80)), f64(value(at / (wide * 0.7), s.seed + 81))} * 0.45
	x, y := clamp(q.x, 0, f64(n - 1)), clamp(q.y, 0, f64(n - 1))
	i, j := min(int(x), n - 2), min(int(y), n - 2)
	u, v := f32(x - f64(i)), f32(y - f64(j))
	a, b: [4]f32
	for o in ([4][2]int{{0, 0}, {1, 0}, {0, 1}, {1, 1}}) {
		k := (j + o.y) * n + i + o.x
		w := (o.x == 1 ? u : 1 - u) * (o.y == 1 ? v : 1 - v)
		a += linalg.to_f32(s.signs.cover[k]) * w
		b += linalg.to_f32(s.signs.marks[k]) * w
	}
	near := s.signs.marks[(v > 0.5 ? j + 1 : j) * n + (u > 0.5 ? i + 1 : i)]
	for k in 0 ..< 4 do cover[k] = u8(a[k] + 0.5)
	return cover, {u8(b.x + 0.5), u8(b.y + 0.5), near.z, near.w}
}

// A smooth curve through the samples (Catmull and Rom), so that no coarse edges are seen from close by.
@(private)
smooth_sample :: proc(values: []f32, size: int, p: [2]f64) -> f32 {
	x, y := clamp(p.x, 0, f64(size - 1)), clamp(p.y, 0, f64(size - 1))
	i, j := int(x), int(y)
	u, v := f32(x - f64(i)), f32(y - f64(j))
	curve :: proc(a, b, c, d, t: f32) -> f32 { return b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a))) }
	rows: [4]f32
	for &r, k in rows {
		row := values[clamp(j + k - 1, 0, size - 1) * size:][:size]
		r = curve(row[max(i - 1, 0)], row[i], row[min(i + 1, size - 1)], row[min(i + 2, size - 1)], u)
	}
	return curve(rows[0], rows[1], rows[2], rows[3], v)
}

// ---------------------------------------------------------------- files

// All levels, cut into tiles of the same length, so that each is found without a table.
@(private)
STORE :: 256 // samples along a tile of a file

@(private)
Store_Head :: struct #packed {
	magic, version: u32,
	size, levels:   u32, // of the coarse samples
	spacing:        f64,
	climate:        Climate,
}

@(private)
Store_Tile :: struct #packed {
	low, high: f32, // metres for 0 and 65535
	check:     u32, // of all that follows
	heights:   [STORE * STORE]u16,
	cover:     [STORE / 2 * STORE / 2][4]u8,
	marks:     [STORE / 2 * STORE / 2][4]u8,
}

@(private)
STORE_MAGIC :: u32(0x534c_4c4f) // "OLLS"

@(private)
find_places :: proc(size, levels: int) -> []i64 {
	places := make([]i64, levels + 2) // the last one is the end
	places[0] = size_of(Store_Head)
	for level in 0 ..= levels {
		n := i64((size << uint(level)) + STORE - 1) / STORE
		places[level + 1] = places[level] + n * n * size_of(Store_Tile)
	}
	return places
}

store_bytes :: proc(size, levels: int) -> i64 {
	places := find_places(size, levels)
	defer delete(places)
	return places[levels + 1]
}

// Writes all levels of a source. The file has its name only when it is complete.
store :: proc(s: ^Source, path: string) -> (problem: string) {
	fresh := fmt.tprintf("%s.new", path)
	f, err := os.open(fresh, {.Write, .Create, .Trunc})
	if err != nil do return fmt.tprintf("cannot write %s (%v)", fresh, err)
	written := false
	defer if !written {
		os.close(f)
		_ = os.remove(fresh)
	}
	head := Store_Head{STORE_MAGIC, 1, u32(s.coarse.size), u32(s.levels), s.coarse.spacing, s.coarse.climate}
	if _, err = os.write(f, mem.ptr_to_bytes(&head)); err != nil do return fmt.tprintf("cannot write %s (%v)", fresh, err)
	heights := make([]f32, STORE * STORE)
	t := new(Store_Tile)
	defer {
		delete(heights)
		free(t)
	}
	for level in 0 ..= s.levels {
		n := (level_size(s, level) + STORE - 1) / STORE
		for y in 0 ..< n do for x in 0 ..< n {
			if !fill_square(s, level, {x, y} * STORE, STORE, heights, t.cover[:], t.marks[:]) do return "cannot read the source"
			t.low, t.high = math.INF_F32, -math.INF_F32
			for h in heights do t.low, t.high = min(t.low, h), max(t.high, h)
			t.high = max(t.high, t.low + 0.01)
			for h, i in heights do t.heights[i] = u16((h - t.low) / (t.high - t.low) * 65535 + 0.5)
			t.check = hash.crc32(mem.ptr_to_bytes(t)[offset_of(Store_Tile, heights):])
			if _, err = os.write(f, mem.ptr_to_bytes(t)); err != nil do return fmt.tprintf("cannot write %s (%v)", fresh, err)
		}
	}
	os.close(f)
	written = true
	if err = os.rename(fresh, path); err != nil do return fmt.tprintf("cannot replace %s (%v)", path, err)
	return
}

// Reads the coarse samples; the others stay in the file. Close with `close_source`.
open_source :: proc(path: string) -> (s: ^Source, problem: string) {
	f, err := os.open(path)
	if err != nil do return nil, fmt.tprintf("cannot read %s (%v)", path, err)
	head: Store_Head
	n, _ := os.read_at(f, mem.ptr_to_bytes(&head), 0)
	length, _ := os.file_size(f)
	if n != size_of(head) || head.magic != STORE_MAGIC || head.version != 1 || head.size < 64 || head.size > 8192 || head.size % 2 != 0 || head.levels > 8 || !(head.spacing > 0) || length != store_bytes(int(head.size), int(head.levels)) {
		os.close(f)
		return nil, fmt.tprintf("%s is no large landscape, or is damaged", path)
	}
	s = new(Source)
	s.file, s.levels, s.places = f, int(head.levels), find_places(int(head.size), int(head.levels))
	s.coarse = make_landscape(int(head.size), head.spacing)
	s.coarse.climate = head.climate
	s.signs = new_clone(make_signs(s.coarse))
	if !read_square(s, 0, {0, 0}, s.coarse.size, s.coarse.base, s.signs.cover, s.signs.marks) {
		destroy(s.coarse)
		close_source(s)
		return nil, fmt.tprintf("%s is damaged", path)
	}
	compose(s.coarse, whole(s.coarse))
	return
}

// The coarse landscape and signs that a file brought belong to whoever opened it; those of a made source to its maker.
close_source :: proc(s: ^Source) {
	if s == nil do return
	if s.file != nil {
		os.close(s.file)
		destroy_signs(s.signs)
		free(s.signs)
	}
	delete(s.places)
	free(s)
}

@(private)
read_square :: proc(s: ^Source, level: int, low: [2]int, size: int, heights: []f32, cover, marks: [][4]u8) -> bool {
	n := level_size(s, level)
	across := (n + STORE - 1) / STORE
	t := new(Store_Tile)
	defer free(t)
	first := [2]int{clamp(low.x, 0, n - 1), clamp(low.y, 0, n - 1)} / STORE
	last := [2]int{clamp(low.x + size - 1, 0, n - 1), clamp(low.y + size - 1, 0, n - 1)} / STORE
	for ty in first.y ..= last.y do for tx in first.x ..= last.x {
		place := s.places[level] + i64(ty * across + tx) * size_of(Store_Tile)
		if got, _ := os.read_at(s.file, mem.ptr_to_bytes(t), place); got != size_of(Store_Tile) do return false
		if t.check != hash.crc32(mem.ptr_to_bytes(t)[offset_of(Store_Tile, heights):]) do return false
		// All samples of the square whose nearest place inside the landscape is on this tile.
		a := [2]int{tx, ty} * STORE - low
		b := a + STORE
		if tx == 0 do a.x = 0
		if ty == 0 do a.y = 0
		if tx == across - 1 do b.x = size
		if ty == across - 1 do b.y = size
		a, b = linalg.max(a, [2]int{0, 0}), linalg.min(b, [2]int{size, size})
		scale := (t.high - t.low) / 65535
		for y in a.y ..< b.y do for x in a.x ..< b.x {
			i, j := clamp(low.x + x, 0, n - 1) - tx * STORE, clamp(low.y + y, 0, n - 1) - ty * STORE
			heights[y * size + x] = t.low + f32(t.heights[j * STORE + i]) * scale
			if x % 2 == 0 && y % 2 == 0 {
				k, m := y / 2 * (size / 2) + x / 2, j / 2 * (STORE / 2) + i / 2
				cover[k], marks[k] = t.cover[m], t.marks[m]
			}
		}
	}
	return true
}
