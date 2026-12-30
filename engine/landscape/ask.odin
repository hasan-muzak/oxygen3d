package landscape

import "core:math"
import "core:math/linalg"

// Questions about the ground, answered from memory: nothing here waits for the GPU. Places are metres from the first sample.

BLOCK :: 16 // samples along a block, whose lowest and highest ground is known

height_at :: proc(l: ^Landscape, at: [2]f64) -> f32 {
	return sample(l.height, l.size, at / l.spacing)
}

// Points up, with height as the third number.
normal_at :: proc(l: ^Landscape, at: [2]f64) -> [3]f32 {
	d := l.spacing * 0.5
	x := (height_at(l, at + {d, 0}) - height_at(l, at - {d, 0})) / f32(2 * d)
	y := (height_at(l, at + {0, d}) - height_at(l, at - {0, d})) / f32(2 * d)
	return linalg.normalize([3]f32{-x, -y, 1})
}

// In degrees.
slope_at :: proc(l: ^Landscape, at: [2]f64) -> f32 {
	return math.to_degrees(math.acos(clamp(normal_at(l, at).z, 0, 1)))
}

// Many at once.
heights_at :: proc(l: ^Landscape, places: [][2]f64, heights: []f32) {
	for p, i in places do heights[i] = sample(l.height, l.size, p / l.spacing)
}

// The samples of a region, one row after the other. `to` has room for all of them.
copy_heights :: proc(l: ^Landscape, area: Region, to: []f32) {
	r := overlap(area, whole(l))
	wide := r.high.x - r.low.x
	for y in r.low.y ..< r.high.y do copy(to[(y - r.low.y) * wide:][:wide], l.height[y * l.size + r.low.x:])
}

// What the signs say at a place.
Place :: struct {
	forest, wet, cold, sand: f32,
	hollow:                  f32, // -1 for crests, 1 for holes
	flow:                    f32, // running water
	lake:                    f32, // metres of standing water
	paint:                   Paint,
	biomes:                  [Biome]f32,
	biome:                   Biome, // the strongest
}

place_at :: proc(s: ^Signs, l: ^Landscape, at: [2]f64) -> (p: Place) {
	c := &l.climate
	n := s.size
	q := at / (l.spacing * 2) - 0.25 // the middle of two by two samples
	x, y := clamp(q.x, 0, f64(n - 1)), clamp(q.y, 0, f64(n - 1))
	i, j := min(int(x), n - 2), min(int(y), n - 2)
	u, v := f32(x - f64(i)), f32(y - f64(j))
	cover, marks: [4]f32
	for o in ([4][2]int{{0, 0}, {1, 0}, {0, 1}, {1, 1}}) {
		k := (j + o.y) * n + i + o.x
		w := (o.x == 1 ? u : 1 - u) * (o.y == 1 ? v : 1 - v)
		cover += linalg.to_f32(s.cover[k]) * (w / 255)
		marks += linalg.to_f32(s.marks[k]) * (w / 255)
		p.lake += s.lake[k] * w
	}
	p.forest, p.wet, p.cold, p.sand = cover.x, cover.y, cover.z, cover.w
	p.hollow, p.flow = marks.x * 2 - 1, marks.y
	near := [2]int{clamp(int(at.x / l.spacing + 0.5), 0, l.size - 1), clamp(int(at.y / l.spacing + 0.5), 0, l.size - 1)}
	p.paint = l.paint[near.y * l.size + near.x]
	p.biomes = biomes_at(p.cold, p.wet, c.rain, height_at(l, at), c.shore)
	for share, b in p.biomes do if share > p.biomes[p.biome] do p.biome = b
	return
}

@(private)
find_bounds :: proc(l: ^Landscape, r: Region) {
	n := (l.size + BLOCK - 1) / BLOCK
	// A block also knows the first samples of the next ones: the ground between them belongs to it.
	for y in max(r.low.y - 1, 0) / BLOCK ..= (r.high.y - 1) / BLOCK do for x in max(r.low.x - 1, 0) / BLOCK ..= (r.high.x - 1) / BLOCK {
		low, high := f32(math.F32_MAX), f32(-math.F32_MAX)
		for j in y * BLOCK ..= min(y * BLOCK + BLOCK, l.size - 1) do for i in x * BLOCK ..= min(x * BLOCK + BLOCK, l.size - 1) {
			h := l.height[j * l.size + i]
			low, high = min(low, h), max(high, h)
		}
		l.bounds[y * n + x] = {low, high}
	}
}

// Where a line from `from` first goes under the ground, as a share of the way to `to`. The third number is the height.
// Blocks that lie below the line are passed in one step.
raycast :: proc(l: ^Landscape, from, to: [3]f64) -> (share: f64, hit: bool) {
	a, d := from, to - from
	a.xy /= l.spacing
	d.xy /= l.spacing
	// The part of the line that is over the landscape.
	first, last := 0.0, 1.0
	for k in 0 ..< 2 {
		if abs(d[k]) < 1e-12 {
			if a[k] < 0 || a[k] > f64(l.size - 1) do return
			continue
		}
		t0, t1 := -a[k] / d[k], (f64(l.size - 1) - a[k]) / d[k]
		first, last = max(first, min(t0, t1)), min(last, max(t0, t1))
	}
	if first > last do return
	above :: proc(l: ^Landscape, p: [3]f64) -> f64 { return p.z - f64(sample(l.height, l.size, p.xy)) }
	if above(l, a + d * first) <= 0 do return first, true
	// The end of the square of this size in which the line is at `t`.
	leave :: proc(a, d: [3]f64, t: f64, size: f64) -> f64 {
		end := math.INF_F64
		p := a + d * t
		for k in 0 ..< 2 do if abs(d[k]) > 1e-12 {
			cell := math.floor(p[k] / size)
			border := (d[k] > 0 ? cell + 1 : cell) * size
			end = min(end, (border - a[k]) / d[k])
		}
		return end
	}
	n := (l.size + BLOCK - 1) / BLOCK
	small := 1e-9 + 1e-7 / max(linalg.length(d.xy), 1e-3) // a little over each border, so that the next square is found
	t := first
	for t < last {
		p := a + d * (t + small)
		block := [2]int{clamp(int(p.x) / BLOCK, 0, n - 1), clamp(int(p.y) / BLOCK, 0, n - 1)}
		end := min(leave(a, d, t + small, BLOCK), last)
		if min(a.z + d.z * t, a.z + d.z * end) > f64(l.bounds[block.y * n + block.x].y) {
			t = max(end, t + small)
			continue
		}
		for t < end {
			next := min(leave(a, d, t + small, 1), end)
			// Within a cell the height along the line is a parabola, through these three.
			y0, y1, y2 := above(l, a + d * t), above(l, a + d * (t + next) / 2), above(l, a + d * next)
			qa, qb := 2 * (y0 + y2 - 2 * y1), 4 * y1 - 3 * y0 - y2
			root := math.INF_F64
			if abs(qa) < 1e-12 {
				if qb < 0 do root = -y0 / qb
			} else if inside := qb * qb - 4 * qa * y0; inside >= 0 {
				r := math.sqrt(inside)
				for x in ([2]f64{(-qb - r) / (2 * qa), (-qb + r) / (2 * qa)}) do if x >= 0 do root = min(root, x)
			}
			if root <= 1 do return t + (next - t) * root, true
			t = max(next, t + small)
		}
	}
	return
}
