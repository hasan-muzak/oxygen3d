package tests

import "../engine/environment"
import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"

// Things that move by themselves. The first test knows for every pixel which point of the thing it shows, works out
// where that point was in the last frame, and compares it with what the renderer wrote down.

@(private)
Way_To_Move :: enum {
	Stiff,     // moves and turns as a whole
	Bones,     // stands still, its bones move
	Wave,      // a wave runs through it
	New_Shape, // gets new vertices every frame
	Material,  // the same wave, made by its material
}

@(private)
LIMB :: 3.0

// The thing at a time, and where a point of it that is at `p` in its own space now was at another time.
@(private)
Actor :: struct {
	things: render.Things,
	way:    Way_To_Move,
	home:   [3]f64,
	pose:   [3]render.Bone,
	sheet:  []render.Thing_Vertex,
	materials: render.Materials,
}

@(private)
actor_start :: proc(a: ^Actor, way: Way_To_Move, home: [3]f64) {
	a.way, a.home = way, home
	mesh: int
	switch way {
	case .Stiff: mesh = render.add_box(&a.things, {2, 1, 0.6})
	case .Bones: mesh = render.add_limb(&a.things, LIMB, 0.4, 3)
	case .Wave, .Material: mesh = render.add_sheet(&a.things, {4, 2}, 80, 4)
	case .New_Shape:
		sheet: [dynamic]render.Thing_Vertex
		indices: [dynamic]u32
		defer delete(indices)
		for y in 0 ..= 4 do for x in 0 ..= 80 do append(&sheet, render.Thing_Vertex{place = {f32(x) / 20 - 2, f32(y) / 2 - 1, 0}, normal = render.pack_normal({0, 0, 1})})
		for y in 0 ..< u32(4) do for x in 0 ..< u32(80) {
			i := y * 81 + x
			append(&indices, i, i + 1, i + 82, i, i + 82, i + 81)
		}
		a.sheet = sheet[:]
		mesh = render.add_mesh(&a.things, a.sheet, indices[:], true)
	}
	append(&a.things.bodies, render.make_body(mesh, home, {0.8, 0.3, 0.1}))
	if way == .Material do a.things.bodies[0].material, _ = render.use_material(&a.materials, "wave")
}

// 0.3 sin(2 x - 3 t) along z, as WAVE.
@(private = "file")
WAVING :: `{version: 1, nodes: [
	{name: "place", kind: "Object_Place"}, {name: "x", kind: "Split", in: {A: "place.Out"}}, {name: "time", kind: "Time"},
	{name: "a", kind: "Multiply", in: {A: "x.X", B: 2}}, {name: "b", kind: "Multiply", in: {A: "time.Out", B: 3}},
	{name: "c", kind: "Subtract", in: {A: "a.Out", B: "b.Out"}}, {name: "d", kind: "Sine", in: {A: "c.Out"}},
	{name: "e", kind: "Multiply", in: {A: "d.Out", B: 0.3}}, {name: "f", kind: "Join", in: {X: 0, Y: 0, Z: "e.Out"}},
	{name: "out", kind: "Output", in: {Base_Color: [0.8, 0.3, 0.1], World_Offset: "f.XYZ"}},
]}`

@(private)
actor_end :: proc(a: ^Actor) {
	render.destroy_things(&a.things)
	render.close_materials(&a.materials)
	delete(a.sheet)
	a^ = {}
}

@(private)
WAVE :: render.Wave{along = {2, 0, 0}, push = {0, 0, 0.3}, speed = 3}

@(private)
stiff_place :: proc(home: [3]f64, t: f64) -> (place: [3]f64, turn: quaternion256) {
	side := linalg.normalize(linalg.cross(home, [3]f64{0, 0, 1}))
	return home + side * math.sin(t * 2) + linalg.normalize(home) * 0.5 * math.sin(t * 3), linalg.quaternion_angle_axis_f64(t * 1.5, linalg.normalize([3]f64{1, 2, 0.5}))
}

