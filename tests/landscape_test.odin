package tests

import "../engine/gpu"
import "../engine/landscape"
import "../engine/planet"
import "../engine/render"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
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

// Only the tiles around a stroke are made again. That must give what making everything again gives.
@(test)
shaped_ground_is_made_again :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	center := dry_place(9)
	l := landscape.make_landscape(512, 4)
	defer landscape.destroy(l)
	recipe := landscape.DEFAULT_RECIPE
	recipe.width, recipe.low = 1500, 200
	landscape.generate(l, recipe)
	maps: render.Maps
	defer render.destroy_maps(&maps)
	land, problem := render.show_landscape(&maps, l, center)
	if !testing.expect(t, problem == "", problem) do return
	defer render.hide_landscape(land)
	// There and back.
	for p in ([?][2]f64{{0, 0}, {1000, 1022}, {2000, 5}}) {
		q := render.landscape_place(land, render.landscape_position(land, p) * 1.0001)
		testing.expectf(t, linalg.length(p - q) < 0.02, "%v came back as %v", p, q)
	}
	s: Stage
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.weather, settings.maps, settings.anti_aliasing, settings.render_scale = .Low, false, &maps, .Off, 1
	if !testing.expect(t, stage_start(&s, settings, 480, 270, .Clear)) do return
	defer stage_end(&s)
	stage_look(&s, 0, -15)
	stage_settle(&s)
	stage_draw(&s, 4, 0)
	before := stage_picture(&s)
	defer delete(before)
	layer := landscape.add_layer(l, "hill")
	b := landscape.DEFAULT_BRUSH
	b.radius, b.strength = 60, 1
	at := render.landscape_place(land, s.camera.position + s.camera.forward * 120)
	stroke := landscape.start_stroke(l, layer, b, at)
	made := 0
	for i in 0 ..< 10 {
		landscape.continue_stroke(l, &stroke, at + {f64(i) * 10, 0})
		render.update_landscape(s.r, land, false)
		stage_draw(&s, 1, 0)
		made = max(made, len(s.r.terrain.planet.new_tiles))
	}
	landscape.finish_stroke(l, &stroke)
	// Letting go must not stop the picture, although all water looks for a new way.
	start := time.tick_now()
	render.update_landscape(s.r, land, true)
	let_go := time.duration_milliseconds(time.tick_since(start))
	render.finish_landscape(s.r, land)
	log.infof("letting go takes %.2f ms", let_go)
	testing.expectf(t, let_go < 5, "letting go stops the picture for %.1f ms", let_go)
	settle_all :: proc(s: ^Stage) {
		for _ in 0 ..< 200 {
			stage_draw(s, 1, 0)
			if len(s.r.terrain.planet.stale) == 0 do break
		}
		stage_settle(s)
		stage_draw(s, 40, 0) // maps of light and shadow look for changes in turn
	}
	settle_all(&s)
	after := stage_picture(&s)
	defer delete(after)
	testing.expectf(t, likeness(before, after) < 35, "nothing to see of a hill")
	ground := render.make_ground(settings)
	height := planet.ground_height(&ground, render.landscape_position(land, at + {40, 0}), 20)
	testing.expectf(t, abs(height - f64(landscape.sample(l.height, l.size, (at + {40, 0}) / 4))) < 1.5, "the CPU finds %.2f m where %.2f m are", height, landscape.sample(l.height, l.size, (at + {40, 0}) / 4))
	// Everything again.
	values := slice.clone(([^]u32)(maps.values.mapped)[:maps.values.size / 4])
	defer delete(values)
	l.changed = landscape.whole(l)
	render.finish_landscape(s.r, land)
	testing.expect(t, slice.equal(values, ([^]u32)(maps.values.mapped)[:maps.values.size / 4]), "smaller copies of the heights are out of date")
	settle_all(&s)
	again := stage_picture(&s)
	defer delete(again)
	log.infof("a stroke of %v m makes at most %d tiles in a frame; likeness to all made again %.1f dB, to before %.1f dB", b.radius, made, likeness(after, again), likeness(before, after))
	testing.expect(t, likeness(after, again) > 50)
	for landscape.undo(l) {}
	render.finish_landscape(s.r, land)
	settle_all(&s)
	back := stage_picture(&s)
	defer delete(back)
	testing.expectf(t, likeness(before, back) > 45, "undone, it looks %.1f dB like before", likeness(before, back))
}

