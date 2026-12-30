package tests

import "../engine/gpu"
import "../engine/overlay"
import "../engine/render"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:testing"

// Many stiff things whose places live on the GPU.

@(private)
crowd_box :: proc(c: ^render.Crowd, size: [3]f32 = 1) -> int {
	v: [24]render.Thing_Vertex
	n: [36]u32
	i, k := 0, 0
	for axis in 0 ..< 3 do for way in ([2]f32{-1, 1}) {
		normal, a, b: [3]f32
		normal[axis], a[(axis + 1) % 3], b[(axis + 2) % 3] = way, 1, 1
		for q in ([6]u32{0, 1, 2, 0, 2, 3}) {
			n[k] = u32(i) + q
			k += 1
		}
		for s in ([4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}) {
			v[i] = {place = (normal + a * s.x + b * s.y) * size / 2, normal = render.pack_normal(normal)}
			i += 1
		}
	}
	return render.add_crowd_shape(c, {{v[:], n[:], 0}})
}

// A ball with coarser levels.
@(private)
crowd_ball :: proc(c: ^render.Crowd) -> int {
	context.allocator = context.temp_allocator
	v := make([dynamic]render.Thing_Vertex)
	n := make([dynamic]u32)
	W, H :: 48, 24
	for j in 0 ..= H do for i in 0 ..= W {
		a, b := f32(i % W) / W * 2 * math.PI, f32(j) / H * math.PI
		d := [3]f32{math.sin(b) * math.cos(a), math.cos(b), math.sin(b) * math.sin(a)}
		append(&v, render.Thing_Vertex{place = d / 2, normal = render.pack_normal(d)})
		k := u32(j * (W + 1) + i)
		if i < W && j < H do append(&n, k, k + 1, k + W + 2, k, k + W + 2, k + W + 1)
	}
	levels := make([]render.Crowd_Level, 4)
	levels[0] = {v[:], n[:], 0}
	for size, i in ([3]f32{0.06, 0.12, 0.25}) do levels[i + 1] = render.simplify(v[:], n[:], size)
	return render.add_crowd_shape(c, levels)
}

@(private)
crowd_settings :: proc(c: ^render.Crowd) -> render.Settings {
	s := clear_air(nil)
	s.anti_aliasing, s.render_scale, s.weather, s.crowd = .Off, 1, false, c
	return s
}

@(private)
crowd_turn :: proc(q: f64, axis: [3]f64) -> quaternion256 { return linalg.quaternion_angle_axis_f64(q, linalg.normalize(axis)) }

@(private)
by_chance :: proc(low, high: f64) -> f64 { return rand.float64_range(low, high) }

// All around the camera, in all sizes, stretched and mirrored.
@(private)
crowd_scatter :: proc(c: ^render.Crowd, s: ^Stage, shapes: []int, count: int, far: f64) -> [dynamic]render.Member {
	out := make([dynamic]render.Member)
	for _ in 0 ..< count {
		way := linalg.normalize([3]f64{by_chance(-1, 1), by_chance(-1, 1), by_chance(-1, 1)} + 1e-6)
		append(&out, render.add_member(c, {
			shape = shapes[rand.int_max(len(shapes))], place = s.camera.position + way * by_chance(3, far), turn = crowd_turn(by_chance(0, 6), way + {0, 0, 0.3}),
			stretch = {by_chance(0.2, 3), by_chance(0.2, 3), by_chance(0.2, 3)} * (rand.int_max(4) == 0 ? -1 : 1), color = 0.5, roughness = 0.8,
		}))
	}
	return out
}

@(test)
members_keep_their_identity :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	c := render.make_crowd()
	defer render.destroy_crowd(&c)
	box := crowd_box(&c)
	at := [3]f64{6.4e6, 1, 2}
	a := render.add_member(&c, {shape = box, place = at, turn = 1, stretch = 1})
	b := render.add_member(&c, {shape = box, place = at + 1, turn = 1, stretch = 1})
	testing.expect(t, render.remove_member(&c, a))
	testing.expect(t, !render.remove_member(&c, a) && !render.move_member(&c, a, at, 1, 1), "a removed one still answers")
	d := render.add_member(&c, {shape = box, place = at + 2, turn = 1, stretch = 1})
	testing.expect(t, d.number == a.number && d.generation != a.generation && !render.has_member(&c, a) && render.has_member(&c, d))
	// Far away, over many cells: the same member, and the other one is where it was.
	testing.expect(t, render.move_member(&c, b, at + {0, 5000, -900}, 1, 1))
	p, ok := render.member_place(&c, b)
	testing.expectf(t, ok && linalg.length(p - at - {0, 5000, -900}) < 1e-4, "moved to %v", p - at)
	p, _ = render.member_place(&c, d)
	testing.expect(t, linalg.length(p - at - 2) < 1e-4 && c.count == 2)
}

