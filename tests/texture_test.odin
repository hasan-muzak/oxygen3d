package tests

import "../engine/render"
import "../engine/texture"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/rand"
import "core:os"
import "core:testing"
import stbi "vendor:stb/image"

@(private = "file")
noise_picture :: proc(w, h: int, seed: f64) -> [][4]u8 {
	out := make([][4]u8, w * h)
	for y in 0 ..< h do for x in 0 ..< w {
		u, v := f64(x) / f64(w) * 2 * math.PI, f64(y) / f64(h) * 2 * math.PI // both ends meet
		a := 0.5 + 0.25 * math.sin(3 * u + seed) + 0.25 * math.sin(5 * v + 2 * math.sin(u))
		b := 0.5 + 0.3 * math.sin(7 * u + 4 * v)
		out[y * w + x] = {u8(a * 200 + 20), u8(b * 180 + 30), u8(a * b * 255), u8(a * 255)}
	}
	return out
}

@(private = "file")
decibels :: proc(a, b: [][4]u8, channels: int) -> f64 {
	sum := 0.0
	for p, i in a do for k in 0 ..< channels do sum += math.pow(f64(p[k]) - f64(b[i][k]), 2)
	return 10 * math.log10(255 * 255 / max(sum / f64(len(a) * channels), 1e-9))
}

@(private = "file")
save_png :: proc(path: cstring, w, h: int, p: [][4]u8) -> bool { return stbi.write_png(path, i32(w), i32(h), 4, raw_data(p), auto_cast (w * 4)) != 0 }

// What the blocks give back is close to what went in.
@(test)
blocks_keep_the_picture :: proc(t: ^testing.T) {
	N :: 256
	p := noise_picture(N, N, 1)
	defer delete(p)
	back, data := make([][4]u8, N * N), make([]byte, N * N)
	defer delete(back)
	defer delete(data)
	// Four channels that hardly follow each other are the worst there is for BC7.
	for least, f in (#partial [texture.Block_Format]f64{.BC4 = 45, .BC5 = 45, .BC7 = 37}) {
		if f == .BC6H do continue // see light_keeps_its_strength
		channels := f == .BC4 ? 1 : f == .BC5 ? 2 : 4
		texture.compress(f, p, N, N, data)
		texture.decompress(f, data, N, N, back)
		d := decibels(p, back, channels)
		log.infof("%v: %.1f dB", f, d)
		testing.expectf(t, d > least, "%v: only %.1f dB", f, d)
	}
	// It is meant for those that do, as colours and heights of real pictures mostly do.
	for &q in p do q = {q.a, q.a / 2 + 40, q.a / 3 + 20, 255 - q.a}
	texture.compress(.BC7, p, N, N, data)
	texture.decompress(.BC7, data, N, N, back)
	d := decibels(p, back, 4)
	log.infof("BC7, channels that follow each other: %.1f dB", d)
	testing.expectf(t, d > 45, "only %.1f dB", d)
	// Plain areas come back exactly, or within the one step that 7 bits and a shared one allow.
	flat: [16][4]u8
	for c in ([][4]u8{{0, 0, 0, 0}, {255, 255, 255, 255}, {17, 200, 90, 255}}) {
		for &q in flat do q = c
		texture.compress(.BC7, flat[:], 4, 4, data)
		texture.decompress(.BC7, data, 4, 4, back[:16])
		for q in back[:16] do for k in 0 ..< 4 do testing.expectf(t, abs(int(q[k]) - int(c[k])) <= 1, "%v became %v", c, q)
	}
}