// Lines through mountains, against walking along them in tiny steps.
@(test)
rays_find_the_ground :: proc(t: ^testing.T) {
	l := hilly(512)
	defer landscape.destroy(l)
	wide := f64(l.size - 1) * l.spacing
	state := u32(1)
	next :: proc(s: ^u32) -> f64 {
		s^ = s^ * 1664525 + 1013904223
		return f64(s^ >> 8) / f64(1 << 24)
	}
	hits, wrong := 0, 0
	for _ in 0 ..< 400 {
		from := [3]f64{(next(&state) * 1.4 - 0.2) * wide, (next(&state) * 1.4 - 0.2) * wide, 0}
		to := [3]f64{(next(&state) * 1.4 - 0.2) * wide, (next(&state) * 1.4 - 0.2) * wide, 0}
		from.z, to.z = 900 * next(&state), 700 * next(&state) - 100
		share, hit := landscape.raycast(l, from, to)
		// Every tenth of a sample.
		n := int(linalg.length(to.xy - from.xy) / l.spacing * 10) + 1
		slow, found := 0.0, false
		for i in 0 ..= n {
			p := math.lerp(from, to, f64(i) / f64(n))
			if min(p.x, p.y) < 0 || max(p.x, p.y) > wide do continue
			if p.z <= f64(landscape.height_at(l, p.xy)) {
				slow, found = f64(i) / f64(n), true
				break
			}
		}
		hits += int(hit)
		// The slow way may miss a peak it steps over, but never finds one earlier.
		if found && (!hit || share > slow + 1e-6) do wrong += 1
		if hit {
			p := math.lerp(from, to, share)
			if p.z > f64(landscape.height_at(l, p.xy)) + 0.01 do wrong += 1
			if found && slow - share > 3 / f64(n) {
				// Then it must really be under the ground a little farther on.
				q := math.lerp(from, to, share + 1e-7)
				if q.z > f64(landscape.height_at(l, q.xy)) + 0.01 do wrong += 1
			}
		}
	}
	testing.expectf(t, wrong == 0, "%d of 400 lines are wrong", wrong)
	testing.expectf(t, hits > 100 && hits < 400, "%d of 400 lines hit", hits)
	start := time.tick_now()
	sum: f64
	for i in 0 ..< 10_000 {
		s, _ := landscape.raycast(l, {0, f64(i % 500) * 4, 1500}, {wide, wide - f64(i % 500) * 4, 0})
		sum += s
	}
	log.infof("a line takes %.2f microseconds, over %.0f m on average", time.duration_microseconds(time.tick_since(start)) / 10_000, sum / 10_000 * wide)
}

// Straight up after a stroke, lines must know the new ground.
@(test)
rays_know_new_hills :: proc(t: ^testing.T) {
	l := landscape.make_landscape(256, 4)
	defer landscape.destroy(l)
	landscape.compose(l, landscape.whole(l))
	_, before := landscape.raycast(l, {0, 512, 10}, {1000, 512, 10})
	b := landscape.DEFAULT_BRUSH
	b.radius, b.strength, b.tool, b.step = 80, 1, .Stamp, 40
	layer := landscape.add_layer(l, "hill")
	s := landscape.start_stroke(l, layer, b, {500, 512})
	landscape.finish_stroke(l, &s)
	share, after := landscape.raycast(l, {0, 512, 10}, {1000, 512, 10})
	testing.expect(t, !before && after)
	testing.expectf(t, share > 0.4 && share < 0.5, "it meets the hill at %.0f m", share * 1000)
}