@(test)
gpu_holds_what_the_cpu_sent :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	rand.reset(3)
	c := render.make_crowd()
	defer render.destroy_crowd(&c)
	shapes := [2]int{crowd_box(&c), crowd_ball(&c)}
	s: Stage
	if !testing.expect(t, stage_start(&s, crowd_settings(&c), 320, 180, .Clear)) do return
	defer stage_end(&s)
	members := crowd_scatter(&c, &s, shapes[:], 3000, 200)
	defer delete(members)
	for round in 0 ..< 30 {
		for _ in 0 ..< 200 {
			i := rand.int_max(len(members))
			switch rand.int_max(3) {
			case 0:
				render.remove_member(&c, members[i])
				unordered_remove(&members, i)
			case 1:
				render.move_member(&c, members[i], s.camera.position + {by_chance(-300, 300), by_chance(-300, 300), 9}, crowd_turn(1, {1, 2, 3}), 1)
			case:
				more := crowd_scatter(&c, &s, shapes[:], 2 + round, 400 + 40 * f64(round))
				append(&members, ..more[:])
				delete(more)
			}
		}
		stage_draw(&s, 1) // also while the GPU still draws the frames before
	}
	stage_draw(&s, 3)
	testing.expectf(t, c.count == len(members) && render.crowd_pending(s.r) == 0, "%d of %d, %d wait", c.count, len(members), render.crowd_pending(s.r))
	testing.expect(t, render.crowd_agrees(s.r), "the GPU holds something else")
	// Nothing moves, so nothing is sent, also when the camera moves.
	s.camera.position += s.camera.forward * 100
	stage_draw(&s, 1)
	testing.expectf(t, c.sent == 0, "%d sent for nothing", c.sent)
}

@(test)
gpu_and_cpu_choose_the_same :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	rand.reset(5)
	c := render.make_crowd()
	defer render.destroy_crowd(&c)
	shapes := [2]int{crowd_box(&c), crowd_ball(&c)}
	s: Stage
	if !testing.expect(t, stage_start(&s, crowd_settings(&c), 640, 360, .Clear)) do return
	defer stage_end(&s)
	delete(crowd_scatter(&c, &s, shapes[:], 6000, 700))
	s.r.crowd_look.hidden = .Draw
	stage_draw(&s, 2)
	total, apart := 0, 0
	for view in 0 ..< 8 {
		stage_look(&s, f64(view) * 47, f64(view % 5) * 30 - 60)
		s.camera.position += s.camera.right * 13
		s.r.crowd_look.way = .GPU
		stage_draw(&s, 1)
		a := render.crowd_list(s.r)
		s.r.crowd_look.way = .CPU
		stage_draw(&s, 1)
		b := render.crowd_list(s.r)
		defer { delete(a); delete(b) }
		// Numbers that lie on an edge may be rounded to either side; anything more is a mistake.
		i, j := 0, 0
		for i < len(a) || j < len(b) {
			total += 1
			switch {
			case i < len(a) && j < len(b) && a[i].x == b[j].x && a[i].y & 0xffff == b[j].y & 0xffff && abs(int(a[i].y >> 16) - int(b[j].y >> 16)) <= 1: i, j = i + 1, j + 1
			case j >= len(b) || (i < len(a) && (a[i].x < b[j].x || (a[i].x == b[j].x && a[i].y < b[j].y))): i, apart = i + 1, apart + 1
			case: j, apart = j + 1, apart + 1
			}
		}
	}
	testing.expectf(t, total > 2000 && apart <= total / 500, "%d of %d chosen differently", apart, total)
}

