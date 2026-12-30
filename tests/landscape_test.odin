package tests

import "../engine/landscape"
import "core:log"
import "core:math"
import "core:slice"
import "core:testing"
import "core:time"

@(private = "file")
hilly :: proc(size: int) -> ^landscape.Landscape {
	l := landscape.make_landscape(size, 4)
	r := landscape.DEFAULT_RECIPE
	r.valleys, r.drops, r.slides = 0, 0, 0
	landscape.generate(l, r)
	return l
}

@(private = "file")
total :: proc(h: []f32) -> (sum: f64) {
	for x in h do sum += f64(x)
	return
}

// Every tool, on every kind of ground, then all of it back and forth again, to the last bit.
@(test)
strokes_can_be_undone :: proc(t: ^testing.T) {
	l := hilly(300)
	defer landscape.destroy(l)
	below := landscape.add_layer(l, "below")
	above := landscape.add_layer(l, "above")
	landscape.set_layer(l, above, 0.5, true)
	states: [dynamic][]f32
	defer {
		for s in states do delete(s)
		delete(states)
	}
	append(&states, slice.clone(l.height))
	for tool in landscape.Tool {
		b := landscape.DEFAULT_BRUSH
		b.tool, b.radius = tool, 90
		s := landscape.start_stroke(l, int(tool) % 2 == 0 ? below : above, b, {500, 600})
		landscape.continue_stroke(l, &s, {760, 640})
		landscape.finish_stroke(l, &s)
		now := slice.clone(l.height)
		if tool != .Paint do testing.expectf(t, !slice.equal(now, states[len(states) - 1]), "%v did nothing", tool)
		append(&states, now)
		for h in now do if math.is_nan(h) || abs(h) > 9000 {
			testing.expectf(t, false, "%v made a height of %v", tool, h)
			break
		}
		free_all(context.temp_allocator)
	}
	for i := len(landscape.Tool) - 1; i >= 0; i -= 1 {
		tool := landscape.Tool(i)
		testing.expect(t, landscape.undo(l))
		testing.expectf(t, slice.equal(l.height, states[i]), "undoing %v left something", tool)
	}
	testing.expect(t, !landscape.undo(l))
	testing.expect(t, len(below.tiles) == 0 && len(above.tiles) == 0)
	for tool, i in landscape.Tool {
		testing.expect(t, landscape.redo(l))
		testing.expectf(t, slice.equal(l.height, states[i + 1]), "doing %v again gave something else", tool)
	}
}

// Tools touch their own surroundings, keep only tiles, and leave locked layers alone.
@(test)
strokes_stay_where_they_are :: proc(t: ^testing.T) {
	l := hilly(1024)
	defer landscape.destroy(l)
	before := slice.clone(l.height)
	defer delete(before)
	layer := landscape.add_layer(l, "hill")
	landscape.take_changed(l)
	b := landscape.DEFAULT_BRUSH
	b.radius = 60
	s := landscape.start_stroke(l, layer, b, {2000, 2000})
	landscape.continue_stroke(l, &s, {2200, 2000})
	landscape.finish_stroke(l, &s)
	area := landscape.take_changed(l)
	testing.expect(t, area.low.x >= 483 && area.high.x <= 568 && area.low.y >= 483 && area.high.y <= 518)
	for h, i in l.height do if h != before[i] {
		x, y := i % l.size, i / l.size
		testing.expect(t, x >= area.low.x && x < area.high.x && y >= area.low.y && y < area.high.y)
	}
	testing.expectf(t, len(layer.tiles) <= 6, "%d tiles for a small stroke", len(layer.tiles))
	raised := slice.clone(l.height)
	defer delete(raised)
	// Hidden it is gone, weaker it is lower, and back it is the same.
	landscape.set_layer(l, layer, 1, false)
	testing.expect(t, slice.equal(l.height, before))
	landscape.set_layer(l, layer, 0.5, true)
	k := 500 * l.size + 520
	testing.expect(t, abs((l.height[k] - before[k]) * 2 - (raised[k] - before[k])) < 1e-3)
	landscape.set_layer(l, layer, 1, true)
	testing.expect(t, slice.equal(l.height, raised))
	layer.locked = true
	s = landscape.start_stroke(l, layer, b, {2000, 2000})
	landscape.finish_stroke(l, &s)
	testing.expect(t, slice.equal(l.height, raised) && len(l.undo) == 1)
	landscape.remove_layer(l, layer)
	testing.expect(t, slice.equal(l.height, before) && len(l.undo) == 0 && l.kept == 0)
	free_all(context.temp_allocator)
}

