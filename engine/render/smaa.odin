package render

import "../gpu"
import "core:math"

// Anti-aliasing of the finished picture that finds the lines behind the stairs; see shaders/smaa.slang.

Smaa_Quality :: enum {
	Low,
	Medium,
	High,
	Ultra,
}

Smaa_Look :: struct {
	quality:     Smaa_Quality,
	depth_edges: bool, // where one thing ends in front of another, edges are found at less contrast, and at more elsewhere
}

// Must match Look in shaders/smaa.slang.
@(private)
Smaa_Constants :: struct {
	size, find: [4]f32,
	steps:      [4]i32,
}

@(private)
Smaa :: struct {
	edges, weights:            gpu.Texture,
	areas, ends:               gpu.Texture, // the two tables
	find, weigh, mix:          gpu.Render_Pipeline,
}

@(private)
smaa_destroy :: proc(s: ^Smaa) {
	for t in ([]^gpu.Texture{&s.edges, &s.weights, &s.areas, &s.ends}) do gpu.destroy_texture(t)
	for p in ([]^gpu.Render_Pipeline{&s.find, &s.weigh, &s.mix}) do gpu.destroy_render_pipeline(p)
	s^ = {}
}

// From one finished picture to another of the same size.
@(private)
smaa_draw :: proc(r: ^Renderer, from, to: gpu.Texture) {
	s := &r.smaa_state
	w, h := from.desc.width, from.desc.height
	fit(&s.edges, "smaa", w, h, .RG8, {.Sampled, .Target})
	fit(&s.weights, "smaa", w, h, .RGBA8, {.Sampled, .Target})
	if s.areas.native == nil {
		s.areas = gpu.create_texture({label = "smaa", width = AREA_SIZE.x, height = AREA_SIZE.y, format = .RG8, usage = {.Sampled}, cpu_read = true})
		areas := smaa_areas(context.temp_allocator)
		gpu.write_texture(s.areas, areas, 2)
		s.ends = gpu.create_texture({label = "smaa", width = 66, height = 33, format = .R8, usage = {.Sampled}, cpu_read = true})
		ends := smaa_ends(context.temp_allocator)
		gpu.write_texture(s.ends, ends, 1)
	}
	k := Smaa_Constants{size = {f32(w), f32(h), 1 / f32(w), 1 / f32(h)}}
	switch r.smaa.quality {
	case .Low:    k.find.x, k.steps = 0.15, {4, 0, 0, 0}
	case .Medium: k.find.x, k.steps = 0.1, {8, 0, 0, 0}
	case .High:   k.find.x, k.steps = 0.1, {16, 8, 0, 0}
	case .Ultra:  k.find.x, k.steps = 0.05, {32, 16, 0, 0}
	}
	k.find.y = r.smaa.depth_edges ? 0.4 : 0
	k.find.z = r.smaa.quality >= .High ? 0.25 : 1
	look := gpu.upload(&k)
	gpu.begin_render("smaa edges", s.edges)
	gpu.draw(need_draw(&s.find, "smaa_edges", .RG8), {{look}, {from, r.depth}, {r.sampler}}, 3)
	gpu.end_render()
	gpu.begin_render("smaa weights", s.weights)
	gpu.draw(need_draw(&s.weigh, "smaa_weights", .RGBA8), {{look}, {from, s.edges, s.areas, s.ends}, {r.sampler}}, 3)
	gpu.end_render()
	gpu.begin_render("smaa mix", to, load = .Discard)
	gpu.draw(need_draw(&s.mix, "smaa_mix", .BGRA8), {{look}, {from, s.edges, s.weights}, {r.sampler}}, 3)
}

// ---------------------------------------------------------------- tables

@(private)
AREA_SIZE :: [2]int{160, 80}

// How much of a pixel lies between an edge and the line it stands for. The left half is for level edges: a block of
// 16 x 16 for every pair of edges that leave at its ends (0 none, 1 up, 3 down, 4 both), in it the roots of the
// distances to the ends. The right half is for diagonals: blocks of 20 x 20 with the distances themselves.
smaa_areas :: proc(allocator := context.allocator) -> []byte {
	out := make([]byte, AREA_SIZE.x * AREA_SIZE.y * 2, allocator)
	put :: proc(out: []byte, x, y: int, a: [2]f64) {
		for c in 0 ..< 2 do out[(y * AREA_SIZE.x + x) * 2 + c] = u8(clamp(a[c], 0, 1) * 255)
	}
	for right in ([4]int{0, 1, 3, 4}) do for left in ([4]int{0, 1, 3, 4}) {
		for y in 0 ..< 16 do for x in 0 ..< 16 do put(out, left * 16 + x, right * 16 + y, level_area(left, right, f64(x * x), f64(y * y)))
	}
	for right in 0 ..< 4 do for left in 0 ..< 4 {
		for y in 0 ..< 20 do for x in 0 ..< 20 do put(out, 80 + left * 20 + x, right * 20 + y, diagonal_area(left, right, f64(x), f64(y)))
	}
	return out
}

