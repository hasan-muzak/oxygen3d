package scripting_tests

import "../../engine/script"
import "../../engine/workshop"
import "../../engine/world"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:testing"
import "core:time"

// None of this needs a GPU or a window, as on a server.

@(test)
ids_are_never_used_again :: proc(t: ^testing.T) {
	w: world.World
	world.init(&w)
	defer world.destroy(&w)
	a := world.create(&w, "a")
	child := world.create(&w, "child", a)
	grandchild := world.create(&w, "grandchild", child)
	testing.expect_value(t, w.count, 3)
	testing.expect(t, !world.set_parent(&w, a, grandchild), "a thing cannot belong to itself")
	world.remove(&w, a)
	testing.expect_value(t, w.count, 0)
	for id in ([]world.Id{a, child, grandchild}) do testing.expect(t, world.get(&w, id) == nil)
	for _ in 0 ..< 3 {
		b := world.create(&w, "b")
		testing.expect(t, b != a && b != child && b != grandchild)
		testing.expect_value(t, len(world.get(&w, b).children), 0)
	}
	testing.expect(t, world.get(&w, a) == nil && world.find(&w, "a") == world.NONE && world.find(&w, "b") != world.NONE)
}

@(test)
children_go_along :: proc(t: ^testing.T) {
	w: world.World
	world.init(&w, [3]f64{0, 6_371_000, 0}, {0, 0, -1})
	defer world.destroy(&w)
	parent := world.create(&w, "parent")
	child := world.create(&w, "child", parent)
	world.set_pose(&w, parent, {{10, 0, 0}, linalg.quaternion_angle_axis_f64(math.PI / 2, {0, 1, 0}), 2})
	world.set_pose(&w, child, {{0, 0, -1}, 1, 1})
	p := world.pose_in_world(&w, child)
	testing.expectf(t, linalg.distance(p.place, [3]f64{8, 0, 0}) < 1e-9 && p.size == 2, "%v", p)
	// On the planet and back, and up leans with it.
	far := [3]f64{100_000, 20, -3000}
	testing.expect(t, linalg.distance(world.from_planet(&w, world.on_planet(&w, far)), far) < 1e-6)
	testing.expect(t, abs(world.up_at(&w, {100_000, 0, 0}).x - 0.0157) < 0.001)
}

Walker :: struct {
	using me: script.Script,
	ticks, updates, starts, stops: int,
	heard, rang: int,
	sum: f64,
}

@(private)
walker_kinds :: proc(g: ^script.Game) {
	r: script.Registry
	defer delete(r.kinds)
	script.add_kind(&r, Walker,
		start = proc(self: ^Walker, g: ^script.Game) { self.starts += 1 },
		update = proc(self: ^Walker, g: ^script.Game) { self.updates += 1 },
		tick = proc(self: ^Walker, g: ^script.Game) {
			self.ticks += 1
			self.sum += .Space in g.input.pressed ? 1 : 0
			pose := world.get(&g.world, self.entity).now
			pose.place.x += 6 * g.delta
			world.set_pose(&g.world, self.entity, pose)
		},
		message = proc(self: ^Walker, g: ^script.Game, m: script.Message) {
			if m.name != "hello" do return
			self.heard += 1
			script.send(g, m.from, "hello", self.entity) // two that answer each other for ever
		},
		timer = proc(self: ^Walker, g: ^script.Game, what: int) { self.rang += what },
		stop = proc(self: ^Walker, g: ^script.Game) { g.camera.place.x += 1 },
	)
	script.adopt(g, &r)
}

@(test)
ticks_do_not_depend_on_the_picture :: proc(t: ^testing.T) {
	places: [3]f64
	for rate, i in ([3]f64{23, 60, 144}) {
		g: script.Game
		script.init(&g)
		defer script.destroy(&g)
		walker_kinds(&g)
		id := world.create(&g.world, "walker")
		s := script.add(&g, id, Walker)
		frames := int(rate * 10)
		shown, worst := 0.0, 0.0
		for f in 0 ..< frames {
			// The space bar goes down in one picture, whether or not a tick is due in it.
			script.advance(&g, 1 / rate, {pressed = f == 7 ? {.Space} : {}})
			now := world.pose_shown(&g.world, id).place.x
			if f > 5 do worst = max(worst, abs(now - shown - 6 / rate))
			shown = now
		}
		places[i] = world.get(&g.world, id).now.place.x
		testing.expectf(t, abs(s.ticks - 600) <= 1 && s.updates == frames && s.starts == 1, "%v ticks, %v updates", s.ticks, s.updates)
		testing.expect_value(t, s.sum, 1)
		// What is drawn goes on evenly, though ticks and pictures do not come together.
		testing.expectf(t, worst < 1e-6, "steps in the picture are off by %f m", worst)
	}
	testing.expect(t, abs(places[0] - 60) < 0.11 && abs(places[1] - 60) < 0.11 && abs(places[2] - 60) < 0.11)
}