@(test)
nothing_seen_is_left_out :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	rand.reset(11)
	c := render.make_crowd()
	defer render.destroy_crowd(&c)
	wall, ball := crowd_box(&c), crowd_ball(&c)
	s: Stage
	// Sizes that are odd at every level.
	if !testing.expect(t, stage_start(&s, crowd_settings(&c), 639, 357, .Clear)) do return
	defer stage_end(&s)
	up := linalg.normalize(s.camera.position)
	delete(crowd_scatter(&c, &s, {ball}, 4000, 250))
	for _ in 0 ..< 60 {
		way := linalg.normalize([3]f64{by_chance(-1, 1), by_chance(-1, 1), by_chance(-1, 1)})
		render.add_member(&c, {shape = wall, place = s.camera.position + way * by_chance(6, 60), turn = crowd_turn(by_chance(0, 6), up), stretch = {by_chance(4, 14), by_chance(4, 14), 0.4}, color = 0.4, roughness = 0.9})
	}
	stage_settle(&s)
	home := s.camera
	depth_after_jump :: proc(s: ^Stage, home, to: render.Camera, occlusion: bool) -> (depth: []byte, drawn: int) {
		s.r.crowd_look.hidden = occlusion ? .Leave_Out : .Draw
		s.camera = home
		stage_draw(s, 3, 0)
		s.camera = to
		stage_draw(s, 1, 0)
		gpu.wait_idle()
		return gpu.fetch_texture(s.r.depth, 4), render.crowd_count(s.r).drawn
	}
	hidden := 0
	for view in 0 ..< 16 {
		// A jump: what was seen before says nothing about this view, and there is only one frame to get it right.
		s.camera = home
		stage_look(&s, f64(view) * 73, f64(view % 4) * 20 - 25)
		s.camera.position += s.camera.right * by_chance(-25, 25) + up * by_chance(0, 6)
		to := s.camera
		stage_settle(&s) // the ground has arrived
		with, n := depth_after_jump(&s, home, to, true)
		without, all := depth_after_jump(&s, home, to, false)
		defer { delete(with); delete(without) }
		hidden += all - n
		// What is hidden cannot change the depth, so it has to be the same to the last bit.
		a, b := ([^]f32)(raw_data(with))[:len(with) / 4], ([^]f32)(raw_data(without))[:len(without) / 4]
		wrong := 0
		for x, i in a do if x != b[i] do wrong += 1
		testing.expectf(t, wrong == 0, "view %d: %d pixels are missing something; %d drawn of %d", view, wrong, n, all)
	}
	testing.expectf(t, hidden > 1000, "only %d were hidden", hidden)
}

@(test)
farthest_depth_is_the_farthest :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	c := render.make_crowd()
	defer render.destroy_crowd(&c)
	ball := crowd_ball(&c)
	s: Stage
	W, H :: 333, 187
	if !testing.expect(t, stage_start(&s, crowd_settings(&c), W, H, .Clear)) do return
	defer stage_end(&s)
	// Hidden ones only: the second step draws nothing, so the depth afterwards is the one that was asked.
	render.add_member(&c, {shape = ball, place = s.camera.position + s.camera.forward * 6, turn = 1, stretch = 2, color = 0.5, roughness = 1})
	s.r.crowd_look.hidden = .Leave_Out
	stage_settle(&s)
	stage_draw(&s, 3, 0)
	gpu.wait_idle()
	read :: proc(x: gpu.Texture) -> []f32 {
		b := gpu.fetch_texture(x, 4)
		return ([^]f32)(raw_data(b))[:len(b) / 4]
	}
	d := &s.r.crowd
	below := read(s.r.depth)
	w, h := s.r.depth.desc.width, s.r.depth.desc.height
	defer delete(below)
	for level in 0 ..< d.level_count {
		x := d.levels[level]
		got := read(x)
		defer delete(got)
		lw, lh := x.desc.width, x.desc.height
		wrong := 0
		for y in 0 ..< lh do for i in 0 ..< lw {
			// Everything that this texel stands for, in full pixels.
			step := 2 << uint(level)
			x1, y1 := i == lw - 1 ? w : min(w, (i + 1) * step), y == lh - 1 ? h : min(h, (y + 1) * step)
			low := f32(1e9)
			for b in y * step ..< y1 do for a in i * step ..< x1 do low = min(low, below[b * w + a])
			if got[y * lw + i] != low do wrong += 1
		}
		testing.expectf(t, wrong == 0, "level %d (%dx%d): %d wrong", level, lw, lh, wrong)
	}
}