@(test)
roads_are_flat_and_rivers_fall :: proc(t: ^testing.T) {
	l := hilly(512)
	defer landscape.destroy(l)
	before := slice.clone(l.height)
	defer delete(before)
	road := landscape.add_layer(l, "road")
	points := []landscape.Path_Point{{at = {200, 300}}, {at = {800, 700}}, {at = {1300, 600}}, {at = {1800, 1500}}}
	landscape.lay_path(l, road, {points = points, width = 24, side = 40, paint = 3})
	for p in points[1:3] {
		// Across the road, whichever way it runs, the flat part has hardly any slope sideways.
		testing.expectf(t, landscape.slope_at(l, p.at) < 25, "%.0f degrees on the road", landscape.slope_at(l, p.at))
		k := int(p.at.y / 4) * l.size + int(p.at.x / 4)
		testing.expect(t, l.paint[k] == {3, 255}, "the road is not painted")
	}
	far := 0
	for h, i in l.height do if h != before[i] {
		at := [2]f64{f64(i % l.size), f64(i / l.size)} * 4
		if at.x < 140 || at.x > 1860 do far += 1
	}
	testing.expect(t, far == 0, "ground far from the road has changed")
	// Laid elsewhere, the old way is as it was.
	landscape.lay_path(l, road, {points = {{at = {200, 1800}}, {at = {900, 1900}}}, width = 24, side = 40, paint = 3})
	k := 700 / 4 * l.size + 800 / 4
	testing.expect(t, l.height[k] == before[k] && l.paint[k].amount == 0, "the old road is still there")
	landscape.undo(l)
	testing.expect(t, l.paint[k] == {3, 255}, "the road did not come back")
	landscape.undo(l)
	testing.expect(t, slice.equal(before, l.height))

	river := landscape.add_layer(l, "river")
	landscape.lay_path(l, river, {points = points, width = 24, side = 40, depth = 3, falls = true})
	raised := 0
	for h, i in l.height do if h > before[i] + 1e-3 do raised += 1
	testing.expectf(t, raised == 0, "a riverbed raised %d samples", raised)
	last := math.INF_F32
	for p in points {
		h := landscape.height_at(l, p.at)
		testing.expectf(t, h <= last + 0.1, "the river climbs from %.2f to %.2f m", last, h)
		last = h
	}
}

@(test)
landscapes_survive_a_file :: proc(t: ^testing.T) {
	l := hilly(300)
	defer landscape.destroy(l)
	a, b := landscape.add_layer(l, "hills"), landscape.add_layer(l, "Wege und Bäche")
	landscape.set_layer(l, b, 0.7, true)
	for tool in ([?]landscape.Tool{.Raise, .Paint}) {
		brush := landscape.DEFAULT_BRUSH
		brush.tool, brush.kind = tool, 4
		s := landscape.start_stroke(l, tool == .Raise ? a : b, brush, {500, 600})
		landscape.continue_stroke(l, &s, {800, 640})
		landscape.finish_stroke(l, &s)
	}
	b.locked = true
	l.climate.rain = 0.9
	path := fmt.tprintf("build/landscape_test_%d.land", os.get_pid())
	defer os.remove(path)
	problem := landscape.save(l, path)
	if !testing.expect(t, problem == "", problem) do return
	testing.expect(t, landscape.width_in_file(path) == f64(l.size) * l.spacing, "the head of the file tells another width")
	k, wrong := landscape.load(path)
	if !testing.expect(t, wrong == "", wrong) do return
	defer landscape.destroy(k)
	testing.expect(t, slice.equal(l.height, k.height) && slice.equal(l.paint, k.paint) && slice.equal(l.bounds, k.bounds) && l.climate == k.climate)
	testing.expect(t, len(k.layers) == 2 && k.layers[1].name == "Wege und Bäche" && k.layers[1].locked && k.layers[1].opacity == 0.7)
	data, _ := os.read_entire_file(path, context.temp_allocator)
	// Cut off, or one bit wrong, anywhere.
	for i in 0 ..< 8 {
		broken := slice.clone(data, context.temp_allocator)
		if i % 2 == 0 do broken = broken[:len(broken) * i / 8]
		else do broken[len(broken) * i / 8] ~= 4
		_ = os.write_entire_file(path, broken)
		_, wrong = landscape.load(path)
		testing.expectf(t, wrong != "", "damage %d was not noticed", i)
	}
}

