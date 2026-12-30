package main

import "../engine/planet"
import "../engine/render"
import "../engine/script"
import "../engine/workshop"
import "../engine/world"
import "core:fmt"
import "core:math/linalg"
import "vendor:sdl3"

// A game that is made of scripts: runs them, and shows what is in their world.

Play :: struct {
	game:     script.Game,
	workshop: workshop.Workshop,
	things:   ^render.Things, // the bodies from `first` on belong to the world
	bodies:   [dynamic]world.Id, // of each of them
	where_:   map[world.Id]int, // and back
	boxes:    map[[3]f32]int, // meshes
	ball:     int,
	ground:   ^planet.Ground,
	terrain:  bool,
	before:   script.Input,
	told:     string, // the last thing the workshop said was a problem
	on:       bool,
}

// Must not move until play_end. The origin lies on the ground below the camera.
play_start :: proc(p: ^Play, folder: string, things: ^render.Things, camera: ^Fly_Camera, ground: ^planet.Ground, terrain: bool) {
	p.things, p.ground, p.terrain, p.on = things, ground, terrain, true
	up := linalg.normalize(camera.position)
	script.init(&p.game, up * ground_radius(ground, up, terrain), camera.heading)
	p.game.services = {data = p, log = play_log, ground = play_ground}
	p.ball = render.add_ball(things)
	workshop.open(&p.workshop, folder, "build/scripts")
}

@(private = "file")
play_log :: proc(data: rawptr, level: script.Level, text: string) {
	switch level {
	case .Info:    fmt.println(text)
	case .Warning: fmt.eprintln("warning:", text)
	case .Error:   fmt.eprintln("error:", text)
	}
}

@(private = "file")
play_ground :: proc(data: rawptr, place: [3]f64) -> (height: f64, ok: bool) {
	p := cast(^Play)data
	at := world.on_planet(&p.game.world, place)
	return linalg.length(at) - ground_radius(p.ground, linalg.normalize(at), p.terrain), true
}

// `input` is empty while the player types or uses a panel.
play_step :: proc(p: ^Play, seconds: f64, input: script.Input, camera: ^Fly_Camera) {
	if !p.on do return
	told, ok := workshop.step(&p.workshop, &p.game)
	if told != "" {
		if ok do fmt.println(told)
		else do fmt.eprintfln("The scripts are not changed, because of a mistake:\n%s", told)
	}
	g := &p.game
	if len(p.workshop.loaded) == 0 do return
	view := camera_basis(camera)
	if !g.camera.taken {
		g.camera.place = world.from_planet(&g.world, view.position)
		on_planet := linalg.quaternion_from_matrix3(matrix[3, 3]f64{
			view.right.x, view.up.x, -view.forward.x,
			view.right.y, view.up.y, -view.forward.y,
			view.right.z, view.up.z, -view.forward.z,
		})
		g.camera.turn = conj(g.world.turn) * on_planet
	}
	input := input
	input.pressed, input.released = input.down - p.before.down, p.before.down - input.down
	p.before = input
	script.advance(g, seconds, input)
	if g.camera.taken {
		camera.position = world.on_planet(&g.world, g.camera.place)
		ahead := linalg.quaternion_mul_vector3(g.world.turn * g.camera.turn, [3]f64{0, 0, -1})
		up := linalg.normalize(camera.position)
		camera.pitch = linalg.asin(clamp(linalg.dot(ahead, up), -1, 1))
		if level := ahead - up * linalg.dot(ahead, up); linalg.length(level) > 1e-6 do camera.heading = linalg.normalize(level)
	}
	play_show(p)
}

// Bodies follow what is in the world.
@(private = "file")
play_show :: proc(p: ^Play) {
	w := &p.game.world
	for id, i in p.bodies do if e := world.get(w, id); e == nil || e.look.shape == .None {
		// The last one takes its place; the lists of both sides stay in step.
		delete_key(&p.where_, id)
		last := len(p.bodies) - 1
		render.remove_body(p.things, i)
		p.bodies[i] = p.bodies[last]
		pop(&p.bodies)
		if i < last do p.where_[p.bodies[i]] = i
		play_show(p)
		return
	}
	for number in 1 ..< len(w.entities) {
		id := world.id_of(w, number)
		if id == world.NONE do continue
		e := &w.entities[number]
		if e.look.shape == .None do continue
		at, there := p.where_[id]
		if !there {
			at = len(p.bodies)
			p.where_[id] = at
			append(&p.bodies, id)
			append(&p.things.bodies, render.make_body(p.ball, {}))
		}
		pose := world.pose_shown(w, id)
		b := &p.things.bodies[at]
		b.mesh, b.size = p.ball, pose.size * f64(e.look.size.x) / 2
		if e.look.shape == .Box {
			mesh, known := p.boxes[e.look.size]
			if !known {
				mesh = render.add_box(p.things, e.look.size)
				p.boxes[e.look.size] = mesh
			}
			b.mesh, b.size = mesh, pose.size
		}
		b.place = world.on_planet(w, pose.place)
		b.turn = w.turn * pose.turn
		b.color, b.roughness, b.metal = e.look.color, e.look.roughness, bool(e.look.metal)
		b.hidden, b.no_shadow = bool(e.look.hidden), bool(e.look.no_shadow)
		b.jumped |= e.jumped
		e.jumped = false
	}
}

// After the renderer. The things belong to whoever gave them.
play_end :: proc(p: ^Play) {
	if !p.on do return
	script.destroy(&p.game)
	workshop.close(&p.workshop)
	delete(p.bodies)
	delete(p.where_)
	delete(p.boxes)
	p^ = {}
}

// What is held down now.
play_input :: proc(keys: [^]bool, mouse, wheel: [2]f64) -> (input: script.Input) {
	codes := [script.Key]sdl3.Scancode {
		.W = .W, .A = .A, .S = .S, .D = .D, .Q = .Q, .E = .E, .R = .R, .F = .F, .C = .C, .X = .X, .Z = .Z, .V = .V,
		.Up = .UP, .Down = .DOWN, .Left = .LEFT, .Right = .RIGHT,
		.Space = .SPACE, .Shift = .LSHIFT, .Control = .LCTRL, .Enter = .RETURN, .Tab = .TAB,
		.One = ._1, .Two = ._2, .Three = ._3, .Four = ._4, .Five = ._5,
		.Mouse_Left = .UNKNOWN, .Mouse_Right = .UNKNOWN, .Mouse_Middle = .UNKNOWN,
	}
	for code, key in codes do if code != .UNKNOWN && keys[code] do input.down += {key}
	buttons := sdl3.GetMouseState(nil, nil)
	if .LEFT in buttons do input.down += {.Mouse_Left}
	if .RIGHT in buttons do input.down += {.Mouse_Right}
	if .MIDDLE in buttons do input.down += {.Mouse_Middle}
	input.mouse, input.wheel = mouse, wheel.y
	return
}