@(test)
a_view_without_room_gets_more :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	rand.reset(2)
	c := render.make_crowd()
	defer render.destroy_crowd(&c)
	ball := crowd_ball(&c)
	s: Stage
	if !testing.expect(t, stage_start(&s, crowd_settings(&c), 320, 180, .Clear)) do return
	defer stage_end(&s)
	delete(crowd_scatter(&c, &s, {ball}, 5000, 60))
	s.r.crowd_look.hidden, s.r.crowd.room = .Draw, 100
	stage_draw(&s, 1)
	few := render.crowd_count(s.r).drawn
	most := 0
	for _ in 0 ..< 12 {
		stage_draw(&s, 1)
		most = max(most, s.r.crowd.numbers.lost)
	}
	many := render.crowd_count(s.r).drawn
	s.r.crowd_look.way = .CPU
	stage_draw(&s, 1)
	testing.expectf(t, few <= 100 && most > 0 && s.r.crowd.numbers.lost == 0 && abs(many - render.crowd_count(s.r).drawn) <= 2, "%d, then %d, %d lost", few, many, most)
}

@(test)
shadows_come_from_beside_the_picture :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	for moves in ([2]bool{false, true}) {
		c := render.make_crowd()
		defer render.destroy_crowd(&c)
		box := crowd_box(&c)
		s: Stage
		if !testing.expect(t, stage_start(&s, crowd_settings(&c), 320, 180, .Clear)) do return
		defer stage_end(&s)
		stage_look(&s, 0, -80)
		stage_settle(&s)
		stage_draw(&s, 4, 0)
		light := stage_picture(&s)
		// Between the ground in view and the sun, above and behind the camera.
		sun := s.r.sun.direction
		roof := render.add_member(&c, {shape = box, place = s.camera.position + sun * 12, turn = 1, stretch = 12, color = 0.5, roughness = 1, flags = moves ? {.Moves} : {}})
		stage_draw(&s, 30, 0)
		dark := stage_picture(&s)
		n := render.crowd_count(s.r).drawn
		render.remove_member(&c, roof)
		stage_draw(&s, 30, 0)
		after := stage_picture(&s)
		defer { delete(light); delete(dark); delete(after) }
		testing.expectf(t, n == 0, "moves %v: it is in the picture", moves)
		testing.expectf(t, brightness(dark) < brightness(light) * 0.7, "moves %v: no shadow, %.3f and %.3f", moves, brightness(light), brightness(dark))
		testing.expectf(t, abs(brightness(after) - brightness(light)) < 0.01, "moves %v: the shadow stays, %.3f and %.3f", moves, brightness(light), brightness(after))
	}
}

@(test)
a_group_is_never_missing :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	c := render.make_crowd()
	defer render.destroy_crowd(&c)
	box := crowd_box(&c)
	s: Stage
	if !testing.expect(t, stage_start(&s, crowd_settings(&c), 640, 360, .Clear)) do return
	defer stage_end(&s)
	stage_settle(&s)
	// Eight cubes, and one of the same size for all of them.
	middle := s.camera.position + s.camera.forward * 60
	turn := linalg.quaternion_from_matrix3_f64(matrix[3, 3]f64{
		s.camera.right.x, s.camera.up.x, -s.camera.forward.x,
		s.camera.right.y, s.camera.up.y, -s.camera.forward.y,
		s.camera.right.z, s.camera.up.z, -s.camera.forward.z,
	})
	group := render.add_crowd_group(&c, middle, 4, 0.1)
	for i in 0 ..< 8 {
		k := [3]f64{f64(i & 1), f64(i >> 1 & 1), f64(i >> 2)} * 2 - 1
		render.add_member(&c, {shape = box, place = middle + s.camera.right * k.x + s.camera.up * k.y + s.camera.forward * k.z, turn = turn, stretch = 2, color = {0.8, 0.1, 0.1}, roughness = 1, group = group})
	}
	render.add_member(&c, {shape = box, place = middle, turn = turn, stretch = 4, color = {0.8, 0.1, 0.1}, roughness = 1, group = group, flags = {.Stands_For_All}})
	s.r.crowd_look.hidden = .Draw
	counts: [3]int
	first: [][4]u8
	defer delete(first)
	// From the members, over the change, to the one: the picture stays the same.
	for i in 0 ..< 12 {
		s.r.crowd_look.error = 0.1 * math.pow(1.4, f64(i))
		stage_draw(&s, 2, 0)
		n := render.crowd_count(s.r).drawn
		counts[n == 8 ? 0 : n == 1 ? 2 : 1] += 1
		p := stage_picture(&s)
		if i == 0 do first = p
		else {
			testing.expectf(t, likeness(first, p) > 45, "error %.2f, %d drawn: %.1f dB", s.r.crowd_look.error, n, likeness(first, p))
			delete(p)
		}
	}
	testing.expectf(t, counts[0] > 0 && counts[2] > 0 && counts[1] <= 3, "members, both, one: %v", counts)
}

