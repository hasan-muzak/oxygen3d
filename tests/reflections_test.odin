package tests

import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:testing"

@(private)
turn_to :: proc(right, up, out: [3]f64) -> quaternion256 {
	return linalg.quaternion_from_matrix3(matrix[3, 3]f64{
		right.x, up.x, out.x,
		right.y, up.y, out.y,
		right.z, up.z, out.z,
	})
}

@(private)
clear_air :: proc(things: ^render.Things) -> render.Settings {
	s := plain_settings(things)
	s.weather, s.glare, s.occlusion, s.anti_aliasing, s.render_scale, s.quality = false, false, false, .Off, 1, .Medium
	return s
}

// What a perfect mirror shows is what a camera behind it would see. So the same is drawn twice: in the mirror, and from there.
@(test)
mirrors_show_what_a_camera_behind_them_sees :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	plants, problem := make_plants()
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_models(&plants)
	for lying in ([2]bool{false, true}) do for weather in ([2]bool{false, true}) {
		things: render.Things
		defer render.destroy_things(&things)
		settings := clear_air(&things)
		settings.weather = weather
		if weather do settings.models = &plants
		s: Stage
		if !testing.expect(t, stage_start(&s, settings, 640, 360, .Clear)) do return
		defer stage_end(&s)
		stage_look(&s, 20, lying ? -25 : -5)
		up := linalg.normalize(s.camera.position)
		s.camera.position += up * 3
		c := s.camera
		level := linalg.normalize(c.forward - up * linalg.dot(c.forward, up))
		normal := lying ? up : -level
		place := lying ? c.position - up * 2 + level * 6 : c.position + level * 5
		m := render.Mirror{place = place, normal = normal, up = lying ? level : up, size = lying ? [2]f64{} : {4, 2}}
		// The thing that is the mirror, white metal, and others for it to show.
		half := lying ? [2]f32{40, 40} : {4, 2}
		pane := render.make_body(render.add_box(&things, {half.x * 2, half.y * 2, 0.02}), place - normal * 0.01, 1, 0.01)
		pane.metal, pane.no_shadow = true, true
		pane.turn = turn_to(linalg.cross(m.up, normal), m.up, normal)
		append(&things.bodies, pane)
		box := render.add_box(&things, {0.6, 0.6, 0.6})
		for i in 0 ..< 5 {
			at := lying ? place + level * (2 + f64(i)) + c.right * (f64(i) - 2) * 2 + up * (0.9 + 0.3 * f64(i)) : c.position - level * (2 + f64(i)) + c.right * (f64(i) - 2) * 2.2 + up * 0.4 * f64(i)
			b := render.make_body(box, at, {0.1 + 0.2 * f32(i), 0.6, 0.9 - 0.2 * f32(i)})
			b.turn = linalg.quaternion_angle_axis_f64(f64(i), linalg.normalize([3]f64{1, 2, 3}))
			append(&things.bodies, b)
		}
		append(&s.r.reflections.mirrors, m)
		s.r.reflections.look.mirror_scale = 1
		stage_settle(&s)
		mirrored := stage_picture(&s)
		defer delete(mirrored)
		flip :: proc(v, n: [3]f64) -> [3]f64 { return v - n * (2 * linalg.dot(v, n)) }
		s.camera.position = c.position - normal * (2 * linalg.dot(c.position - place, normal))
		s.camera.forward, s.camera.up, s.camera.right = flip(c.forward, normal), flip(c.up, normal), -flip(c.right, normal)
		clear(&s.r.reflections.mirrors)
		things.bodies[0].hidden = true
		stage_settle(&s)
		straight := stage_picture(&s)
		defer delete(straight)
		w, h := s.target.desc.width, s.target.desc.height
		save_ppm(&s, mirrored, fmt.tprintf("mirror_%v_%v", lying, weather))
		// Only where the mirror is, a little inside of it.
		tangent := math.tan(c.fov_y / 2)
		sum, count := 0.0, 0
		for y in 0 ..< h do for x in 0 ..< w {
			ray := c.forward + c.right * ((f64(x) + 0.5) / f64(w) * 2 - 1) * tangent * f64(w) / f64(h) + c.up * (1 - (f64(y) + 0.5) / f64(h) * 2) * tangent
			along := linalg.dot(ray, normal)
			if along >= 0 do continue
			hit := c.position + ray * (linalg.dot(place - c.position, normal) / along) - place
			edge := lying ? 38.0 : 3.9
			if abs(linalg.dot(hit, linalg.cross(m.up, normal))) > edge || abs(linalg.dot(hit, m.up)) > (lying ? 38 : 1.9) do continue
			a, b := mirrored[y * w + x], straight[y * w + w - 1 - x]
			for k in 0 ..< 3 do sum += math.pow(f64(a[k]) - f64(b[k]), 2)
			count += 3
		}
		alike := 10 * math.log10(255 * 255 / max(sum / f64(max(count, 1)), 1e-9))
		for y in 0 ..< h do for x in 0 ..< w / 2 do straight[y * w + x], straight[y * w + w - 1 - x] = straight[y * w + w - 1 - x], straight[y * w + x]
		save_ppm(&s, straight, fmt.tprintf("mirror_%v_%v_truth", lying, weather))
		log.infof("lying %v, weather %v: %.1f dB over %.0f%% of the picture", lying, weather, alike, 100 * f64(count) / f64(3 * w * h))
		// The leaves of the plants are a fine checker, of which every pixel sees just one point: a hair to the side, it is another.
		testing.expectf(t, count > w * h / 2 && alike > (weather ? 16 : 28), "lying %v, weather %v: only %.1f dB", lying, weather, alike)
	}
}

