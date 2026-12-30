package landscape

import "core:math"
import "core:math/linalg"

Tool :: enum {
	Raise,
	Lower,
	Flatten, // to `target`, or to the height where the stroke began
	Smooth,
	Sharpen,
	Noise,
	Terrace, // steps of `step` metres
	Ramp,    // a slope from where the stroke began to where it is
	Rain,    // erosion by water
	Slide,   // steep ground gives way
	Stamp,   // the alpha picture as a shape, `step` metres high
	Paint,
	Erase,   // what was painted, and what the layer adds
}

Brush :: struct {
	tool:     Tool,
	radius:   f64, // metres
	strength: f32, // share of the full effect per dab; for Raise and Lower, of a tenth of the radius
	hardness: f32, // share of the radius with the full effect
	turn:     f32, // of the alpha picture, in radians
	spacing:  f64, // between dabs, as a share of the radius
	target:   Maybe(f32),
	step:     f32, // metres
	kind:     u8,  // of ground, to paint
	seed:     u32,
	alpha:    []f32, // a square picture from 0 to 1; empty for none
}

DEFAULT_BRUSH :: Brush{radius = 40, strength = 0.5, hardness = 0.2, spacing = 0.25, step = 5}

// A stroke follows places given in metres from the first sample.
Stroke :: struct {
	brush:       Brush,
	layer:       ^Layer,
	start, last: [2]f64,
	level:       f32, // where it began
	left:        f64, // way until the next dab
	dabs:        int,
}

start_stroke :: proc(l: ^Landscape, layer: ^Layer, b: Brush, at: [2]f64, pressure: f32 = 1) -> (s: Stroke) {
	s = {brush = b, layer = layer, start = at, last = at, level = b.target.? or_else sample(l.height, l.size, at / l.spacing)}
	begin_stroke(l)
	if b.tool != .Ramp do dab(l, &s, at, pressure)
	s.left = max(b.spacing, 0.05) * b.radius
	return
}

// Dabs lie at equal distances, however fast the hand was.
continue_stroke :: proc(l: ^Landscape, s: ^Stroke, to: [2]f64, pressure: f32 = 1) {
	way := linalg.length(to - s.last)
	if way <= 0 do return
	if s.brush.tool == .Ramp || s.brush.tool == .Stamp { // one shape, set when the stroke ends
		s.last = to
		return
	}
	along := (to - s.last) / way
	done := 0.0
	for way - done >= s.left {
		done += s.left
		dab(l, s, s.last + along * done, pressure)
		s.left = max(s.brush.spacing, 0.05) * s.brush.radius
	}
	s.left -= way - done
	s.last = to
}

finish_stroke :: proc(l: ^Landscape, s: ^Stroke) {
	if s.brush.tool == .Ramp && s.last != s.start do ramp(l, s)
	end_stroke(l)
}

// How much a brush does at a place, given from its middle in radii.
brush_weight :: proc(b: ^Brush, p: [2]f32) -> f32 {
	d := linalg.length(p)
	if d >= 1 do return 0
	t := clamp((1 - d) / max(1 - b.hardness, 1e-3), 0, 1)
	w := t * t * (3 - 2 * t)
	if len(b.alpha) > 0 {
		n := int(math.sqrt(f64(len(b.alpha))) + 0.5)
		s, c := math.sincos(b.turn)
		q := [2]f32{p.x * c + p.y * s, p.y * c - p.x * s} * 0.7071 * 0.5 + 0.5
		w *= sample(b.alpha, n, {f64(q.x), f64(q.y)} * f64(n - 1))
	}
	return w
}

@(private)
brush_region :: proc(l: ^Landscape, at: [2]f64, radius: f64) -> Region {
	low, high := (at - radius) / l.spacing, (at + radius) / l.spacing
	return overlap({{int(math.floor(low.x)), int(math.floor(low.y))}, {int(math.ceil(high.x)) + 1, int(math.ceil(high.y)) + 1}}, whole(l))
}