// How far a hand moves between two events must not matter.
@(test)
dabs_lie_at_equal_distances :: proc(t: ^testing.T) {
	a, b := hilly(256), hilly(256)
	defer landscape.destroy(a)
	defer landscape.destroy(b)
	brush := landscape.DEFAULT_BRUSH
	x := landscape.start_stroke(a, landscape.add_layer(a, "a"), brush, {300, 500})
	landscape.continue_stroke(a, &x, {700, 500})
	y := landscape.start_stroke(b, landscape.add_layer(b, "b"), brush, {300, 500})
	for i in 1 ..= 100 do landscape.continue_stroke(b, &y, {300 + f64(i) * 4, 500})
	testing.expectf(t, abs(x.dabs - y.dabs) <= 1, "%d dabs at once and %d in small steps", x.dabs, y.dabs)
	free_all(context.temp_allocator)
}

@(test)
water_finds_its_way :: proc(t: ^testing.T) {
	l := hilly(256)
	defer landscape.destroy(l)
	d := landscape.drain(l.base, l.size, l.size, l.spacing)
	defer landscape.destroy_drainage(&d)
	// Everybody reaches the edge, and all the rain leaves there.
	out: f64
	for to, k in d.to do if int(to) == k do out += f64(d.area[k])
	rain := f64(l.size * l.size) * 16
	testing.expectf(t, abs(out / rain - 1) < 1e-3, "%.0f of %.0f square metres reach the edge", out, rain)
	for k in 0 ..< len(d.to) {
		at, steps := k, 0
		for int(d.to[at]) != at && steps < 100_000 do at, steps = int(d.to[at]), steps + 1
		if steps >= 100_000 {
			testing.expect(t, false, "water runs in a circle")
			break
		}
	}
	// A bowl holds a lake up to its rim.
	bowl: [33 * 33]f32
	for &h, i in bowl {
		x, y := f32(i % 33 - 16), f32(i / 33 - 16)
		r := math.sqrt(x * x + y * y)
		h = r < 10 ? r : 20 - r
	}
	lake := landscape.drain(bowl[:], 33, 33, 1)
	defer landscape.destroy_drainage(&lake)
	testing.expectf(t, lake.lake[16 * 33 + 16] > 9 && lake.lake[16 * 33 + 16] <= 10.01, "the lake is %v deep", lake.lake[16 * 33 + 16])
}

// Rain and slides move earth but neither make nor lose any; what is too steep gets flatter.
@(test)
erosion_keeps_the_earth :: proc(t: ^testing.T) {
	l := hilly(256)
	defer landscape.destroy(l)
	h := slice.clone(l.base)
	defer delete(h)
	before := total(h)
	landscape.rain(h, 256, 256, 4, {drops = 60_000, seed = 3})
	most: f32
	for x, i in h do most = max(most, abs(x - l.base[i]))
	testing.expectf(t, abs(total(h) - before) < 1e-5 * abs(before), "%.1f became %.1f", before, total(h))
	testing.expectf(t, most > 0.5 && most < 80, "the most that changed is %v m", most)
	again := slice.clone(l.base)
	defer delete(again)
	landscape.rain(again, 256, 256, 4, {drops = 60_000, seed = 3})
	testing.expect(t, slice.equal(h, again), "the same rain gave something else")
	steepest :: proc(h: []f32) -> (s: f32) {
		for y in 1 ..< 255 do for x in 1 ..< 255 do s = max(s, abs(h[y * 256 + x + 1] - h[y * 256 + x]) / 4)
		return
	}
	first := steepest(h)
	before = total(h)
	landscape.slide(h, 256, 256, 4, 0.7, 200)
	testing.expectf(t, abs(total(h) - before) < 1e-5 * abs(before), "%.1f became %.1f", before, total(h))
	testing.expectf(t, steepest(h) < min(first, 0.85), "steepest %v, before %v", steepest(h), first)
}

// Neighbours made apart meet at their border, before water runs over them.
@(test)
made_ground_has_no_seams :: proc(t: ^testing.T) {
	a, b := landscape.make_landscape(129, 8), landscape.make_landscape(129, 8)
	defer landscape.destroy(a)
	defer landscape.destroy(b)
	r := landscape.DEFAULT_RECIPE
	r.valleys, r.drops, r.slides, r.coast = 0, 0, 0, 0.3
	landscape.generate(a, r)
	r.origin.x = 128 * 8
	landscape.generate(b, r)
	for y in 0 ..< 129 do testing.expect_value(t, a.height[y * 129 + 128], b.height[y * 129])
	start := time.tick_now()
	big := landscape.make_landscape(1024, 4)
	defer landscape.destroy(big)
	landscape.generate(big, landscape.DEFAULT_RECIPE)
	low, high, _ := slice.min_max(big.height)
	log.infof("1024 x 1024 with rivers, rain and slides: %.0f ms, from %.0f to %.0f m", time.duration_milliseconds(time.tick_since(start)), low, high)
	testing.expect(t, high - low > 200 && high < 4000)
}
