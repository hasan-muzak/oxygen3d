package landscape

import "core:math"
import "core:slice"

// Ground made from numbers. A place in metres always has the same value, so neighbouring landscapes with one seed meet.

@(private)
value :: proc "contextless" (p: [2]f64, seed: u32) -> f32 { // gradient noise, about -1 to 1
	fx, fy := math.floor(p.x), math.floor(p.y)
	x, y := i64(fx), i64(fy)
	u, v := f32(p.x - fx), f32(p.y - fy)
	corner :: #force_inline proc "contextless" (x, y: i64, u, v: f32, seed: u32) -> f32 {
		h := mix(u32(x) * 0x8da6b343 ~ u32(y) * 0xd8163841, seed)
		return (f32(h & 0xffff) / 32767.5 - 1) * u + (f32(h >> 16) / 32767.5 - 1) * v
	}
	a, b := u * u * u * (u * (u * 6 - 15) + 10), v * v * v * (v * (v * 6 - 15) + 10)
	return math.lerp(math.lerp(corner(x, y, u, v, seed), corner(x + 1, y, u - 1, v, seed), a),
	                 math.lerp(corner(x, y + 1, u, v - 1, seed), corner(x + 1, y + 1, u - 1, v - 1, seed), a), b) * 1.5
}

fbm :: proc "contextless" (p: [2]f64, seed: u32, octaves: int) -> (sum: f32) {
	q, amp := p, f32(0.5)
	for i in 0 ..< octaves {
		sum += amp * value(q, seed + u32(i) * 101)
		q = {q.x * 1.6 - q.y * 1.2, q.x * 1.2 + q.y * 1.6} // twice as fine, and turned
		amp *= 0.5
	}
	return
}

// Sharp crests; each finer one stands mostly on those before it.
ridges :: proc "contextless" (p: [2]f64, seed: u32, octaves: int) -> (sum: f32) {
	q, amp, weight := p, f32(0.5), f32(1)
	for i in 0 ..< octaves {
		r := 1 - abs(value(q, seed + u32(i) * 101))
		r *= r * weight
		sum += amp * r
		weight = clamp(r * 1.6, 0, 1)
		q = {q.x * 1.6 - q.y * 1.2, q.x * 1.2 + q.y * 1.6}
		amp *= 0.5
	}
	return
}

// Distance to the nearest and the second nearest of points strewn one to a cell.
cells :: proc "contextless" (p: [2]f64, seed: u32) -> (near, next: f32) {
	fx, fy := math.floor(p.x), math.floor(p.y)
	near, next = 9, 9
	for j in -1 ..= 1 do for i in -1 ..= 1 {
		h := mix(u32(i64(fx) + i64(i)) * 0x8da6b343 ~ u32(i64(fy) + i64(j)) * 0xd8163841, seed)
		dx := f32(f64(i) + fx - p.x) + f32(h & 0xffff) / 65536
		dy := f32(f64(j) + fy - p.y) + f32(h >> 16) / 65536
		d := dx * dx + dy * dy
		if d < near do near, next = d, near
		else if d < next do next = d
	}
	return math.sqrt(near), math.sqrt(next)
}

Recipe :: struct {
	seed:      u32,
	origin:    [2]f64, // metres; of the first sample
	low:       f32, // metres of the plains
	hills:     f32, // metres
	mountains: f32, // metres
	width:     f64, // metres from one range to the next
	warp:      f32, // how far lines are bent, as a share of the width
	massifs:   f32, // share of mountains that stand in blocks
	coast:     f32, // share of the landscape that lies under the sea, 0 for none
	valleys:   int, // steps of rivers cutting in, at an eighth of the detail; finer ones take fewer
	depth:     f32, // how strongly
	drops:     f32, // of rain for each sample
	slides:    int, // steps of loose ground giving way
}

DEFAULT_RECIPE :: Recipe{seed = 1, low = 60, hills = 60, mountains = 1100, width = 5200, warp = 0.25, massifs = 0.3, valleys = 80, depth = 0.05, drops = 0.5, slides = 16}

// Before any water. Knows nothing of its neighbours, so any part can be made by itself.
raw_height :: proc "contextless" (r: ^Recipe, at: [2]f64) -> f32 {
	p := at / r.width
	bend := [2]f64{f64(fbm(p * 0.8 + 7.1, r.seed + 1, 2)), f64(fbm(p * 0.8 + 31.7, r.seed + 2, 2))} * f64(r.warp) * 2
	q := p + bend
	land := fbm(p * 0.35, r.seed + 3, 4)
	where_ := smooth(clamp(fbm(p * 0.6 + 11, r.seed + 4, 3) * 2.2 + 0.55, 0, 1))
	crest := ridges(q, r.seed + 5, 9)
	near, next := cells(q * 1.1, r.seed + 6)
	block := smooth(clamp((next - near) * 1.4, 0, 1)) * (0.6 + 0.6 * crest)
	up := math.lerp(crest, block, r.massifs)
	h := r.low + land * r.hills * 2 + fbm(p * 5, r.seed + 7, 7) * r.hills + where_ * up * r.mountains
	if r.coast > 0 {
		sea := fbm(p * 0.5 + 53, r.seed + 8, 5) + 0.9 - 1.8 * r.coast
		h = h * smooth(clamp(sea * 2.5, 0, 1)) + min(sea, 0) * 120
	}
	return h
}