// A shiny ball in a room whose walls all have another colour. For every pixel the wall that it mirrors is known.
@(test)
probes_know_the_walls_of_a_room :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	things: render.Things
	defer render.destroy_things(&things)
	s: Stage
	settings := clear_air(&things)
	settings.terrain, settings.indirect, settings.shadows = false, false, false
	if !testing.expect(t, stage_start(&s, settings, 480, 270, .Clear, hours = 10)) do return
	defer stage_end(&s)
	stage_look(&s, 0, 0)
	s.camera.position += linalg.normalize(s.camera.position) * 20
	c := s.camera
	HALF := [3]f64{4, 3, 5}
	middle := c.position + c.forward * 2 - c.right
	axes := [3][3]f64{c.right, c.up, -c.forward}
	COLORS := [6][3]f32{{0.9, 0.05, 0.05}, {0.05, 0.9, 0.05}, {0.05, 0.05, 0.9}, {0.9, 0.9, 0.05}, {0.9, 0.05, 0.9}, {0.05, 0.9, 0.9}}
	for i in 0 ..< 6 {
		size := [3]f32{8.2, 6.2, 10.2}
		size[i / 2] = 0.1
		wall := render.make_body(render.add_box(&things, size), middle + axes[i / 2] * (HALF[i / 2] + 0.05) * (i % 2 == 0 ? 1 : -1), COLORS[i], 1)
		wall.turn = turn_to(axes.x, axes.y, axes.z)
		append(&things.bodies, wall)
	}
	place := c.position + c.forward * 2
	ball := render.make_body(render.add_ball(&things), place, 1, 0.01)
	ball.metal, ball.size, ball.no_probe = true, 0.8, true
	append(&things.bodies, ball)
	right_share :: proc(s: ^Stage, colors: [6][3]f32, axes: [3][3]f64, middle, half, place: [3]f64, name: string) -> f64 {
		stage_settle(s)
		stage_draw(s, 60)
		p := stage_picture(s)
		defer delete(p)
		save_ppm(s, p, name)
		c := s.camera
		w, h := s.target.desc.width, s.target.desc.height
		tangent := math.tan(c.fov_y / 2)
		right, all := 0, 0
		for y in 0 ..< h do for x in 0 ..< w {
			d := linalg.normalize(c.forward + c.right * ((f64(x) + 0.5) / f64(w) * 2 - 1) * tangent * f64(w) / f64(h) + c.up * (1 - (f64(y) + 0.5) / f64(h) * 2) * tangent)
			o := c.position - place
			b := linalg.dot(o, d)
			q := b * b - linalg.dot(o, o) + 0.75 * 0.75 // not the rim
			if q < 0 do continue
			q = b * b - linalg.dot(o, o) + 0.8 * 0.8
			n := (o + d * (-b - math.sqrt(q))) / 0.8
			from, r := place + n * 0.8 - middle, d - n * (2 * linalg.dot(d, n))
			best, wall := math.INF_F64, 0
			for axis, i in axes {
				a, k := linalg.dot(from, axis), linalg.dot(r, axis)
				far := k > 0 ? (half[i] - a) / k : (-half[i] - a) / k
				if far < best do best, wall = far, i * 2 + (k > 0 ? 0 : 1)
			}
			// The wall of the same hue; bright ones look paler in the picture.
			seen := [3]f64{f64(p[y * w + x].b), f64(p[y * w + x].g), f64(p[y * w + x].r)}
			seen -= min(seen.r, seen.g, seen.b)
			like, looks := -1.0, 0
			for color, i in colors {
				a := linalg.normalize([3]f64{f64(color.r), f64(color.g), f64(color.b)})
				if v := linalg.dot(a, seen) / max(linalg.length(seen), 1); v > like do like, looks = v, i
			}
			all += 1
			right += int(looks == wall)
		}
		return f64(right) / f64(max(all, 1))
	}
	// Taken off the middle, so that only the walls of the volume bring everything to its place.
	p := render.Reflection_Probe{place = middle, turn = turn_to(axes.x, axes.y, axes.z), size = HALF, eye = {-1.5, 0.8, 1}, fade = 0.1}
	without := right_share(&s, COLORS, axes, middle, HALF, place, "probe_none")
	append(&s.r.reflections.probes, p)
	with := right_share(&s, COLORS, axes, middle, HALF, place, "probe_box")
	s.r.reflections.probes[0].ball, s.r.reflections.probes[0].size = true, 200
	endless := right_share(&s, COLORS, axes, middle, HALF, place, "probe_far")
	log.infof("pixels that mirror the right wall: %.1f%% with the probe, %.1f%% without its walls, %.1f%% without a probe", 100 * with, 100 * endless, 100 * without)
	testing.expect(t, with > 0.93 && with > endless + 0.1 && without < 0.5)
	// It lets go of everything.
	testing.expect(t, held("probes of reflections") > 0)
	render.remove_probe(s.r, 0)
	stage_draw(&s, 1)
	testing.expect(t, held("probes of reflections") == 0 && held("sides") == 0, "memory is kept without any probe")
}

