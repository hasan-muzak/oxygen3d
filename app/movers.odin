package main

import "../engine/planet"
import "../engine/render"
import "core:math"
import "core:math/linalg"

// Things that move, in front of where the camera starts: to see shadows, reflections and the filters over time deal
// with every way a thing can move, and to measure what many of them cost.

BONES :: 6

Movers :: struct {
	things: render.Things,
	homes:  [dynamic][3]f64,
	poses:  [dynamic][BONES]render.Bone,
	sheet:  []render.Thing_Vertex, // gets a new shape every frame
	shape:  int,
}

movers_start :: proc(m: ^Movers, count: int, camera: ^Fly_Camera, ground: ^planet.Ground, terrain: bool) {
	t := &m.things
	meshes := [4]int{render.add_box(t, {1.2, 0.8, 0.5}), render.add_limb(t, 2.6, 0.22, BONES), render.add_sheet(t, {2.4, 1.4}, 48, 12), render.add_ball(t)}
	SIDE :: 48
	indices := make([dynamic]u32, context.temp_allocator)
	m.sheet = make([]render.Thing_Vertex, (SIDE + 1) * (SIDE + 1))
	for &v, i in m.sheet {
		v.uv = {f32(i % (SIDE + 1)), f32(i / (SIDE + 1))} / SIDE
		v.place = {v.uv.x * 2 - 1, 0, v.uv.y * 2 - 1}
	}
	for y in 0 ..< u32(SIDE) do for x in 0 ..< u32(SIDE) {
		i := y * (SIDE + 1) + x
		append(&indices, i, i + 1, i + SIDE + 2, i, i + SIDE + 2, i + SIDE + 1)
	}
	m.shape = render.add_mesh(t, m.sheet, indices[:], true)

	view := camera_basis(camera)
	level := linalg.normalize(camera.heading)
	rows := max(1, int(math.sqrt(f64(count))))
	resize(&m.poses, count) // bodies point into it, so it has its size from here on
	for i in 0 ..< count {
		kind := i % 5
		across, along := f64(i % rows) - f64(rows - 1) / 2, f64(i / rows)
		d := linalg.normalize(camera.position + level * (9 + along * 4) + view.right * across * 4)
		up := d * (ground_radius(ground, d, terrain) + 1.6)
		append(&m.homes, up)
		shade := f32(i * 7 % 11) / 11
		body := render.make_body(kind < 4 ? meshes[kind] : m.shape, up, {0.15 + 0.7 * shade, 0.45, 0.85 - 0.7 * shade}, 0.15 + 0.6 * f32(i * 5 % 7) / 7)
		body.metal = i % 3 == 0
		// Its y points up, whatever the planet does there.
		body.turn = linalg.quaternion_between_two_vector3_f64({0, 1, 0}, d)
		if kind == 2 do body.wave = {along = {3, 0.4, 0}, push = {0, 0, 0.12}, speed = 7}
		append(&t.bodies, body)
	}
}

movers_step :: proc(m: ^Movers, seconds: f64) {
	for &b, i in m.things.bodies[:len(m.homes)] {
		phase := f64(i) * 1.7
		up := linalg.normalize(m.homes[i])
		upright := linalg.quaternion_between_two_vector3_f64({0, 1, 0}, up)
		switch i % 5 {
		case 0:
			b.place = m.homes[i] + up * 0.4 * math.sin(seconds * 2 + phase)
			b.turn = linalg.quaternion_angle_axis_f64(seconds * 1.3 + phase, up) * upright
		case 1:
			b.place = m.homes[i] - up * 1.6
			angles: [BONES]f32
			for &a, k in angles do a = f32(0.3 * math.sin(seconds * 2.2 + phase + f64(k) * 0.8))
			render.bend_limb(m.poses[i][:], 2.6, angles[:])
			b.pose = m.poses[i][:]
		case 3:
			side := linalg.normalize(linalg.cross(up, [3]f64{0, 0, 1}))
			b.place = m.homes[i] + side * 1.2 * math.sin(seconds * 1.6 + phase)
			b.size = 0.6
		}
	}
	for &v in m.sheet {
		r := math.sqrt(f64(v.place.x * v.place.x + v.place.z * v.place.z))
		v.place.y = f32(0.15 * math.sin(r * 9 - seconds * 5) * math.exp(-r))
		slope := f32(0.15 * math.exp(-r) * (9 * math.cos(r * 9 - seconds * 5) - math.sin(r * 9 - seconds * 5)) / max(r, 1e-3))
		v.normal = render.pack_normal(linalg.normalize([3]f32{-slope * v.place.x, 1, -slope * v.place.z}))
	}
	render.change_mesh(&m.things, m.shape, m.sheet)
}

// Mirrors and probes to look at and to measure. The first mirror lies on the ground like a pond, the others stand.
place_reflections :: proc(r: ^render.Renderer, t: ^render.Things, mirrors, probes: int, camera: ^Fly_Camera, ground: ^planet.Ground, terrain: bool) {
	view := camera_basis(camera)
	level := linalg.normalize(camera.heading)
	spot :: proc(ground: ^planet.Ground, terrain: bool, p: [3]f64, high: f64) -> [3]f64 {
		d := linalg.normalize(p)
		return d * (ground_radius(ground, d, terrain) + high)
	}
	turned :: proc(right, up, out: [3]f64) -> quaternion256 {
		return linalg.quaternion_from_matrix3(matrix[3, 3]f64{right.x, up.x, out.x, right.y, up.y, out.y, right.z, up.z, out.z})
	}
	for i in 0 ..< mirrors {
		pond := i == 0
		half := pond ? [2]f64{6, 5} : {1.8, 1.2}
		place := spot(ground, terrain, camera.position + level * (pond ? 11 : 9) + view.right * (pond ? 0 : f64(i) * 4 - 8 + (i > 1 ? 4 : 0)), pond ? 0.5 : 1.7)
		up := linalg.normalize(place)
		normal := pond ? up : -linalg.normalize(level - up * linalg.dot(level, up))
		m := render.Mirror{place = place, normal = normal, up = pond ? linalg.normalize(level - up * linalg.dot(level, up)) : up, size = half}
		append(&r.reflections.mirrors, m)
		b := render.make_body(render.add_box(t, {f32(half.x) * 2, f32(half.y) * 2, 0.1}), place - normal * 0.05, pond ? {0.01, 0.02, 0.02} : {0.9, 0.9, 0.9}, 0.03)
		b.metal = !pond
		b.turn = turned(linalg.cross(m.up, normal), m.up, normal)
		append(&t.bodies, b)
	}
	ball := probes > 0 ? render.add_ball(t) : 0
	for i in 0 ..< probes {
		place := spot(ground, terrain, camera.position + level * (7 + f64(i / 4) * 6) + view.right * (f64(i % 4) - f64(min(probes, 4) - 1) / 2) * 3, 1.4)
		up := linalg.normalize(place)
		append(&r.reflections.probes, render.Reflection_Probe{place = place, turn = turned(view.right, up, linalg.cross(view.right, up)), size = {3, 3, 3}, fade = 1})
		b := render.make_body(ball, place, 0.95, 0.02 + 0.2 * f32(i % 4))
		b.metal, b.no_probe, b.size = true, true, 0.8
		append(&t.bodies, b)
	}
}

movers_end :: proc(m: ^Movers) {
	render.destroy_things(&m.things)
	delete(m.homes)
	delete(m.poses)
	delete(m.sheet)
	m^ = {}
}