// Fills the ground of a landscape. With water in the recipe, the whole of it is worked on together.
generate :: proc(l: ^Landscape, r: Recipe) {
	Raw :: struct {
		l: ^Landscape,
		r: Recipe,
	}
	raw := Raw{l, r}
	share_work(l.size, &raw, proc(raw: ^Raw, y: int) {
		l := raw.l
		for x in 0 ..< l.size do l.base[y * l.size + x] = raw_height(&raw.r, raw.r.origin + {f64(x), f64(y)} * l.spacing)
	})
	erode(l.base, l.size, l.spacing, r)
	compose(l, whole(l))
}

@(private)
erode :: proc(height: []f32, size: int, spacing: f64, r: Recipe) {
	if r.valleys > 0 {
		carve_mountains(height, size, spacing, r)
	}
	if r.slides > 0 do slide(height, size, size, spacing, math.tan(f32(math.to_radians(42.0))), r.slides)
	// Between showers the soil creeps, which takes away the small heaps and leaves the gullies.
	SHOWERS :: 5
	if r.drops > 0 do for i in 0 ..< SHOWERS {
		rain(height, size, size, spacing, {drops = int(r.drops * f32(len(height))) / SHOWERS, seed = r.seed + 99 + u32(i)})
		creep(height, size, size, 0.35)
	}
	if r.slides > 0 do slide(height, size, size, spacing, math.tan(f32(math.to_radians(44.0))), r.slides / 4)
}

// The made ground only says where the land rises. Rivers give it its shape, first the great valleys on coarse ground, where
// a step costs little and water comes far, then smaller ones between them. In the end peaks are about as high as planned.
@(private)
carve_mountains :: proc(height: []f32, size: int, spacing: f64, r: Recipe) {
	peak :: proc(h: []f32) -> f32 { // higher than all but a hundredth
		s := slice.clone(h)
		defer delete(s)
		slice.sort(s)
		return s[len(s) * 99 / 100] - s[len(s) / 100]
	}
	wanted, low := peak(height), slice.min(height)
	shape: []f32
	have := 0
	for step in ([?]int{8, 4, 2, 1}) {
		n := (size - 1) / step + 1
		if n < 32 do continue
		wide := f64(size - 1) / f64(n - 1) // in samples
		Grid :: struct {
			height, shape, up, now:   []f32,
			size, have, n, step:      int,
			wide, spacing:            f64,
			low:                      f32,
			r:                        Recipe,
		}
		up, now := make([]f32, n * n), make([]f32, n * n)
		defer delete(up)
		grid := Grid{height, shape, up, now, size, have, n, step, wide, spacing, low, r}
		share_work(n, &grid, proc(g: ^Grid, y: int) {
			r := &g.r
			for x in 0 ..< g.n {
				p := [2]f64{f64(x), f64(y)} * g.wide
				k := y * g.n + x
				// Rough by a little, so that rivers have a reason to turn.
				rough := fbm((r.origin + p * g.spacing) / (g.spacing * f64(g.step) * 6), r.seed + 40 + u32(g.step), 3)
				// Towards the edge the land gets lower, or the last mountains would end in a wall.
				far := f64(g.size - 1)
				edge := f32(min(p.x, p.y, far - p.x, far - p.y)) / (f32(g.size) * 0.14)
				g.up[k] = max(sample(g.height, g.size, p) - g.low, 0) * 0.03 * (1 + 0.5 * rough) * math.lerp(f32(0.12), 1, smooth(clamp(edge, 0, 1)))
				if g.shape == nil do g.now[k] = g.up[k] * 4 + rough * f32(g.step) * 0.5
				else do g.now[k] = sample(g.shape, g.have, p / far * f64(g.have - 1)) + rough * f32(g.spacing) * f32(g.step) * 0.06
			}
		})
		delete(shape)
		shape, have = now, n
		if step >= 4 do carve(shape, n, n, wide * spacing, step == 8 ? r.valleys : r.valleys / 3, r.depth, up)
		// Streams one sample wide would look like a comb once they are drawn finer. The smallest gullies are left to the rain.
		for _ in 0 ..< (step >= 4 ? 3 : 2) do creep(shape, n, n, 0.7)
	}
	if shape == nil do return
	defer delete(shape)
	if have != size do return // too small to carve
	scale := wanted / max(peak(shape), 1e-3)
	bottom := slice.min(shape)
	for &h, i in height do h = low + (shape[i] - bottom) * scale
}