@(private)
held :: proc(label: string) -> (bytes: int) {
	for m in gpu.memory() do if m.label == label do bytes += int(m.bytes)
	return
}

// A probe with nothing around it only shows the sky, which the picture without it shows as well: nothing may count twice.
@(test)
empty_probes_change_nothing :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	things: render.Things
	defer render.destroy_things(&things)
	settings := clear_air(&things)
	settings.terrain, settings.indirect, settings.shadows = false, false, false
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 480, 270, .Clear)) do return
	defer stage_end(&s)
	s.camera.position += linalg.normalize(s.camera.position) * 20
	ball := render.add_ball(&things)
	for i in 0 ..< 5 {
		b := render.make_body(ball, s.camera.position + s.camera.forward * 8 + s.camera.right * (f64(i) - 2) * 2.2, 0.8, f32(i) * 0.25)
		b.metal, b.no_probe = true, true
		append(&things.bodies, b)
	}
	stage_settle(&s)
	before := stage_picture(&s)
	defer delete(before)
	append(&s.r.reflections.probes, render.Reflection_Probe{place = s.camera.position, size = 100, ball = true, fade = 1})
	stage_draw(&s, 60)
	after := stage_picture(&s)
	defer delete(after)
	testing.expect(t, s.r.reflections.probes[0].state.slot > 0)
	log.infof("%.1f dB", likeness(before, after))
	testing.expect(t, likeness(before, after) > 48)
}

// Mirrors that face each other, more of them than fit, more probes than there is memory for, and all of it changing.
@(test)
reflections_stay_within_their_means :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	things: render.Things
	defer render.destroy_things(&things)
	s: Stage
	if !testing.expect(t, stage_start(&s, plain_settings(&things), 480, 270, .Fair)) do return
	defer stage_end(&s)
	rf := &s.r.reflections
	c := s.camera
	up := linalg.normalize(c.position)
	for i in 0 ..< 6 {
		side: f64 = i % 2 == 0 ? 1 : -1
		append(&rf.mirrors, render.Mirror{place = c.position + c.forward * (4 + f64(i / 2)) - c.right * side * 3, normal = c.right * side, up = up, size = {2, 1}})
	}
	rf.look.probe_size, rf.look.probe_memory = 64, 1 // room for five and one to work in, or four in steps of powers of two
	for i in 0 ..< 12 do append(&rf.probes, render.Reflection_Probe{place = c.position + c.forward * f64(i) * 6, size = 3, fade = 1, moving = i % 3 == 0})
	stage_draw(&s, 150)
	have := 0
	for p in rf.probes do have += int(p.state.slot > 0)
	log.infof("%d of 12 probes have a picture, %.2f MB", have, f64(held("probes of reflections")) / (1024 * 1024))
	testing.expect(t, have >= 3 && have < 12 && held("probes of reflections") < 1_500_000)
	testing.expect(t, rf.probes[0].state.slot > 0, "the nearest one has none")
	used: [render.MAX_PROBES + 1]bool
	for p in rf.probes do if p.state.slot > 0 {
		testing.expect(t, !used[p.state.slot - 1], "two probes share a slot")
		used[p.state.slot - 1] = true
	}
	for i in 0 ..< 60 {
		s.camera.position += c.forward
		if i % 7 == 3 && len(rf.probes) > 2 do render.remove_probe(s.r, i % len(rf.probes))
		if i == 20 do rf.look.mirror_every = 3
		if i == 30 do rf.look.probe_size = 32
		if i == 40 do unordered_remove(&rf.mirrors, 0)
		if i == 50 do clear(&rf.mirrors)
		stage_draw(&s, 1)
	}
	testing.expect(t, held("mirrors") == 0)
}
