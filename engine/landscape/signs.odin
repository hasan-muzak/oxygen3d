package landscape

import "core:math"
import "core:math/linalg"

// What ground tells about itself, for the rules of the auto material and for what grows on it. Half as fine as the heights.
// Kept until the ground changes, so nothing of it is worked out while drawing.

Climate :: struct {
	cold:     f32, // at height zero: about 0.3 for mild land, 0.6 for heath, above 0.8 for snow
	colder:   f32, // for each kilometre up
	rain:     f32, // 0 for deserts, 1 for rain forests
	forest:   f32, // how much of the land that could bear trees does
	shore:    f32, // metres above zero that are beach
	north:    [2]f32, // in samples, towards the shade; {0, -1} is up on the picture
	seed:     u32,
}

DEFAULT_CLIMATE :: Climate{cold = 0.36, colder = 0.42, rain = 0.55, forest = 0.5, shore = 3, north = {0, -1}, seed = 7}

Biome :: enum u8 {
	Grassland,
	Forest,
	Pine_Forest,
	Alpine,
	Snow,
	Desert,
	Wetland,
	Tropics,
	Coast,
}

Biome_Climate :: struct {
	cold, rain: f32, // where each is most at home
}

// Warm and wet to cold and dry. Coast and wetland are where water stands, whatever the climate.
BIOMES := [Biome]Biome_Climate {
	.Grassland   = {0.38, 0.42},
	.Forest      = {0.40, 0.66},
	.Pine_Forest = {0.60, 0.58},
	.Alpine      = {0.74, 0.45},
	.Snow        = {0.92, 0.50},
	.Desert      = {0.22, 0.08},
	.Wetland     = {0.45, 1.10},
	.Tropics     = {0.12, 0.85},
	.Coast       = {0.30, 1.30},
}

Signs :: struct {
	size:   int, // half of the landscape's
	cover:  [][4]u8, // forest, moisture, cold, sand
	marks:  [][4]u8, // hollows (128 is flat), running water, kind of paint, amount of paint
	flow:   []f32, // logarithm of the ground whose water passes, from 0 to 1
	lake:   []f32, // metres
	low:    []f32, // the heights
}

make_signs :: proc(l: ^Landscape) -> (s: Signs) {
	assert(l.size % 2 == 0, "a landscape needs an even number of samples")
	s.size = l.size / 2
	n := s.size * s.size
	s.cover, s.marks, s.flow, s.lake, s.low = make([][4]u8, n), make([][4]u8, n), make([]f32, n), make([]f32, n), make([]f32, n)
	return
}

destroy_signs :: proc(s: ^Signs) {
	delete(s.cover)
	delete(s.marks)
	delete(s.flow)
	delete(s.lake)
	delete(s.low)
	s^ = {}
}

// Where water runs depends on everything above, so it is worked out for the whole landscape, after a stroke and not in it.
find_water :: proc(s: ^Signs, l: ^Landscape) {
	lower(s, l, whole(l))
	water_ways(s.low, s.size, l.spacing * 2, s.flow, s.lake)
}

// The same, from heights at half the size. Touches nothing else, so it may run beside everything.
water_ways :: proc(low: []f32, n: int, wide: f64, flow, lake: []f32) {
	d := drain(low, n, n, wide)
	defer destroy_drainage(&d)
	cell := f32(wide * wide)
	for &f, i in flow {
		f = clamp((math.log10(d.area[i] / cell) - 1.3) / 3, 0, 1)
		lake[i] = d.lake[i]
	}
	// Banks are wet as well.
	blurred := make([]f32, n * n)
	defer delete(blurred)
	for _ in 0 ..< 2 {
		for y in 0 ..< n do for x in 0 ..< n {
			k := y * n + x
			sum: f32
			for o in NEXT do sum += flow[clamp(y + o.y, 0, n - 1) * n + clamp(x + o.x, 0, n - 1)]
			blurred[k] = max(flow[k], sum / 8 * 1.3)
		}
		copy(flow, blurred)
	}
}

// Keeps the heights at half the size as the others are.
@(private)
lower :: proc(s: ^Signs, l: ^Landscape, r: Region) {
	for y in r.low.y / 2 ..< (r.high.y + 1) / 2 do for x in r.low.x / 2 ..< (r.high.x + 1) / 2 {
		k := y * 2 * l.size + x * 2
		s.low[y * s.size + x] = (l.height[k] + l.height[k + 1] + l.height[k + l.size] + l.height[k + l.size + 1]) / 4
	}
}

// How far around a place the signs look, in samples of the landscape.
SIGN_REACH :: 14