@(test)
groups_keep_their_shadows :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	c := render.make_crowd()
	defer render.destroy_crowd(&c)
	box := crowd_box(&c)
	s: Stage
	if !testing.expect(t, stage_start(&s, crowd_settings(&c), 320, 180, .Clear)) do return
	defer stage_end(&s)
	stage_look(&s, 0, -80)
	stage_settle(&s)
	stage_draw(&s, 4, 0)
	open := stage_picture(&s)
	defer delete(open)
	// Two halves of a roof above and behind the camera, and one for both that was told to cast nothing.
	middle := s.camera.position + s.r.sun.direction * 14
	group := render.add_crowd_group(&c, middle, 14, 0.1)
	for way in ([2]f64{-1, 1}) do render.add_member(&c, {shape = box, place = middle + {0, 0, 3 * way}, turn = 1, stretch = {12, 12, 6}, color = 0.5, roughness = 1, group = group})
	render.add_member(&c, {shape = box, place = middle, turn = 1, stretch = 12, color = 0.5, roughness = 1, group = group, flags = {.Stands_For_All, .No_Shadow}})
	first := 0.0
	for error, i in ([3]f64{0.01, 3, 1000}) {
		s.r.crowd_look.error = error
		c.version += 1 // draws the kept maps again
		stage_draw(&s, 30, 0)
		dark := stage_picture(&s)
		defer delete(dark)
		if i == 0 do first = brightness(dark)
		testing.expectf(t, brightness(dark) < brightness(open) * 0.7 && abs(brightness(dark) - first) < 0.01, "error %v: %.3f in the open, %.3f with the halves, %.3f now", error, brightness(open), first, brightness(dark))
	}
}

@(test)
a_moving_crowd_leaves_no_trail :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	c := render.make_crowd()
	defer render.destroy_crowd(&c)
	ball := crowd_ball(&c)
	s: Stage
	settings := crowd_settings(&c)
	settings.anti_aliasing, settings.weather = .Temporal, true
	if !testing.expect(t, stage_start(&s, settings, 320, 180, .Clear)) do return
	defer stage_end(&s)
	stage_settle(&s)
	at := s.camera.position + s.camera.forward * 5
	m := render.add_member(&c, {shape = ball, place = at, turn = 1, stretch = 1, color = {0.9, 0.1, 0.1}, roughness = 0.9, flags = {.Moves}})
	step := s.camera.right * 0.05
	for i in 0 ..< 12 {
		render.move_member(&c, m, at + step * f64(i), 1, 1)
		stage_draw(&s, 1)
	}
	// Read what the frame wrote down as movement, in the middle of the ball.
	gpu.wait_idle()
	moved := s.r.temporal.moved
	b := gpu.fetch_texture(moved, 8)
	defer delete(b)
	now := (at + step * 11 - s.camera.position)
	x := int((linalg.dot(now, s.camera.right) / linalg.dot(now, s.camera.forward) / (math.tan(f64(0.5)) * 320.0 / 180) * 0.5 + 0.5) * 320)
	p := ([^][4]f16)(raw_data(b))[90 * 320 + x]
	want := -0.05 / 4.5 / (math.tan(f64(0.5)) * 320.0 / 180) * 0.5
	testing.expectf(t, abs(f64(p.x) - want) < abs(want) * 0.05 && p.w == 0, "%v, not %v of the picture", p, want)
}

