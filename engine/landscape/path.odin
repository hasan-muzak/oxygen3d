package landscape

import "core:math"
import "core:math/linalg"

// Roads and riverbeds along a curve through points. A path has a layer of its own: to change it, change its points and lay it
// again, and the ground below comes back where it no longer runs.

Path_Point :: struct {
	at:     [2]f64, // metres from the first sample
	height: Maybe(f32), // of the ground there when not given
}

Path :: struct {
	points: []Path_Point,
	width:  f64, // metres, of the flat part
	side:   f64, // metres on each side until the ground is as before
	depth:  f32, // of a bed below the ground beside it; 0 for roads
	falls:  bool, // never rises from the first point to the last, as water
	paint:  Maybe(u8), // kind of ground on the flat part
}

@(private)
Path_Spot :: struct {
	at:     [2]f64,
	height: f32,
}

// Through all points, without corners (Catmull and Rom).
@(private)
path_spots :: proc(l: ^Landscape, p: ^Path) -> []Path_Spot {
	spots := make([dynamic]Path_Spot, context.temp_allocator)
	n := len(p.points)
	point :: proc(l: ^Landscape, p: ^Path, i: int) -> [3]f64 {
		q := p.points[clamp(i, 0, len(p.points) - 1)]
		return {q.at.x, q.at.y, f64(q.height.? or_else height_at(l, q.at))}
	}
	for i in 0 ..< n - 1 {
		a, b, c, d := point(l, p, i - 1), point(l, p, i), point(l, p, i + 1), point(l, p, i + 2)
		steps := max(int(linalg.length(c.xy - b.xy) / l.spacing), 1)
		for k in 0 ..< steps + (i == n - 2 ? 1 : 0) {
			t := f64(k) / f64(steps)
			q := 0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t * t + (3 * b - a - 3 * c + d) * t * t * t)
			append(&spots, Path_Spot{q.xy, f32(q.z)})
		}
	}
	// Between points without heights the way follows the ground, but evenly: over about four times its width.
	free := true
	for q in p.points do if q.height != nil do free = false
	if free {
		reach := max(int(p.width * 2 / l.spacing), 2)
		ground := make([]f32, len(spots), context.temp_allocator)
		for s, i in spots do ground[i] = height_at(l, s.at)
		for &s, i in spots {
			sum, weight: f32
			for k in max(i - reach, 0) ..= min(i + reach, len(spots) - 1) {
				w := 1 - f32(abs(k - i)) / f32(reach + 1)
				sum += ground[k] * w
				weight += w
			}
			s.height = sum / weight
		}
	}
	if p.falls do for i in 1 ..< len(spots) do spots[i].height = min(spots[i].height, spots[i - 1].height)
	return spots[:]
}

// Removes what the layer holds and lays the path in it, as one step that can be undone.
lay_path :: proc(l: ^Landscape, layer: ^Layer, p: Path) {
	if layer.locked do return
	p := p
	begin_stroke(l)
	defer end_stroke(l)
	clear_layer(l, layer)
	if len(p.points) < 2 do return
	spots := path_spots(l, &p)
	reach := p.width / 2 + p.side
	area: Region
	for s in spots do area = join(area, brush_region(l, s.at, reach + l.spacing))
	if is_empty(area) do return
	wide, tall := area.high.x - area.low.x, area.high.y - area.low.y
	near := make([]f64, wide * tall)
	want := make([]f32, wide * tall)
	defer delete(near)
	defer delete(want)
	for &d in near do d = math.INF_F64
	// Each piece of the way tells the samples around it how far they are and how high it is there.
	for i in 0 ..< len(spots) - 1 {
		a, b := spots[i], spots[i + 1]
		along := b.at - a.at
		long := max(linalg.dot(along, along), 1e-9)
		r := overlap(area, join(brush_region(l, a.at, reach), brush_region(l, b.at, reach)))
		for y in r.low.y ..< r.high.y do for x in r.low.x ..< r.high.x {
			q := [2]f64{f64(x), f64(y)} * l.spacing - a.at
			t := clamp(linalg.dot(q, along) / long, 0, 1)
			d := linalg.length(q - along * t)
			k := (y - area.low.y) * wide + x - area.low.x
			if d < near[k] do near[k], want[k] = d, math.lerp(a.height, b.height, f32(t))
		}
	}
	for y in area.low.y ..< area.high.y do for x in area.low.x ..< area.high.x {
		k := (y - area.low.y) * wide + x - area.low.x
		h := l.height[y * l.size + x]
		if near[k] >= reach {
			want[k] = h
			continue
		}
		flat := f32(near[k] / (p.width / 2))
		// A bed is round and deepest in the middle; a road is flat.
		if p.depth > 0 do want[k] -= p.depth * (1 - 0.6 * min(flat * flat, 1))
		if near[k] > p.width / 2 do want[k] = math.lerp(want[k], h, smooth(f32((near[k] - p.width / 2) / max(p.side, 1e-6))))
		if p.depth > 0 do want[k] = min(want[k], h) // water does not pile up earth
	}
	write_heights(l, layer, area, want)
	kind, painted := p.paint.?
	if !painted do return
	for ty in area.low.y / TILE ..= (area.high.y - 1) / TILE do for tx in area.low.x / TILE ..= (area.high.x - 1) / TILE {
		part := overlap(area, tile_region(l, {i32(tx), i32(ty)}))
		t: ^Tile
		for y in part.low.y ..< part.high.y do for x in part.low.x ..< part.high.x {
			// The border is as soft as the samples allow.
			amount := clamp((p.width / 2 - near[(y - area.low.y) * wide + x - area.low.x]) / l.spacing + 0.5, 0, 1)
			if amount <= 0 do continue
			if t == nil do t = edit_tile(l, layer, {i32(tx), i32(ty)})
			if t.paint == nil do t.paint = new([TILE * TILE]Paint)
			t.paint[(y - ty * TILE) * TILE + x - tx * TILE] = {kind, u8(amount * 255 + 0.5)}
		}
		if t != nil do compose(l, part)
	}
}

// Within a stroke.
@(private)
clear_layer :: proc(l: ^Landscape, layer: ^Layer) {
	for len(layer.tiles) > 0 {
		at: [2]i32
		for key in layer.tiles {
			at = key
			break
		}
		t := edit_tile(l, layer, at) // keeps a copy to undo
		delete_key(&layer.tiles, at)
		free_tile(t)
		compose(l, tile_region(l, at))
	}
}