// Area between y = 0 and the line from a to b over the pixel from x to x + 1; first what lies below 0, then above.
@(private)
line_area :: proc(a, b: [2]f64, x: f64) -> [2]f64 {
	if !(x >= a.x && x < b.x || x + 1 > a.x && x + 1 <= b.x) do return 0
	slope := (b.y - a.y) / (b.x - a.x)
	y1, y2 := a.y + slope * (x - a.x), a.y + slope * (x + 1 - a.x)
	if y1 * y2 >= 0 || abs(y1) < 1e-4 || abs(y2) < 1e-4 {
		m := (y1 + y2) / 2
		return m < 0 ? {-m, 0} : {0, m}
	}
	// It crosses inside: a triangle on either side.
	cut := clamp(-y1 / slope, 0, 1)
	// Of those, only one that lies along the line and not beyond its end.
	first := x + cut > a.x ? abs(y1) * cut / 2 : 0
	second := x + cut < b.x ? abs(y2) * (1 - cut) / 2 : 0
	return y1 < 0 ? {first, second} : {second, first}
}

@(private)
level_area :: proc(left, right: int, l, r: f64) -> [2]f64 {
	d := l + r + 1
	// Half a pixel up or down where an edge leaves, none where nothing or both do.
	height :: proc(e: int) -> f64 { return e == 1 ? 0.5 : e == 3 ? -0.5 : 0 }
	a, b, middle := [2]f64{0, height(left)}, [2]f64{d, height(right)}, [2]f64{d / 2, 0}
	both :: proc(e: int) -> bool { return e == 4 }
	switch {
	case both(left) && both(right), left == 0 && right == 0, both(left) && right == 0, left == 0 && both(right): return 0
	case right == 0: return l <= r ? line_area(a, middle, l) : 0 // an L: only the half with the corner
	case left == 0:  return l >= r ? line_area(middle, b, l) : 0
	case left == right: // a U: down and up again; short ones are smoothed less, or small things would vanish
		one, two := line_area(a, middle, l), line_area(middle, b, l)
		p := clamp(d / 32, 0, 1)
		for c in 0 ..< 2 {
			one[c] = math.lerp(math.sqrt(one[c] * 2) * 0.5, one[c], p)
			two[c] = math.lerp(math.sqrt(two[c] * 2) * 0.5, two[c], p)
		}
		return one + two
	case both(left):  a.y = -b.y // a Z on the side where the other end leaves
	case both(right): b.y = -a.y
	}
	return line_area(a, b, l)
}

// The same along a diagonal. What the stairs look like beyond their ends is not known, so it is the mean of what it may be.
// 0 to 3 for the ends: no edge leaves, the upright one, the level one, both.
@(private)
diagonal_area :: proc(left, right: int, l, r: f64) -> [2]f64 {
	d := l + r + 1
	under :: proc(a, b, p: [2]f64) -> f64 {
		if a == b do return 1
		N :: 30
		n := 0
		m := (a + b) / 2
		for x in 0 ..< N do for y in 0 ..< N {
			q := p + {f64(x), f64(y)} / (N - 1)
			if (b.y - a.y) * (q.x - m.x) + (a.x - b.x) * (q.y - m.y) > 0 do n += 1
		}
		return f64(n) / (N * N)
	}
	between :: proc(a, b: [2]f64, l, d: f64) -> [2]f64 {
		return {1 - under(a, b + d, {1 + l, l}), under(a, b + d, {1 + l, 1 + l})}
	}
	// Where the line may begin and end, for the two possibilities.
	begins := [4][2][2]f64{{{1, 1}, {1, 0}}, {{1, 0}, {1, 0}}, {{1, 1}, {1, 1}}, {{1, 1}, {1, 0}}}
	ends := [4][2][2]f64{{{1, 1}, {1, 0}}, {{1, 1}, {1, 1}}, {{1, 0}, {1, 0}}, {{1, 1}, {1, 0}}}
	a, b := begins[left], ends[right]
	// An open end follows the other one.
	if left == 0 && right != 0 do a = {{0, 0}, {1, 0}}
	if right == 0 && left != 0 do b = {{0, 0}, {1, 0}}
	return (between(a[0], b[0], l, d) + between(a[1], b[1], l, d)) / 2
}

// How far an edge goes on after a double step, in halves of 255, by the two numbers read between four pixels.
// Left half: towards smaller coordinates. Right half: towards larger ones.
smaa_ends :: proc(allocator := context.allocator) -> []byte {
	out := make([]byte, 66 * 33, allocator)
	// The place that is read lies a quarter of a pixel to the left of the last of the four and an eighth above it.
	shares := [4]int{1, 3, 7, 21}
	sum :: proc(shares: [4]int, bits: int) -> (n: int) {
		for s, i in shares do if bits & (1 << uint(i)) != 0 do n += s
		return
	}
	for upright in 0 ..< 16 do for level in 0 ..< 16 {
		is :: proc(bits, i: int) -> bool { return bits & (1 << uint(i)) != 0 }
		x, y := sum(shares, upright), sum(shares, level)
		back, on := 0, 0
		if is(level, 3) {
			back = 1
			if is(level, 2) && !is(upright, 1) && !is(upright, 3) do back = 2
			if !is(upright, 1) && !is(upright, 3) {
				on = 1
				if is(level, 2) && !is(upright, 0) && !is(upright, 2) do on = 2
			}
		}
		out[y * 66 + x] = u8(back * 127)
		out[y * 66 + 33 + x] = u8(on * 127)
	}
	return out
}