@(private)
actor_at :: proc(a: ^Actor, t: f64) {
	b := &a.things.bodies[0]
	switch a.way {
	case .Stiff: b.place, b.turn = stiff_place(a.home, t)
	case .Bones:
		render.bend_limb(a.pose[:], LIMB, {f32(math.sin(t * 2)), 0, 0})
		b.pose = a.pose[:]
	case .Wave: b.wave = WAVE
	case .Material:
	case .New_Shape:
		for &v in a.sheet do v.place.z = f32(0.3 * math.sin(2 * f64(v.place.x) - 3 * t))
		render.change_mesh(&a.things, 0, a.sheet)
	}
}

// From a point of the world now to where it was at `before`.
@(private)
actor_past :: proc(a: ^Actor, p: [3]f64, now, before: f64) -> [3]f64 {
	b := &a.things.bodies[0]
	place, turn := b.place, b.turn
	local := linalg.quaternion_mul_vector3(linalg.quaternion_inverse(turn), p - place)
	switch a.way {
	case .Stiff: place, turn = stiff_place(a.home, before)
	case .Bones:
		s, c := math.sincos(math.sin(before * 2) - math.sin(now * 2))
		local = {c * local.x - s * local.y, s * local.x + c * local.y, local.z}
	case .Wave, .New_Shape, .Material: local.z = 0.3 * math.sin(2 * local.x - 3 * before)
	}
	return place + linalg.quaternion_mul_vector3(turn, local)
}

@(private)
half_to_f64 :: proc(b: []byte) -> f64 { return f64((^f16)(raw_data(b))^) }

@(private)
plain_settings :: proc(things: ^render.Things) -> render.Settings {
	s := render.DEFAULT_SETTINGS
	s.quality, s.things = .Low, things
	return s
}