@(test)
messages_and_timers_arrive :: proc(t: ^testing.T) {
	g: script.Game
	script.init(&g)
	defer script.destroy(&g)
	walker_kinds(&g)
	a, b := world.create(&g.world, "a"), world.create(&g.world, "b")
	x, y := script.add(&g, a, Walker), script.add(&g, b, Walker)
	script.send(&g, a, "hello", b)
	script.after(&g, x, 0.5, 100)
	script.every(&g, y, 0.25, 1)
	for _ in 0 ..< 60 do script.advance(&g, world.TICK, {})
	testing.expectf(t, x.heard == 30 && y.heard == 30, "%d and %d", x.heard, y.heard)
	testing.expectf(t, x.rang == 100 && (y.rang == 3 || y.rang == 4), "%d and %d", x.rang, y.rang)
	// Removing the parent removes the child and both scripts, and their timers find nobody.
	world.set_parent(&g.world, b, a)
	script.remove(&g, a)
	script.advance(&g, world.TICK, {})
	testing.expect(t, g.camera.place.x == 2 && g.kinds[0].count == 0 && len(g.on) == 0 && g.world.count == 0)
	for _ in 0 ..< 30 do script.advance(&g, world.TICK, {})
	testing.expect_value(t, len(g.timers), 0)
	testing.expect(t, script.add(&g, a, Walker) == nil)
	c := world.create(&g.world, "c")
	script.advance(&g, 0, {})
	testing.expect_value(t, script.add(&g, c, Walker).ticks, 0)
}

@(test)
many_scripts_are_cheap :: proc(t: ^testing.T) {
	g: script.Game
	script.init(&g)
	defer script.destroy(&g)
	walker_kinds(&g)
	for _ in 0 ..< 10_000 do script.add(&g, world.create(&g.world, "w"), Walker)
	times: [200]f64
	for &x in times {
		a := time.tick_now()
		script.advance(&g, world.TICK, {})
		x = time.duration_milliseconds(time.tick_since(a))
	}
	slice.sort(times[:])
	log.infof("10,000 scripts: median %.3f ms, worst %.3f ms", times[100], times[199])
	testing.expect(t, times[100] < 3)
}

@(private)
REGISTER :: `package tried
import "../../engine/script"
import "../../engine/world"
import "core:strings"
@(export) oxygen_shape :: proc() -> script.Shape_Of_Data {{ return script.SHAPE }}
@(export) oxygen_scripts :: proc(r: ^script.Registry) {{
	r.begin = proc(g: ^script.Game) {{
		s := script.add(g, world.create(&g.world, "one"), Counter)
		s.name = "kept"
		append(&s.list, 5, 6, 7)
		script.every(g, s, 0.1)
	}}
	script.add_kind(r, Counter, tick = proc(self: ^Counter, g: ^script.Game) {{ self.count += STEP }}, timer = proc(self: ^Counter, g: ^script.Game, what: int) {{ self.rang += STEP }},
		reload = proc(self: ^Counter, g: ^script.Game) {{ self.reloads += 1 }})
}}
STEP :: %d
Counter :: struct {{
	using me: script.Script,
	%s
	reloads: int,
}}
`

// The same fields in another order, with one more, and one of another type.
@(private)
Counter_Before :: struct {
	using me: script.Script,
	count, rang: int,
	name: string,
	list: [dynamic]int,
	odd: int,
	reloads: int,
}
@(private)
Counter_After :: struct {
	using me: script.Script,
	fresh: [4]f64,
	list: [dynamic]int,
	odd: f32,
	name: string,
	rang, count: int,
	reloads: int,
}

@(test)
code_changes_while_the_game_runs :: proc(t: ^testing.T) {
	folder := fmt.tprintf("build/tried_%d", os.get_pid())
	out := fmt.tprintf("%s/out", folder)
	testing.expect(t, os.make_directory_all(out) == nil)
	defer os.remove_all(folder)
	save :: proc(folder, text: string) { _ = os.write_entire_file(fmt.tprintf("%s/tried.odin", folder), transmute([]byte)text) }
	save(folder, fmt.tprintf(REGISTER, 1, "count, rang: int,\n name: string,\n list: [dynamic]int,\n odd: int,"))

	g: script.Game
	script.init(&g)
	w: workshop.Workshop
	workshop.open(&w, folder, out)
	defer workshop.close(&w)
	defer script.destroy(&g)
	wait :: proc(t: ^testing.T, w: ^workshop.Workshop, g: ^script.Game) -> (string, bool) {
		for _ in 0 ..< 3000 {
			if told, ok := workshop.step(w, g); told != "" do return told, ok
			time.sleep(5 * time.Millisecond)
		}
		return "nothing came", false
	}
	told, ok := wait(t, &w, &g)
	if !testing.expect(t, ok, told) do return
	log.info(told)
	for _ in 0 ..< 60 do script.advance(&g, world.TICK, {})
	id := g.on[world.find(&g.world, "one")][0]
	before := (cast(^Counter_Before)script.find_script(&g, id))^
	testing.expectf(t, before.count >= 59 && before.rang >= 8 && before.reloads == 0, "%v", before)

	// A mistake: the game goes on with the old code.
	save(folder, "package tried\nthis is no code\n")
	told, ok = wait(t, &w, &g)
	testing.expect(t, !ok && len(told) > 10)
	script.advance(&g, world.TICK, {})
	testing.expect_value(t, (cast(^Counter_Before)script.find_script(&g, id)).count, before.count + 1)

	save(folder, fmt.tprintf(REGISTER, 1000, "fresh: [4]f64,\n list: [dynamic]int,\n odd: f32,\n name: string,\n rang, count: int,"))
	told, ok = wait(t, &w, &g)
	if !testing.expect(t, ok, told) do return
	log.info(told)
	script.advance(&g, world.TICK, {})
	after := cast(^Counter_After)script.find_script(&g, id)
	testing.expectf(t, after.count == before.count + 1 + 1000 && after.rang >= before.rang && after.reloads == 1, "%v", after^)
	testing.expect(t, after.name == "kept" && len(after.list) == 3 && after.list[2] == 7 && after.fresh == {} && after.entity == before.entity)
	for _ in 0 ..< 12 do script.advance(&g, world.TICK, {})
	testing.expect(t, after.rang >= before.rang + 1000, "timers go on with the new code")
	delete(after.list)
}