// Asked and drawn must be the same ground.
@(test)
ground_answers_questions :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	l := landscape.make_landscape(512, 4)
	defer landscape.destroy(l)
	recipe := landscape.DEFAULT_RECIPE
	recipe.width, recipe.low = 1500, 200
	landscape.generate(l, recipe)
	maps: render.Maps
	defer render.destroy_maps(&maps)
	land, problem := render.show_landscape(&maps, l, dry_place(9))
	if !testing.expect(t, problem == "", problem) do return
	defer render.hide_landscape(land)
	material, wrong := render.load_material("assets/ground/material.json")
	if !testing.expect(t, wrong == "", wrong) do return
	defer render.destroy_material(&material)
	settings := render.DEFAULT_SETTINGS
	settings.maps = &maps
	ground := render.make_ground(settings)
	steep, rocky := 0, 0
	for i in 0 ..< 200 {
		at := [2]f64{f64(300 + i * 7 % 1400), f64(300 + i * 131 % 1400)}
		foot := render.landscape_position(land, at)
		a := render.ask_ground(land, &ground, &material, foot)
		sum, shares: f32
		for x in a.layers do sum += x
		for x in a.place.biomes do shares += x
		testing.expectf(t, abs(sum - 1) < 1e-3 && abs(shares - 1) < 1e-3, "layers make %.3f, biomes %.3f", sum, shares)
		if a.slope > 45 {
			steep += 1
			rocky += int(a.layer == 4 || a.layer == 3)
		}
		// Straight down, and slanted.
		up := linalg.normalize(foot)
		top := foot + up * 3000
		p, hit := render.raycast_ground(land, &ground, top, foot - up * 100)
		testing.expectf(t, hit && abs(linalg.length(p) - render.EARTH_RADIUS - a.height) < 0.01, "a line down finds %.2f m, the ground is at %.2f m", linalg.length(p) - render.EARTH_RADIUS, a.height)
		p, hit = render.raycast_ground(land, &ground, top + {900, -300, 200}, foot - up * 100)
		if hit do testing.expectf(t, abs(linalg.length(p) - render.EARTH_RADIUS - planet.ground_height(&ground, linalg.normalize(p))) < 0.02, "a slanted line ends in the air")
		else do testing.expect(t, false, "a slanted line finds nothing")
	}
	testing.expectf(t, steep > 5 && rocky * 10 >= steep * 9, "%d of %d steep places are rock or scree", rocky, steep)
	// Painted ground is what was painted.
	b := landscape.DEFAULT_BRUSH
	b.tool, b.kind, b.strength, b.hardness = .Paint, 5, 1, 0.9
	s := landscape.start_stroke(l, landscape.add_layer(l, "paint"), b, {1000, 1000})
	landscape.finish_stroke(l, &s)
	a := render.ask_ground(land, &ground, &material, render.landscape_position(land, {1000, 1000}))
	testing.expectf(t, a.layer == 5 && a.layers[5] > 0.95, "painted with 5, found %d (%.2f)", a.layer, a.layers[a.layer])
}

// Work that is shared among processors must give the same land every time.
@(test)
made_ground_is_always_the_same :: proc(t: ^testing.T) {
	first: []f32
	defer delete(first)
	for i in 0 ..< 3 {
		l := landscape.make_landscape(700, 8)
		defer landscape.destroy(l)
		landscape.generate(l, landscape.DEFAULT_RECIPE)
		if i == 0 do first = slice.clone(l.height)
		else do testing.expect(t, slice.equal(first, l.height), "the same recipe gave another land")
	}
}