// Everything else, in a region of the landscape.
find_signs :: proc(s: ^Signs, l: ^Landscape, area: Region) -> Region {
	c := l.climate
	r := grow(l, area, SIGN_REACH)
	if is_empty(r) do return r
	lower(s, l, area)
	low, high := r.low / 2, (r.high + 1) / 2
	at :: #force_inline proc "contextless" (l: ^Landscape, x, y: int) -> f32 {
		return l.height[clamp(y, 0, l.size - 1) * l.size + clamp(x, 0, l.size - 1)]
	}
	for y in low.y ..< high.y do for x in low.x ..< high.x {
		k, i, j := y * s.size + x, x * 2, y * 2
		h := at(l, i, j)
		slope := [2]f32{at(l, i + 1, j) - at(l, i - 1, j), at(l, i, j + 1) - at(l, i, j - 1)} / f32(2 * l.spacing)
		steep := linalg.length(slope)
		// Rings at two distances: small holes and wide valleys both keep water, earth and snow.
		hollow: f32
		for reach in ([?]int{4, 12}) {
			sum: f32
			for o, q in NEXT {
				d := q < 4 ? reach : reach * 7 / 10
				sum += at(l, i + o.x * d, j + o.y * d)
			}
			hollow += (sum / 8 - h) / f32(f64(reach) * l.spacing) * 3
		}
		hollow = clamp(hollow, -1, 1)
		p := [2]f64{f64(i), f64(j)} * l.spacing
		patch := fbm(p / 900, c.seed, 5) // where the land differs for no reason one can see
		small := fbm(p / 160, c.seed + 9, 4)
		flow, lake := s.flow[k], s.lake[k]
		wet := c.rain + 0.30 * patch + 0.35 * flow * flow + 0.25 * max(hollow, 0) - 0.25 * max(-hollow, 0) - 0.20 * smooth(clamp(steep / 1.2, 0, 1))
		if lake > 0.05 do wet = max(wet, 0.95)
		wet = clamp(wet, 0, 1)
		shade := -linalg.dot(slope, c.north) / math.sqrt(1 + steep * steep) // falls towards the shade
		cold := clamp(c.cold + max(h, 0) * c.colder / 1000 + 0.05 * shade + 0.05 * patch, 0, 1)
		grows := smooth(clamp((wet - 0.25) * 3.5, 0, 1)) * smooth(clamp((0.76 - cold) * 9, 0, 1)) * smooth(clamp((0.85 - steep) * 3, 0, 1)) * smooth(clamp((h - c.shore) / 4, 0, 1))
		trees := grows * smooth(clamp((patch * 1.3 + small * 0.8 + c.forest - 0.42) * 5, 0, 1)) * (lake > 0.05 ? 0 : 1) * (1 - smooth(clamp((flow - 0.55) * 5, 0, 1)))
		dry := smooth(clamp((0.16 - c.rain) * 8, 0, 1))
		sand := max(smooth(clamp((c.shore * 1.6 - h) / max(c.shore, 0.1), 0, 1)), dry, 0.8 * smooth(clamp((flow - 0.62) * 6, 0, 1)) * smooth(clamp((0.2 - steep) * 8, 0, 1)))
		s.cover[k] = {byte_of(trees), byte_of(wet), byte_of(cold), byte_of(sand)}
		// The strongest paint of the four samples: kinds have no mean.
		best: Paint
		for o in ([4][2]int{{0, 0}, {1, 0}, {0, 1}, {1, 1}}) do if q := l.paint[(j + o.y) * l.size + i + o.x]; q.amount > best.amount do best = q
		s.marks[k] = {byte_of(hollow * 0.5 + 0.5), byte_of(flow), best.kind, best.amount}
	}
	return {low * 2, {min(high.x * 2, l.size), min(high.y * 2, l.size)}}
}

@(private)
byte_of :: #force_inline proc "contextless" (x: f32) -> u8 { return u8(clamp(x, 0, 1) * 255 + 0.5) }

// How much of each biome a place has; together they are 1. `cold` and `wet` as in the cover.
biomes_at :: proc(cold, wet, rain, height, shore: f32) -> (shares: [Biome]f32) {
	sum: f32
	for b, i in BIOMES {
		d := [2]f32{(cold - b.cold) / 0.13, ((i == .Desert ? rain : wet) - b.rain) / 0.22}
		if i == .Wetland || i == .Coast do continue
		shares[i] = math.exp(-0.5 * linalg.dot(d, d)) + 1e-6
		sum += shares[i]
	}
	marsh := smooth(clamp((wet - 0.88) * 12, 0, 1)) * smooth(clamp((0.7 - cold) * 8, 0, 1))
	beach := smooth(clamp((shore * 2 - height) / max(shore, 0.1), 0, 1))
	for &x in shares do x = x / sum * (1 - marsh) * (1 - beach)
	shares[.Wetland], shares[.Coast] = marsh * (1 - beach), beach
	return
}
