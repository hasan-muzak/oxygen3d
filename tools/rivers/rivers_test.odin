package rivers

import "core:math"
import "core:testing"

// An island with bumpy slopes, a steep step and a hollow.
@(private)
make_island :: proc() -> (land, rain: []f32) {
	n, cell_size = 768, 24
	land, rain = make([]f32, n * n), make([]f32, n * n)
	for y in 0 ..< n do for x in 0 ..< n {
		at := [2]f32{f32(x), f32(y)}
		d := at - f32(n) / 2
		r := math.sqrt(d.x * d.x + d.y * d.y) / (f32(n) / 2)
		h := 700 * (0.85 - r) + 90 * noise(at / 60, 1) + 35 * noise(at / 17, 2)
		if r < 0.45 do h += 120
		h -= 160 * math.exp(-(math.pow((at.x - 495) / 39, 2) + math.pow((at.y - 375) / 30, 2)))
		land[y * n + x], rain[y * n + x] = h, 0.6
	}
	return
}

@(test)
water_stays_between_its_banks :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	land, rain := make_island()
	ground, level, run, falls, count, lakes := find_water(land, rain)
	testing.expectf(t, count > 500 && lakes > 0 && len(falls) > 0, "%d nodes, %d lakes, %d falls", count, lakes, len(falls))
	rivers, dry_bed, spills := 0, 0, 0
	for c in 0 ..< n * n {
		if run[c].w != 3 do continue
		rivers += 1
		dry_bed += int(ground[c] >= level[c])
		x, y := c % n, c / n
		for d in NEIGHBOURS {
			u, v := x + d.x, y + d.y
			if u < 0 || v < 0 || u >= n || v >= n do continue
			k := v * n + u
			spills += int(run[k].w == 0 && ground[k] < level[c] + FREE - 0.01)
		}
	}
	testing.expectf(t, rivers > 1000 && dry_bed == 0 && spills == 0, "%d river cells, %d without water, %d banks too low", rivers, dry_bed, spills)
	for f in falls do testing.expectf(t, f.top - f.bottom >= FALL_LEAST && f.top - f.bottom <= FALL_MOST, "a fall of %.1f m", f.top - f.bottom)
}

@(test)
rivers_never_climb :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	land, rain := make_island()
	kind := make([]Kind, n * n)
	filled, down, order := drain(land, kind)
	find_lakes(land, filled, kind)
	area := make([]f32, n * n)
	for i in 0 ..< n * n do area[i] = kind[i] == .Sea ? 0 : rain[i] * cell_size * cell_size * 1e-6
	#reverse for i in order do if down[i] >= 0 do area[down[i]] += area[i]
	nodes := make_nodes(land, filled, kind, down, order, area)
	place(nodes)
	set_levels(nodes, land)
	cut_falls(nodes)
	climbs, ends := 0, 0
	for p in nodes {
		if p.down >= 0 do climbs += int(nodes[p.down].level > p.level + 1e-3)
		else do ends += int(kind[p.cell] != .Sea)
	}
	testing.expectf(t, climbs == 0 && ends == 0, "%d of %d nodes run uphill, %d end on land", climbs, len(nodes), ends)
}