@(test)
every_way_to_move_is_written_down :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	for way in Way_To_Move {
		s: Stage
		a: Actor
		settings := plain_settings(&a.things)
		folder := fmt.tprintf("build/test_waving_%d", os.get_pid())
		defer os.remove_all(folder)
		if way == .Material {
			testing.expect(t, os.make_directory_all(folder) == nil)
			testing.expect(t, os.write_entire_file(fmt.tprintf("%s/wave.json", folder), transmute([]byte)string(WAVING)) == nil)
			problem := render.open_materials(&a.materials, folder)
			testing.expectf(t, problem == "", "%s", problem)
			settings.materials = &a.materials
		}
		if !testing.expect(t, stage_start(&s, settings, 640, 360, .Clear)) do return
		defer stage_end(&s)
		stage_look(&s, 30, 10)
		actor_start(&a, way, s.camera.position + s.camera.forward * 6)
		defer actor_end(&a)
		stage_settle(&s)
		for i := 0; way == .Material && i < 2000 && (i < 8 || render.materials_pending(&a.materials) > 0); i += 1 do stage_draw(&s, 1, 0)
		for g in a.materials.groups do testing.expectf(t, g.problem == "", "%s", g.problem)
		STEP :: 1.0 / 60
		start := s.r.seconds
		eye: [3]f64
		for i in 0 ..< 5 {
			eye = s.camera.position
			// The camera moves and turns as well.
			stage_look(&s, 30 + 0.3 * f64(i), 10)
			s.camera.position += s.camera.right * 0.05
			actor_at(&a, start + f64(i + 1) * STEP)
			stage_draw(&s, 1, STEP)
		}
		gpu.wait_idle()
		moved := gpu.fetch_texture(s.r.temporal.moved, 8)
		motion := gpu.fetch_texture(s.r.temporal.motion, 4)
		doubt := gpu.fetch_texture(s.r.temporal.doubt, 1)
		depth := gpu.fetch_texture(s.r.depth, 4)
		defer { delete(moved); delete(motion); delete(doubt); delete(depth) }
		w, h := s.r.scene.desc.width, s.r.scene.desc.height
		c := s.camera
		ty := math.tan(c.fov_y / 2)
		tx := ty * f64(w) / f64(h)
		now, before := start + 5 * STEP, start + 4 * STEP
		last := c
		{
			probe := s
			stage_look(&probe, 30 + 0.3 * 3, 10)
			last = probe.camera
			last.position = eye
		}
		// The camera of the last frame looked the way it was turned then, from where it was then.
		back := render_view(last, tx, ty)
		shift := [2]f64{f64(s.r.shift.x), f64(s.r.shift.y)}
		pixels, worst, sum, moving, doubted := 0, 0.0, 0.0, 0.0, 0
		for y in 0 ..< h do for x in 0 ..< w {
			i := y * w + x
			if half_to_f64(moved[i * 8 + 4:]) <= 0 do continue
			z := f64((^f32)(raw_data(depth[i * 4:]))^)
			u, v := (f64(x) + 0.5 - shift.x) / f64(w), (f64(y) + 0.5 - shift.y) / f64(h)
			ray := c.forward + c.right * (tx * (u * 2 - 1)) + c.up * (ty * (1 - v * 2))
			p := c.position + ray * (render.NEAR / z)
			at := back_project(back, actor_past(&a, p, now, before))
			want := at - {u, v}
			got := [2]f64{half_to_f64(motion[i * 4:]), half_to_f64(motion[i * 4 + 2:])}
			off := linalg.length((got - want) * {f64(w), f64(h)})
			worst = max(worst, off)
			sum += off
			moving = max(moving, linalg.length(want * {f64(w), f64(h)}))
			pixels += 1
			if doubt[i] > 0 do doubted += 1
		}
		mean := sum / f64(max(pixels, 1))
		log.infof("%v: %d pixels, up to %.2f pixels of movement, off by %.4f on average and %.3f at worst, %.1f%% in doubt", way, pixels, moving, mean, worst, 100 * f64(doubted) / f64(max(pixels, 1)))
		testing.expectf(t, pixels > 1500 && moving > 0.5, "%v: too little to see", way)
		testing.expectf(t, mean < 0.02 && worst < 0.25, "%v: off by %.4f pixels on average, %.3f at worst", way, mean, worst)
		testing.expectf(t, f64(doubted) < 0.12 * f64(pixels), "%v: %d of %d pixels in doubt", way, doubted, pixels)
	}
}

@(private)
Back_View :: struct {
	c:      render.Camera,
	tx, ty: f64,
}

@(private)
render_view :: proc(c: render.Camera, tx, ty: f64) -> Back_View { return {c, tx, ty} }

@(private)
back_project :: proc(b: Back_View, p: [3]f64) -> [2]f64 {
	d := p - b.c.position
	z := linalg.dot(d, b.c.forward)
	return {0.5 + 0.5 * linalg.dot(d, b.c.right) / (z * b.tx), 0.5 - 0.5 * linalg.dot(d, b.c.up) / (z * b.ty)}
}

// A thing that appears or jumps leaves nothing behind and does not come out of a smear.
@(test)
jumps_leave_no_ghosts :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	things: render.Things
	s: Stage
	settings := plain_settings(&things)
	if !testing.expect(t, stage_start(&s, settings, 640, 360, .Clear)) do return
	defer stage_end(&s)
	ball := render.add_ball(&things)
	stage_settle(&s)
	ways := make([dynamic]string)
	defer delete(ways)
	append(&ways, "")
	for u in gpu.upscalers() do if u.kind == .Temporal do append(&ways, u.name)
	for way in ways {
		testing.expect(t, render.set_sharpness(s.r, .Temporal, way, 0.67))
		left, right := s.camera.position + s.camera.forward * 8 - s.camera.right * 2, s.camera.position + s.camera.forward * 8 + s.camera.right * 2
		clear(&things.bodies)
		append(&things.bodies, render.make_body(ball, left, {0.9, 0.1, 0.1}))
		stage_draw(&s, 40, 0)
		for said in ([2]bool{true, false}) { // the app says so, or the renderer only sees a long way in one frame
			things.bodies[0].place = said ? right : left
			things.bodies[0].jumped = said
			if !said do things.bodies[0].past.place += s.camera.forward * 500 // as if it came from far away
			stage_draw(&s, 3, 0)
			soon := stage_picture(&s)
			defer delete(soon)
			stage_draw(&s, 60, 0)
			later := stage_picture(&s)
			defer delete(later)
			alike := likeness(soon, later)
			log.infof("%s said %v: %.1f dB after three frames", way, said, alike)
			testing.expectf(t, alike > 30, "%s said %v: only %.1f dB after three frames", way, said, alike)
		}
	}
	defer render.destroy_things(&things)
}