@(test)
pages_have_their_places :: proc(t: ^testing.T) {
	for page in ([?]int{64, 128, 256}) do for size in ([?][2]int{{256, 256}, {2048, 512}, {512, 4096}, {8192, 8192}}) {
		l := texture.make_layout(size.x, size.y, page)
		defer texture.delete_layout(l)
		for p in 0 ..< l.pages {
			mip, x, y := texture.page_place(l, p)
			testing.expect_value(t, texture.page_number(l, mip, x, y), p)
			if mip < len(l.grids) {
				up := texture.parent_page(l, mip, x, y)
				testing.expect(t, up > p && up < l.pages)
				m, _, _ := texture.page_place(l, up)
				testing.expect_value(t, m, mip + 1)
			}
		}
		// Small mips do not touch each other, with their borders.
		boxes: [dynamic; 16][4]int
		for s := page / 2; s >= 1; s /= 2 {
			at := texture.small_mip_place(page, s)
			b := [4]int{at.x - texture.BORDER, at.y - texture.BORDER, at.x + s + texture.BORDER, at.y + s + texture.BORDER}
			testing.expectf(t, b.x >= 0 && b.y >= 0 && b.z <= texture.page_side(page) && b.w <= texture.page_side(page), "%d of %d lies outside: %v", s, page, b)
			for o in boxes do testing.expectf(t, b.x >= o.z || o.x >= b.z || b.y >= o.w || o.y >= b.w, "%v lies over %v", b, o)
			append(&boxes, b)
		}
	}
}

// Under a long, wild life of the cache, every entry of the table names the nearest coarser page that is there, and no slot
// is filled while a frame that could read it may still be on its way.
@(test)
the_table_never_lies :: proc(t: ^testing.T) {
	rand.reset(7)
	FLIGHT :: 3
	c: texture.Cache
	texture.init_cache(&c, 40, FLIGHT)
	defer texture.destroy_cache(&c)
	sizes := [?][2]int{{1024, 1024}, {2048, 512}, {512, 512}}
	for size in sizes {
		s := texture.add_space(&c, size.x, size.y, 128)
		tail := c.spaces[s].first + c.spaces[s].count - 1
		testing.expect(t, !texture.ready(&c, s))
		slot, ok := texture.take_slot(&c, tail, true)
		testing.expect(t, ok)
		texture.place_page(&c, tail, slot)
		testing.expect(t, texture.ready(&c, s))
	}
	history: [FLIGHT][]texture.Entry // tables of the frames that may still be on their way
	defer for h in history do delete(h)
	for frame in 0 ..< 1500 {
		texture.next_frame(&c)
		if frame % 97 == 96 {
			// Another number of places, in other memory: older frames go on reading the old one.
			was := make([]texture.Slot, len(c.slots), context.temp_allocator)
			copy(was, c.slots)
			moves := texture.resize_cache(&c, 20 + rand.int_max(60))
			for s, k in c.slots do if s.page != texture.NO_PAGE {
				from := k
				for m in moves do if m.to == k do from = m.from
				testing.expectf(t, was[from].page == s.page && int(c.in_slot[s.page]) == k, "page %d is not where it was brought", s.page)
			}
			for &h in history {
				delete(h)
				h = nil
			}
		}
		texture.keep_free(&c, 6)
		around := rand.int_max(len(c.table))
		for _ in 0 ..< 12 {
			page := (around + rand.int_max(20)) % len(c.table)
			if !texture.use_page(&c, page) do continue
			texture.start_page(&c, page)
			slot, ok := texture.take_slot(&c, page)
			if !ok do continue
			for h in history do for e in h do if int(e.slot) == slot {
				testing.expectf(t, false, "frame %d fills slot %d, which a frame on its way reads", frame, slot)
				return
			}
			texture.place_page(&c, page, slot)
		}
		delete(history[frame % FLIGHT])
		history[frame % FLIGHT] = make([]texture.Entry, len(c.table))
		copy(history[frame % FLIGHT], c.table[:])
		if frame % 10 != 0 do continue
		for s in c.spaces do for at in 0 ..< s.count {
			p, coarser := at, 0
			for c.in_slot[s.first + p] == texture.NO_PAGE {
				mip, x, y := texture.page_place(s.layout, p)
				p = texture.parent_page(s.layout, mip, x, y)
				coarser += 1
			}
			e := c.table[s.first + at]
			if int(e.slot) != int(c.in_slot[s.first + p]) || int(e.coarser) != coarser {
				testing.expectf(t, false, "frame %d, page %d: %v instead of slot %d, %d coarser", frame, at, e, c.in_slot[s.first + p], coarser)
				return
			}
		}
	}
	testing.expect(t, c.evicted > 100)
	log.infof("%d pages came, %d went, %d found no slot", c.filled, c.evicted, c.refused)
	_, pinned := texture.occupied(&c)
	testing.expect_value(t, pinned, len(sizes))
}