@(test)
panel_steers_the_crowd :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	c := render.make_crowd()
	defer render.destroy_crowd(&c)
	ball := crowd_ball(&c)
	s: Stage
	if !testing.expect(t, stage_start(&s, crowd_settings(&c), 1120, 700, .Clear)) do return
	defer stage_end(&s)
	for i in 0 ..< 3 do render.add_member(&c, {shape = ball, place = s.camera.position + s.camera.forward * 8 + s.camera.right * (1 + f64(i)), turn = 1, stretch = 1, color = 0.5, roughness = 0.5})
	stage_settle(&s)
	o := new(overlay.Overlay)
	if !testing.expect(t, overlay.init(o, 1)) do return
	o.picture.visible = true
	h := Hand{&s, o}
	for _ in 0 ..< 3 do hand_frame(&h)
	testing.expect(t, click(&h, "GPU-driven rendering", 60), "no such section")
	for _ in 0 ..< 6 do hand_frame(&h)
	testing.expectf(t, s.r.crowd.numbers.drawn >= 3, "%v", s.r.crowd.numbers)
	was := s.r.crowd_look
	testing.expect(t, click(&h, "Error that may show", 300) && s.r.crowd_look.error != was.error)
	testing.expect(t, click(&h, "Hold what is seen, to look at it from elsewhere", 5) && s.r.crowd_look.frozen)
	hand_frame(&h) // a click counts from the next frame on
	// Held: turned away, the same are drawn.
	n := render.crowd_count(s.r).drawn
	testing.expectf(t, s.r.crowd.stopped != nil, "nothing is held")
	stage_look(&s, 180, 0)
	hand_frame(&h)
	testing.expectf(t, render.crowd_count(s.r).drawn == n && n >= 3, "%d, then %d", n, render.crowd_count(s.r).drawn)
	stage_look(&s, 0, 0)
	hand_frame(&h)
	testing.expect(t, click(&h, "Show levels of detail", 5) && s.r.debug == .Crowd_Levels)
}

@(test)
choosing_early_changes_nothing :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	depths: [2][8][]byte
	defer for list in depths do for d in list do delete(d)
	for early in 0 ..< 2 {
		rand.reset(21)
		c := render.make_crowd()
		defer render.destroy_crowd(&c)
		shapes := [2]int{crowd_box(&c), crowd_ball(&c)}
		s: Stage
		if !testing.expect(t, stage_start(&s, crowd_settings(&c), 480, 270, .Clear)) do return
		defer stage_end(&s)
		members := crowd_scatter(&c, &s, shapes[:], 20_000, 120)
		defer delete(members)
		s.r.crowd_look.early = early == 1
		stage_settle(&s)
		// Frames follow each other without a pause, so several are in flight; some change the crowd and most do not.
		for &out, round in depths[early] {
			for i in 0 ..< 9 {
				stage_look(&s, f64(round * 40 + i * 3), 0)
				if i == round do for k in 0 ..< 500 do render.move_member(&c, members[k * 7 + round], s.camera.position + {by_chance(-60, 60), by_chance(-60, 60), by_chance(-60, 60)}, 1, 1.5)
				stage_draw(&s, 1, 0)
			}
			gpu.wait_idle()
			out = gpu.fetch_texture(s.r.depth, 4)
		}
	}
	for round in 0 ..< len(depths[0]) {
		wrong := 0
		a, b := depths[0][round], depths[1][round]
		for x, i in a do if x != b[i] do wrong += 1
		testing.expectf(t, wrong == 0, "round %d: %d bytes of the depth differ", round, wrong)
	}
}

@(test)
hidden_things_are_left_out_where_it_pays :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	for wall in ([2]bool{true, false}) {
		rand.reset(4)
		c := render.make_crowd()
		defer render.destroy_crowd(&c)
		box, ball := crowd_box(&c), crowd_ball(&c)
		s: Stage
		if !testing.expect(t, stage_start(&s, crowd_settings(&c), 320, 180, .Clear)) do return
		defer stage_end(&s)
		for _ in 0 ..< (wall ? 60_000 : 3000) do render.add_member(&c, {shape = ball, place = s.camera.position + s.camera.forward * by_chance(20, 60) + s.camera.right * by_chance(-10, 10) + s.camera.up * by_chance(-1, 6), turn = 1, stretch = 0.3, color = 0.5, roughness = 1})
		if wall do render.add_member(&c, {shape = box, place = s.camera.position + s.camera.forward * 8, turn = 1, stretch = {4, 30, 30}, color = 0.5, roughness = 1})
		if wall do render.add_member(&c, {shape = box, place = s.camera.position + s.camera.forward * 8, turn = 1, stretch = {30, 4, 30}, color = 0.5, roughness = 1})
		stage_draw(&s, 300, 0)
		testing.expectf(t, s.r.crowd.pays == wall, "wall %v: %v, %v", wall, s.r.crowd.load, s.r.crowd.numbers)
	}
}