@(private)
dab :: proc(l: ^Landscape, s: ^Stroke, at: [2]f64, pressure: f32) {
	b := &s.brush
	s.dabs += 1
	r := brush_region(l, at, b.radius)
	if is_empty(r) || s.layer.locked do return
	wide, tall := r.high.x - r.low.x, r.high.y - r.low.y
	weight := make([]f32, wide * tall, context.temp_allocator)
	for y in 0 ..< tall do for x in 0 ..< wide {
		p := ([2]f64{f64(r.low.x + x), f64(r.low.y + y)} * l.spacing - at) / b.radius
		weight[y * wide + x] = brush_weight(b, {f32(p.x), f32(p.y)}) * clamp(pressure, 0, 1)
	}
	if b.tool == .Paint || b.tool == .Erase {
		paint(l, s, r, weight)
		if b.tool == .Paint do return
	}
	out := make([]f32, wide * tall, context.temp_allocator)
	at_ :: #force_inline proc(l: ^Landscape, x, y: int) -> f32 {
		return l.height[clamp(y, 0, l.size - 1) * l.size + clamp(x, 0, l.size - 1)]
	}
	worked: []f32
	if b.tool == .Rain || b.tool == .Slide {
		worked = make([]f32, wide * tall, context.temp_allocator)
		for y in 0 ..< tall do copy(worked[y * wide:][:wide], l.height[(r.low.y + y) * l.size + r.low.x:])
		if b.tool == .Rain do rain(worked, wide, tall, l.spacing, {drops = max(wide * tall / 4, 16), seed = b.seed + u32(s.dabs)})
		else do slide(worked, wide, tall, l.spacing, math.tan(f32(math.to_radians(33.0))), 12)
	}
	for y in 0 ..< tall do for x in 0 ..< wide {
		k := y * wide + x
		i, j := r.low.x + x, r.low.y + y
		h := l.height[j * l.size + i]
		w := weight[k]
		out[k] = h
		if w <= 0 do continue
		full := w * clamp(b.strength, 0, 1)
		switch b.tool {
		case .Raise:   out[k] = h + full * f32(b.radius) * 0.1
		case .Lower:   out[k] = h - full * f32(b.radius) * 0.1
		case .Flatten: out[k] = math.lerp(h, s.level, full)
		case .Smooth, .Sharpen:
			mean := (4 * h + 2 * (at_(l, i - 1, j) + at_(l, i + 1, j) + at_(l, i, j - 1) + at_(l, i, j + 1)) +
			         at_(l, i - 1, j - 1) + at_(l, i + 1, j - 1) + at_(l, i - 1, j + 1) + at_(l, i + 1, j + 1)) / 16
			out[k] = b.tool == .Smooth ? math.lerp(h, mean, full) : h + (h - mean) * full
		case .Noise:
			p := [2]f64{f64(i), f64(j)} * l.spacing / (b.radius * 0.5)
			out[k] = h + full * b.step * fbm(p, b.seed, 5)
		case .Terrace:
			n := h / max(b.step, 0.01)
			f := n - math.floor(n)
			out[k] = math.lerp(h, (math.floor(n) + f * f * f * f) * max(b.step, 0.01), full)
		case .Rain, .Slide: out[k] = math.lerp(h, worked[k], full)
		case .Stamp:   out[k] = h + w * b.step
		case .Erase:   out[k] = h // done below
		case .Ramp, .Paint:
		}
	}
	if b.tool == .Erase {
		erase_heights(l, s, r, weight)
		return
	}
	write_heights(l, s.layer, r, out)
}

@(private)
erase_heights :: proc(l: ^Landscape, s: ^Stroke, r: Region, weight: []f32) {
	wide := r.high.x - r.low.x
	for ty in r.low.y / TILE ..= (r.high.y - 1) / TILE do for tx in r.low.x / TILE ..= (r.high.x - 1) / TILE {
		at := [2]i32{i32(tx), i32(ty)}
		if at not_in s.layer.tiles do continue
		t := edit_tile(l, s.layer, at)
		part := overlap(r, tile_region(l, at))
		for y in part.low.y ..< part.high.y do for x in part.low.x ..< part.high.x {
			t.add[(y - ty * TILE) * TILE + x - tx * TILE] *= 1 - weight[(y - r.low.y) * wide + x - r.low.x] * clamp(s.brush.strength, 0, 1)
		}
		compose(l, part)
	}
}