// More is seen than fits: what is there stays, instead of going around in circles.
@(test)
a_full_cache_stays_calm :: proc(t: ^testing.T) {
	c: texture.Cache
	texture.init_cache(&c, 20, 3)
	defer texture.destroy_cache(&c)
	s := texture.add_space(&c, 1024, 1024, 128)
	tail := c.spaces[s].count - 1
	slot, _ := texture.take_slot(&c, tail, true)
	texture.place_page(&c, tail, slot)
	for _ in 0 ..< 200 {
		texture.next_frame(&c)
		texture.keep_free(&c, 4)
		for page in 0 ..< 60 do if texture.use_page(&c, page) {
			texture.start_page(&c, page)
			if k, ok := texture.take_slot(&c, page); ok do texture.place_page(&c, page, k)
		}
	}
	testing.expect_value(t, c.evicted, 0)
	testing.expect_value(t, c.filled, 20)
	// A place that was left makes room for the next.
	for _ in 0 ..< 20 {
		texture.next_frame(&c)
		texture.keep_free(&c, 4)
	}
	testing.expect(t, c.evicted >= 4)
	texture.remove_space(&c, s)
	testing.expect(t, !texture.ready(&c, s))
}

// Pictures become files of pages, in which every page shows its part of the picture and what lies around it.
@(test)
cooked_pictures_can_be_trusted :: proc(t: ^testing.T) {
	folder := fmt.tprintf("build/test_pages_%d", os.get_pid())
	defer os.remove_all(folder)
	testing.expect(t, os.make_directory_all(fmt.tprintf("%s/stone", folder)) == nil)
	W, H :: 512, 256
	p := noise_picture(W, H, 2)
	defer delete(p)
	for &q in p do q.b = u8(math.sqrt(max(1 - math.pow(f64(q.r) / 127.5 - 1, 2) - math.pow(f64(q.g) / 127.5 - 1, 2), 0)) * 127.5 + 127.5)
	for name in texture.FOLDER_FILES do testing.expect(t, save_png(fmt.ctprintf("%s/stone/%s.png", folder, name), W, H, p))
	from, out := fmt.tprintf("%s/stone", folder), fmt.tprintf("%s/cooked/stone.tiles", folder)
	how := texture.DEFAULT_COOK
	how.page = 64
	made, problem := texture.cook(from, .Folder, out, how)
	testing.expectf(t, made && problem == "", "%s", problem)
	made, problem = texture.cook(from, .Folder, out, how)
	testing.expectf(t, !made && problem == "", "made again though nothing changed; %s", problem)

	f: texture.File
	f, problem = texture.open_file(out)
	if !testing.expectf(t, problem == "", "%s", problem) do return
	defer texture.close_file(&f)
	testing.expect_value(t, [2]u32{f.header.width, f.header.height}, [2]u32{W, H})
	testing.expect_value(t, f.header.planes, 3)
	SIDE :: 72
	data, pixels := make([]byte, f.header.page_bytes), make([][4]u8, SIDE * SIDE)
	defer delete(data)
	defer delete(pixels)
	l := texture.make_layout(W, H, 64)
	defer texture.delete_layout(l)
	worst := 0
	for page in ([?][3]int{{0, 0, 0}, {0, 7, 3}, {0, 3, 2}}) {
		problem = texture.read_page(&f, texture.page_number(l, page.x, page.y, page.z), data)
		testing.expectf(t, problem == "", "%s", problem)
		texture.decompress(.BC7, data, SIDE, SIDE, pixels)
		for y in 0 ..< SIDE do for x in 0 ..< SIDE {
			q := p[(page.z * 64 + y - 4 + H) % H * W + (page.y * 64 + x - 4 + W) % W]
			worst = max(worst, abs(int(pixels[y * SIDE + x].a) - int(q.r))) // height comes from the red of its file
			s := f64(q.r) / 255
			light := s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4)
			worst = max(worst, abs(int(pixels[y * SIDE + x].r) - int(math.sqrt(light) * 255 + 0.5)))
		}
	}
	testing.expectf(t, worst <= 16, "a page is off by %d of 255", worst)
	// Behind it, the same place in the next mip.
	HALF :: SIDE / 2
	texture.decompress(.BC7, data[texture.level_bytes(.BC7, 64, 0):], HALF, HALF, pixels[:HALF * HALF])
	worst = 0
	for y in 0 ..< HALF do for x in 0 ..< HALF {
		sum := 0
		for k in 0 ..< 4 do sum += int(p[(2 * 64 + 2 * (y - 2) + k / 2 + H) % H * W + (3 * 64 + 2 * (x - 2) + k % 2 + W) % W].r)
		worst = max(worst, abs(int(pixels[y * HALF + x].a) - sum / 4))
	}
	testing.expectf(t, worst <= 16, "the smaller copy of a page is off by %d of 255", worst)

	// Another file changes it; a damaged one is noticed.
	for &q in p do q.r /= 2
	testing.expect(t, save_png(fmt.ctprintf("%s/height.png", from), W, H, p))
	made, problem = texture.cook(from, .Folder, out, how)
	testing.expectf(t, made && problem == "", "a changed file was not noticed; %s", problem)
	whole, _ := os.read_entire_file(out, context.allocator)
	defer delete(whole)
	broken := fmt.tprintf("%s/broken.tiles", folder)
	try :: proc(t: ^testing.T, path: string, data: []byte, page: int, what: string) {
		testing.expect(t, os.write_entire_file(path, data) == nil)
		f, problem := texture.open_file(path)
		if problem == "" {
			out := make([]byte, f.header.page_bytes)
			defer delete(out)
			problem = texture.read_page(&f, page, out)
			if problem != "" do testing.expectf(t, texture.read_page(&f, page + 1, out) == "", "%s: other pages must stay good", what)
			texture.close_file(&f)
		}
		testing.expectf(t, problem != "", "%s was not noticed", what)
	}
	at := int(f.header.start) + 2 * int(f.header.page_bytes) + 100
	whole[at] ~= 1
	try(t, broken, whole, 2, "a damaged page")
	whole[at] ~= 1
	whole[13] ~= 1
	try(t, broken, whole, 2, "a damaged header")
	whole[13] ~= 1
	try(t, broken, whole[:len(whole) - 10], 2, "a short file")
	try(t, broken, whole[:20], 2, "a very short file")
	_, problem = texture.cook(fmt.tprintf("%s/nothing", folder), .Folder, broken, how)
	testing.expect(t, problem != "")
}