// Fine samples around an eye that walks and jumps over a land that is not in memory with all of them.
@(test)
squares_follow_the_eye :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	l := landscape.make_landscape(1024, 16)
	defer landscape.destroy(l)
	recipe := landscape.DEFAULT_RECIPE
	recipe.low = 200
	landscape.generate(l, recipe)
	source := landscape.Source{coarse = l, levels = 3, seed = 4}
	maps: render.Maps
	defer render.destroy_maps(&maps)
	land, problem := render.show_landscape(&maps, l, dry_place(9), source = &source)
	if !testing.expect(t, problem == "", problem) do return
	defer render.hide_landscape(land)
	source.signs = &land.signs
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.weather, settings.maps, settings.anti_aliasing, settings.render_scale = .Low, false, &maps, .Off, 1
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 320, 180, .Clear)) do return
	defer stage_end(&s)
	ground := render.make_ground(settings)
	bytes := maps.values.size
	// What the ground is and what the samples say, near a place.
	check :: proc(t: ^testing.T, land: ^render.Shown_Landscape, ground: ^planet.Ground, source: ^landscape.Source, at: [2]f64, level: int) -> (worst: f64) {
		spacing := landscape.level_spacing(source, level)
		low := [2]int{int(at.x / spacing) / 2 * 2, int(at.y / spacing) / 2 * 2}
		heights: [32 * 32]f32
		cover, marks: [16 * 16][4]u8
		landscape.fill_square(source, level, low, 32, heights[:], cover[:], marks[:])
		detail := ground.maps[0].detail.x
		for &m in ground.maps do m.detail.x = 0
		for y in 0 ..< 32 do for x in 0 ..< 32 {
			h := planet.ground_height(ground, render.landscape_position(land, (linalg.to_f64(low) + {f64(x), f64(y)}) * spacing), planet.MAX_OCTAVES)
			worst = max(worst, abs(h - f64(heights[y * 32 + x])))
		}
		for &m in ground.maps do m.detail.x = detail
		return
	}
	for place in ([?][2]f64{{8000, 8000}, {8300, 8100}, {3200, 12000}}) {
		foot := render.landscape_position(land, place)
		// Right after a jump there may be coarse ground, but never none.
		h := planet.ground_height(&ground, foot)
		coarse := f64(landscape.height_at(l, place))
		testing.expectf(t, abs(h - coarse) < 25, "at %v the ground is at %.1f m, the coarse land at %.1f m", place, h, coarse)
		render.finish_windows(s.r, land, foot)
		ground = render.make_ground(settings)
		worst := check(t, land, &ground, &source, place, 3)
		testing.expectf(t, worst < 0.05, "at %v, samples and ground differ by %.3f m", place, worst)
	}
	testing.expect(t, maps.values.size == bytes)
	log.infof("%d squares, the longest took %.0f ms; %.0f MB for %.0f million samples", land.windows.filled, land.windows.longest, f64(bytes) / 1e6, math.pow(f64(landscape.level_size(&source, 3)), 2) / 1e6)
	// A walk, during which the picture goes on: no frame may wait for a square.
	longest := 0.0
	for i in 0 ..< 240 {
		at := [2]f64{3200 + f64(i) * 8, 12000}
		start := time.tick_now()
		render.update_landscape(s.r, land, false, render.landscape_position(land, at))
		longest = max(longest, time.duration_milliseconds(time.tick_since(start)))
		if i % 8 == 0 do stage_draw(&s, 1, 0)
	}
	testing.expectf(t, longest < 8, "a frame waited %.1f ms", longest)
	render.finish_windows(s.r, land, render.landscape_position(land, {3200 + 1920, 12000}))
	ground = render.make_ground(settings)
	testing.expect(t, check(t, land, &ground, &source, {3200 + 1920, 12000}, 3) < 0.05)
	log.infof("the longest frame worked %.2f ms on squares", longest)

	// The GPU must find the same heights, where squares meet and fade as well.
	pipeline, ok := gpu.create_compute_pipeline("terrain_gen_maps", "gen_surface_height", {8, 8, 1})
	if !testing.expect(t, ok) do return
	defer gpu.destroy_compute_pipeline(&pipeline)
	nodes: [dynamic]planet.Node
	defer delete(nodes)
	for offset in ([?]f64{0, 900, 1010, 2000, 3500}) {
		dir := linalg.normalize(render.landscape_position(land, {5120 + offset, 12000}))
		for level in i32(12) ..= planet.MAX_LEVEL {
			best := -1.0
			node := planet.Node{}
			for face in i32(0) ..< 6 do if d := linalg.dot(planet.face_direction(face, 0, 0), dir); d > best do best, node.face = d, face
			for node.level < level {
				near := math.INF_F64
				up := node
				for i in i32(0) ..< 4 {
					child := planet.Node{up.face, up.level + 1, up.x * 2 + (i & 1), up.y * 2 + (i >> 1)}
					_, d, _ := planet.make_patch(render.EARTH_RADIUS, child, 0)
					if away := linalg.length(d - dir); away < near do near, node = away, child
				}
			}
			append(&nodes, node)
		}
	}
	patches := make([]planet.Patch, len(nodes))
	defer delete(patches)
	for node, i in nodes do patches[i], _, _ = planet.make_patch(render.EARTH_RADIUS, node, i)
	compare_heights(t, pipeline, &ground, &maps, nodes[:], patches)
}