@(private)
paint :: proc(l: ^Landscape, s: ^Stroke, r: Region, weight: []f32) {
	wide := r.high.x - r.low.x
	for ty in r.low.y / TILE ..= (r.high.y - 1) / TILE do for tx in r.low.x / TILE ..= (r.high.x - 1) / TILE {
		at := [2]i32{i32(tx), i32(ty)}
		if s.brush.tool == .Erase && at not_in s.layer.tiles do continue
		t := edit_tile(l, s.layer, at)
		if t.paint == nil {
			if s.brush.tool == .Erase do continue
			t.paint = new([TILE * TILE]Paint)
		}
		part := overlap(r, tile_region(l, at))
		for y in part.low.y ..< part.high.y do for x in part.low.x ..< part.high.x {
			w := weight[(y - r.low.y) * wide + x - r.low.x] * clamp(s.brush.strength, 0, 1)
			if w <= 0 do continue
			p := &t.paint[(y - ty * TILE) * TILE + x - tx * TILE]
			switch {
			case s.brush.tool == .Erase: p.amount = u8(f32(p.amount) * (1 - w))
			case p.kind == s.brush.kind || p.amount == 0:
				p.kind = s.brush.kind
				p.amount = u8(math.lerp(f32(p.amount), 255, w) + 0.5)
			case:
				// First the other kind goes, then this one comes.
				left := f32(p.amount) - 510 * w
				p^ = left > 0 ? {p.kind, u8(left)} : {s.brush.kind, u8(min(-left, 255))}
			}
		}
		compose(l, part)
	}
}

// A road up a hill: straight from the first place to the last, as wide as the brush.
@(private)
ramp :: proc(l: ^Landscape, s: ^Stroke) {
	a, z := s.start, s.last
	r := join(brush_region(l, a, s.brush.radius), brush_region(l, z, s.brush.radius))
	if is_empty(r) do return
	wide := r.high.x - r.low.x
	out := make([]f32, wide * (r.high.y - r.low.y), context.temp_allocator)
	from, to := s.level, sample(l.height, l.size, z / l.spacing)
	for y in r.low.y ..< r.high.y do for x in r.low.x ..< r.high.x {
		p := [2]f64{f64(x), f64(y)} * l.spacing
		t := clamp(linalg.dot(p - a, z - a) / linalg.dot(z - a, z - a), 0, 1)
		off := (p - a - (z - a) * t) / s.brush.radius
		h := l.height[y * l.size + x]
		out[(y - r.low.y) * wide + x - r.low.x] = math.lerp(h, math.lerp(from, to, f32(t)), brush_weight(&s.brush, {f32(linalg.length(off)), 0}))
	}
	write_heights(l, s.layer, r, out)
}

// The heights of a region, to put them down elsewhere: relative to the height at its edge, so that they fit anywhere.
Piece :: struct {
	wide, tall: int,
	heights:    []f32,
}

destroy_piece :: proc(p: ^Piece) {
	delete(p.heights)
	p^ = {}
}

copy_region :: proc(l: ^Landscape, area: Region, allocator := context.allocator) -> (p: Piece) {
	r := overlap(area, whole(l))
	if is_empty(r) do return
	p.wide, p.tall = r.high.x - r.low.x, r.high.y - r.low.y
	p.heights = make([]f32, p.wide * p.tall, allocator)
	edge, n: f32
	for y in 0 ..< p.tall do for x in 0 ..< p.wide {
		h := l.height[(r.low.y + y) * l.size + r.low.x + x]
		p.heights[y * p.wide + x] = h
		if x == 0 || y == 0 || x == p.wide - 1 || y == p.tall - 1 {
			edge += h
			n += 1
		}
	}
	for &h in p.heights do h -= edge / n
	return
}

// `at` is where its first sample goes. The edge fades over an eighth of the width.
paste_region :: proc(l: ^Landscape, layer: ^Layer, p: Piece, at: [2]int, strength: f32 = 1) {
	r := overlap({at, at + {p.wide, p.tall}}, whole(l))
	if is_empty(r) do return
	wide := r.high.x - r.low.x
	out := make([]f32, wide * (r.high.y - r.low.y), context.temp_allocator)
	fade := f32(max(min(p.wide, p.tall) / 8, 1))
	for y in r.low.y ..< r.high.y do for x in r.low.x ..< r.high.x {
		i, j := x - at.x, y - at.y
		w := smooth(clamp(f32(min(i, j, p.wide - 1 - i, p.tall - 1 - j)) / fade, 0, 1))
		out[(y - r.low.y) * wide + x - r.low.x] = l.height[y * l.size + x] + p.heights[j * p.wide + i] * w * strength
	}
	write_heights(l, layer, r, out)
}

@(private)
smooth :: #force_inline proc "contextless" (t: f32) -> f32 { return t * t * (3 - 2 * t) }