// Nobody gets less than the least, all together stay below the limit, and what is short is short for all.
@(test)
memory_is_shared_fairly :: proc(t: ^testing.T) {
	wants := []render.Memory_Want{{now = 100, least = 20, wanted = 160}, {now = 50, least = 10, wanted = 80}}
	sum :: proc(v: []int) -> (n: int) { for x in v do n += x; return }
	plenty := render.share_memory(1000, 400, wants)
	testing.expect_value(t, plenty[0], 160)
	testing.expect_value(t, plenty[1], 80)
	short := render.share_memory(400, 400, wants)
	testing.expect(t, sum(short) <= 150 && sum(short) > 145 && short[0] > short[1] && short[1] > 10)
	none := render.share_memory(200, 400, wants) // more than all of the limit is taken by others
	testing.expect_value(t, none[0], 20)
	testing.expect_value(t, none[1], 10)
}

// Light comes back nearly as it was, from the dark to far brighter than paper.
@(test)
light_keeps_its_strength :: proc(t: ^testing.T) {
	N :: 128
	p, back, data := make([][4]f32, N * N), make([][4]f32, N * N), make([]byte, N * N)
	defer { delete(p); delete(back); delete(data) }
	for y in 0 ..< N do for x in 0 ..< N {
		u, v := f64(x) / N, f64(y) / N
		light := math.pow(2, -6 + 18 * u) * (1 + 0.3 * math.sin(v * 40))
		p[y * N + x] = {f32(light), f32(light * (0.5 + 0.3 * v)), f32(light * 0.2), 1}
	}
	texture.compress_light(p, N, N, data)
	texture.decompress_light(data, N, N, back)
	worst, sum := 0.0, 0.0
	for q, i in p do for k in 0 ..< 3 {
		off := abs(f64(back[i][k]) / f64(q[k]) - 1)
		worst, sum = max(worst, off), sum + off / (N * N * 3)
	}
	log.infof("BC6H: %.2f %% off on average, %.1f %% at worst", sum * 100, worst * 100)
	// Four pixels here span more than half a stop, which 16 steps cannot follow any closer.
	testing.expectf(t, sum < 0.015 && worst < 0.08, "%.2f %% off on average, %.1f %% at worst", sum * 100, worst * 100)

	// One colour everywhere, nothing at all, and what no float of 16 bits can hold.
	flat: [16][4]f32
	for c in ([][4]f32{{0, 0, 0, 1}, {1, 1, 1, 1}, {0.18, 3, 900, 1}, {1e9, 65504, -4, 1}}) {
		for &q in flat do q = c
		texture.compress_light(flat[:], 4, 4, data)
		texture.decompress_light(data, 4, 4, back[:16])
		for q in back[:16] do for k in 0 ..< 3 {
			want := clamp(c[k], 0, 65504)
			testing.expectf(t, abs(q[k] - want) <= want * 0.002, "%v became %v", c, q)
		}
	}
}