@(test)
large_landscapes_come_from_files :: proc(t: ^testing.T) {
	l := hilly(300)
	defer landscape.destroy(l)
	signs := landscape.make_signs(l)
	defer landscape.destroy_signs(&signs)
	landscape.find_water(&signs, l)
	landscape.find_signs(&signs, l, landscape.whole(l))
	made := landscape.Source{coarse = l, signs = &signs, levels = 2, seed = 3}
	path := fmt.tprintf("build/store_test_%d.store", os.get_pid())
	defer os.remove(path)
	problem := landscape.store(&made, path)
	if !testing.expect(t, problem == "", problem) do return
	testing.expect(t, landscape.width_in_file(path) == f64(l.size) * l.spacing, "the head of the store tells another width")
	read, wrong := landscape.open_source(path)
	if !testing.expect(t, wrong == "", wrong) do return
	N :: 200
	a, b := make([]f32, N * N), make([]f32, N * N)
	ca, cb, ma, mb := make([][4]u8, N * N / 4), make([][4]u8, N * N / 4), make([][4]u8, N * N / 4), make([][4]u8, N * N / 4)
	defer {
		delete(a); delete(b); delete(ca); delete(cb); delete(ma); delete(mb)
	}
	// Across tiles, over the edges, and at every level.
	for q in ([?][3]int{{0, 0, 0}, {0, 200, 180}, {1, 150, 156}, {2, 200, 400}, {2, 1100, -60}, {2, -40, 1120}}) {
		testing.expect(t, landscape.fill_square(&made, q.x, q.yz, N, a, ca, ma) && landscape.fill_square(read, q.x, q.yz, N, b, cb, mb))
		worst: f32
		for h, i in a do worst = max(worst, abs(h - b[i]))
		testing.expectf(t, worst < 0.02, "level %d at %v differs by %.3f m", q.x, q.yz, worst)
		testing.expectf(t, slice.equal(ca, cb) && slice.equal(ma, mb), "signs of level %d at %v differ", q.x, q.yz)
	}
	coarse := read.coarse
	landscape.close_source(read)
	landscape.destroy(coarse)
	data, _ := os.read_entire_file(path, context.temp_allocator)
	_ = os.write_entire_file(path, data[:len(data) - 5])
	_, wrong = landscape.open_source(path)
	testing.expect(t, wrong != "", "a file that was cut off was read")
	// One wrong byte in a fine tile: the coarse land opens, that square is refused.
	data[len(data) - 5] ~= 1
	_ = os.write_entire_file(path, data)
	read, wrong = landscape.open_source(path)
	if !testing.expect(t, wrong == "", wrong) do return
	testing.expect(t, !landscape.fill_square(read, 2, {1000, 1000}, N, b, cb, mb), "a damaged tile was believed")
	coarse = read.coarse
	landscape.close_source(read)
	landscape.destroy(coarse)
}

// A stone takes on the ground where it goes into it, and stays a stone above.
@(test)
stones_go_into_the_ground_softly :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	l := landscape.make_landscape(256, 4)
	defer landscape.destroy(l)
	for &h in l.base do h = 200
	landscape.compose(l, landscape.whole(l))
	maps: render.Maps
	defer render.destroy_maps(&maps)
	land, problem := render.show_landscape(&maps, l, dry_place(9), detail = 0)
	if !testing.expect(t, problem == "", problem) do return
	defer render.hide_landscape(land)
	things: render.Things
	defer render.destroy_things(&things)
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.weather, settings.maps, settings.things, settings.anti_aliasing, settings.render_scale = .Low, false, &maps, &things, .Off, 1
	settings.shadows = false
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 320, 240, .Clear)) do return
	defer stage_end(&s)
	ground := render.make_ground(settings)
	up := linalg.normalize(s.camera.position)
	foot := linalg.normalize(s.camera.position + (s.camera.forward - up * linalg.dot(s.camera.forward, up)) * 12)
	foot *= render.EARTH_RADIUS + planet.ground_height(&ground, foot)
	eye := s.camera.position
	s.camera.position = linalg.normalize(eye) * (render.EARTH_RADIUS + planet.ground_height(&ground, eye) + 2)
	append(&things.bodies, render.Body{mesh = render.add_ball(&things, 32), place = foot, turn = 1, size = 2, color = {0.8, 0.05, 0.05}, roughness = 0.8})
	stage_settle(&s)
	r := &s.r.debug
	r^ = .Albedo
	stage_draw(&s, 8, 0)
	hard := stage_picture(&s)
	defer delete(hard)
	render.rest_on_ground(land, &ground, nil, &things.bodies[0], 1)
	stage_draw(&s, 8, 0)
	soft := stage_picture(&s)
	defer delete(soft)
	// Rows in which something changed.
	first, last := 240, -1
	for y in 0 ..< 240 do for x in 0 ..< 320 {
		h, k := hard[y * 320 + x], soft[y * 320 + x]
		for c in 0 ..< 3 do if abs(int(h[c]) - int(k[c])) > 8 do first, last = min(first, y), max(last, y)
	}
	top := 240
	for y in 0 ..< 240 do for x in 0 ..< 320 {
		h := hard[y * 320 + x]
		if abs(int(h.r) - int(h.b)) > 80 && h.g < 110 do top = min(top, y) // red, whichever way round the colours lie
	}
	log.infof("the stone begins in row %d, soil in rows %d to %d", top, first, last)
	testing.expect(t, last > first && top < first - 5, "soil has to lie at the foot, and not on the top")
}