// Films things that move in every way in front of the ground, and compares the last frame with the same instant
// with sixteen samples for every pixel.
@(test)
moving_things_stay_sharp :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	ways := make([dynamic]string)
	defer delete(ways)
	append(&ways, "")
	for u in gpu.upscalers() do if u.kind == .Temporal do append(&ways, u.name)
	for name in ways {
		s, fine: Stage
		things: render.Things
		defer render.destroy_things(&things)
		settings := plain_settings(&things)
		settings.shadows, settings.quality = false, .Medium
		settings.upscaler = name
		if !testing.expect(t, stage_start(&s, settings, 640, 360, .Clear)) do return
		defer stage_end(&s)
		stage_look(&s, 30, 0)
		sharp := settings
		sharp.anti_aliasing, sharp.upscaler, sharp.render_scale = .Off, "", 1
		if !testing.expect(t, stage_start(&fine, sharp, 640 * 4, 360 * 4, .Clear)) do return
		defer stage_end(&fine)
		box, limb, sheet := render.add_box(&things, {1.4, 1, 0.6}), render.add_limb(&things, LIMB, 0.25, 3), render.add_sheet(&things, {3, 1.6}, 60, 30)
		c := s.camera
		home := [3][3]f64{c.position + c.forward * 9 - c.right * 4, c.position + c.forward * 9 - c.up * 1.5, c.position + c.forward * 9 + c.right * 4}
		for m, i in ([3]int{box, limb, sheet}) do append(&things.bodies, render.make_body(m, home[i], {0.8, 0.3, 0.1}))
		things.bodies[2].wave = WAVE
		stage_settle(&s)
		pose: [3]render.Bone
		start := s.r.seconds
		for i in 1 ..= 40 {
			now := start + f64(i) / 60
			things.bodies[0].place, things.bodies[0].turn = stiff_place(home[0], now)
			render.bend_limb(pose[:], LIMB, {f32(0.5 * math.sin(now * 3)), f32(0.7 * math.sin(now * 4)), f32(0.7 * math.sin(now * 5))})
			things.bodies[1].pose = pose[:]
			stage_draw(&s, 1)
		}
		film := stage_picture(&s)
		defer delete(film)
		truth := stage_truth(&s, &fine)
		defer delete(truth)
		save_ppm(&s, film, fmt.tprintf("things_%s", name))
		save_ppm(&s, truth, "things_truth")
		alike := likeness(film, truth)
		log.infof("%s: %.1f dB", name == "" ? "own filter" : name, alike)
		testing.expectf(t, alike > 30, "%s: only %.1f dB", name, alike)
	}
}