// Radiance files in each of their three ways of writing rows, and broken ones, which must do no harm.
@(test)
radiance_files_are_read :: proc(t: ^testing.T) {
	HEAD :: "#?RADIANCE\n# made by hand\nFORMAT=32-bit_rle_rgbe\nEXPOSURE=2\n\n"
	plain := HEAD + "-Y 1 +X 2\n" + "\x80\x40\x20\x82" + "\x00\x00\x00\x00"
	old := HEAD + "-Y 1 +X 5\n" + "\x80\x40\x20\x82" + "\x01\x01\x01\x04"
	runs := HEAD + "-Y 1 +X 8\n" + "\x02\x02\x00\x08" + "\x88\x80" + "\x88\x40" + "\x84\x20\x04\x20\x20\x20\x20" + "\x88\x82"
	for text, i in ([]string{plain, old, runs}) {
		p, size, problem := texture.parse_radiance(transmute([]byte)text)
		defer delete(p)
		if !testing.expectf(t, problem == "", "%d: %s", i, problem) do continue
		testing.expect_value(t, size, [2]int{i == 0 ? 2 : i == 1 ? 5 : 8, 1})
		// 128 / 256 times 2 to the 2nd, halved by the exposure.
		for q, x in p do testing.expect_value(t, q, i == 0 && x == 1 ? [4]f32{0, 0, 0, 1} : [4]f32{1, 0.5, 0.25, 1})
		for n in 0 ..< len(text) {
			_, _, wrong := texture.parse_radiance(transmute([]byte)text[:n])
			testing.expectf(t, wrong != "", "%d: the first %d bytes were taken for a picture", i, n)
		}
	}
	for text in ([]string{
		HEAD + "-Y 1 +X 8\n" + "\x02\x02\x00\x08" + "\x89\x80" + "\x88\x40\x88\x20\x88\x82", // a run past the end
		HEAD + "-Y 1 +X 2\n" + "\x01\x01\x01\x01\x80\x40\x20\x82", // repeats what is not there
		HEAD + "-Y 99999 +X 99999\n" + "\x80\x40\x20\x82",
		HEAD + "+Y 1 +X 1\n" + "\x80\x40\x20\x82",
		"#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n" + "\x80\x40\x20\x82",
	}) {
		_, _, problem := texture.parse_radiance(transmute([]byte)text)
		testing.expect(t, problem != "", "a broken file was taken for a picture")
	}
}