// The shadow follows a thing at once, and the maps of the ground are not drawn again for it.
@(test)
moving_things_cast_shadows :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	things: render.Things
	defer render.destroy_things(&things)
	s: Stage
	settings := plain_settings(&things)
	settings.weather = false
	if !testing.expect(t, stage_start(&s, settings, 640, 360, .Clear, hours = 12)) do return
	defer stage_end(&s)
	stage_look(&s, 0, -50)
	up := linalg.normalize(s.camera.position)
	ground := render.make_ground(settings)
	level :: proc(ground: $G, p: [3]f64) -> [3]f64 {
		d := linalg.normalize(p)
		return d * (render.EARTH_RADIUS + render.surface_height(ground, d) + 1.2)
	}
	left, right := level(&ground, s.camera.position + s.camera.forward * 4 - s.camera.right * 2), level(&ground, s.camera.position + s.camera.forward * 4 + s.camera.right * 2)
	append(&things.bodies, render.make_body(render.add_ball(&things), left))
	things.bodies[0].size = 0.5
	stage_settle(&s)
	dark :: proc(s: ^Stage, p: [3]f64) -> f64 {
		gpu.wait_idle()
		seen := gpu.fetch_texture(s.r.lighting.sun_visible, 1)
		defer delete(seen)
		w, h := s.r.scene.desc.width, s.r.scene.desc.height
		ty := math.tan(s.camera.fov_y / 2)
		at := back_project(render_view(s.camera, ty * f64(w) / f64(h), ty), p)
		return 1 - f64(seen[int(at.y * f64(h)) * w + int(at.x * f64(w))]) / 255
	}
	fall := s.r.sun.direction * (1.2 / linalg.dot(s.r.sun.direction, up))
	under_left, under_right := left - fall, right - fall
	before := [2]f64{dark(&s, under_left), dark(&s, under_right)}
	things.bodies[0].place = right
	stage_draw(&s, 1)
	after := [2]f64{dark(&s, under_left), dark(&s, under_right)}
	log.infof("dark below the ball and beside it: %.2f %.2f, and after a jump to the other side %.2f %.2f", before.x, before.y, after.x, after.y)
	testing.expect(t, before.x > 0.9 && before.y < 0.1 && after.x < 0.1 && after.y > 0.9)
}

// The sun moves in every frame, by next to nothing. Edges of shadows under a camera that stands still must not notice.
@(test)
shadows_of_things_stand_still :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	W, H :: 640, 360
	things: render.Things
	defer render.destroy_things(&things)
	s: Stage
	settings := plain_settings(&things)
	settings.weather = false
	if !testing.expect(t, stage_start(&s, settings, W, H, .Clear, hours = 10)) do return
	defer stage_end(&s)
	stage_look(&s, 0, -60)
	up := linalg.normalize(s.camera.position)
	under := s.camera.position + s.camera.forward * (4 / -linalg.dot(s.camera.forward, up))
	append(&things.bodies, render.make_body(render.add_ball(&things), under + s.r.sun.direction * 3))
	things.bodies[0].size = 1
	stage_settle(&s)
	things.bodies[0].place = under + s.r.sun.direction * 3 // the sun is known now
	restless: [2]f64
	for &most, i in restless {
		s.r.env.clock.speed = f64(i)
		stage_draw(&s, 40)
		before := stage_picture(&s)
		for _ in 0 ..< 45 {
			environment.advance(&s.r.env.clock, 1.0 / 60)
			stage_draw(&s, 1)
			now := stage_picture(&s)
			sum := 0
			for p, k in now do sum += abs(int(p.g) - int(before[k].g))
			most = max(most, f64(sum) / (W * H))
			delete(before)
			before = now
		}
		delete(before)
	}
	log.infof("the largest change from one picture to the next: %.4f with a standing sun, %.4f with a moving one", restless[0], restless[1])
	testing.expect(t, restless[1] < restless[0] * 1.3 + 0.002)

	// Later maps continue the texels of the one before, however the sun has turned.
	sun := s.r.sun.direction
	c := render.place_cascade(s.camera.position, sun, 60)
	for _ in 0 ..< 20 {
		sun = linalg.normalize(sun + s.camera.right * 0.0008)
		n := render.place_cascade(s.camera.position, sun, 60, c.center)
		texel := 2 * n.radius / 2048
		for axis in ([?][3]f64{n.right, n.up}) {
			texels := linalg.dot(n.center - c.center, axis) / texel
			testing.expectf(t, abs(texels - math.round(texels)) < 1e-3, "the map moved by %v texels", texels)
		}
		c = n
	}
}
