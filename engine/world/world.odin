package world

import "core:math"
import "core:math/linalg"
import "core:strings"

// What exists in a game: things with a name, a place and a look. It knows nothing of the GPU, of windows or of scripts, so that a server
// can hold the same world as the program of a player.
//
// Places are metres from the origin of the world, y points up there, x to the right and z towards whoever looks at the start. They are
// 64-bit numbers: nothing trembles however far away it is. The planet is round, so far from the origin "up" leans; see up_at.

// Never used again for something else: whoever keeps the id of a thing that is gone finds nothing.
Id :: distinct u64

NONE :: Id(0)

TICKS_PER_SECOND :: 60
TICK :: 1.0 / f64(TICKS_PER_SECOND)

@(private)
MOST_TICKS :: 6 // at once; after a longer break the world is late instead of standing still

// What it looks like. The app makes the meshes.
Shape :: enum i32 {
	None,
	Box,
	Ball,
}


Look :: struct {
	shape:     Shape,
	metal:     b32,
	hidden:    b32,
	no_shadow: b32,
	size:      [3]f32, // of a box along its sides; a ball takes x for its diameter
	color:     [3]f32, // linear
	roughness: f32,
}

DEFAULT_LOOK :: Look{size = 1, color = 0.6, roughness = 0.6}

// Relative to the parent.
Pose :: struct {
	place: [3]f64,
	turn:  quaternion256,
	size:  f64,
}

REST :: Pose{turn = 1, size = 1}

Entity :: struct {
	name:       string, // owned
	alive:      bool,
	generation: u32,
	now:        Pose,
	before:     Pose, // when the last tick began
	moved:      u64, // the last tick that changed it
	jumped:     bool, // is somewhere else without having moved there; cleared by who draws it
	look:       Look,
	parent:     Id,
	children:   [dynamic]Id,
}

World :: struct {
	entities: [dynamic]Entity, // the first one is never used
	free:     [dynamic]u32,
	count:    int,
	tick:     u64,
	ticking:  bool,
	left:     f64, // seconds that no tick has used yet

	// Where the origin lies on the planet, planet-centred metres, and how it is turned.
	origin:   [3]f64,
	turn:     quaternion256,
}

init :: proc(w: ^World, origin: [3]f64 = {}, forward: [3]f64 = {0, 0, -1}) {
	w^ = {origin = origin, turn = 1}
	if origin != {} {
		up := linalg.normalize(origin)
		ahead := linalg.normalize(forward - up * linalg.dot(forward, up))
		right := linalg.cross(ahead, up)
		w.turn = linalg.quaternion_from_matrix3(matrix[3, 3]f64{right.x, up.x, -ahead.x, right.y, up.y, -ahead.y, right.z, up.z, -ahead.z})
	}
	append(&w.entities, Entity{})
}

destroy :: proc(w: ^World) {
	for &e in w.entities {
		delete(e.name)
		delete(e.children)
	}
	delete(w.entities)
	delete(w.free)
	w^ = {}
}

// ---------------------------------------------------------------- things

create :: proc(w: ^World, name: string, parent := NONE) -> Id {
	number: u32
	if len(w.free) > 0 do number = pop(&w.free)
	else {
		number = u32(len(w.entities))
		append(&w.entities, Entity{})
	}
	e := &w.entities[number]
	children := e.children
	clear(&children)
	e^ = {name = strings.clone(name), alive = true, generation = e.generation + 1, now = REST, before = REST, look = DEFAULT_LOOK, children = children, jumped = true}
	w.count += 1
	id := Id(u64(e.generation) << 32 | u64(number))
	if parent != NONE do set_parent(w, id, parent)
	return id
}

// Nothing when it is gone.
get :: proc(w: ^World, id: Id) -> ^Entity {
	number := u32(id)
	if number == 0 || int(number) >= len(w.entities) do return nil
	e := &w.entities[number]
	return e.alive && e.generation == u32(u64(id) >> 32) ? e : nil
}

id_of :: proc(w: ^World, number: int) -> Id {
	e := &w.entities[number]
	return e.alive ? Id(u64(e.generation) << 32 | u64(number)) : NONE
}

// With all of its children. `gone` hears of each before it goes, the children first.
remove :: proc(w: ^World, id: Id, gone: proc(id: Id) = nil) {
	e := get(w, id)
	if e == nil do return
	for len(e.children) > 0 {
		child := e.children[len(e.children) - 1]
		remove(w, child, gone)
		e = get(w, id) // `gone` may have made something, which moves all of them
		if e == nil do return
		if len(e.children) > 0 && e.children[len(e.children) - 1] == child do pop(&e.children)
	}
	if gone != nil do gone(id)
	if e = get(w, id); e == nil do return
	leave_parent(w, id, e)
	delete(e.name)
	e.name, e.alive = "", false
	append(&w.free, u32(id))
	w.count -= 1
}

@(private)
leave_parent :: proc(w: ^World, id: Id, e: ^Entity) {
	if p := get(w, e.parent); p != nil do for c, i in p.children do if c == id {
		ordered_remove(&p.children, i)
		break
	}
	e.parent = NONE
}

// It stays where it is relative to the parent, not to the world. False when that would make a circle.
set_parent :: proc(w: ^World, id, parent: Id) -> bool {
	e := get(w, id)
	if e == nil do return false
	for up := parent; up != NONE; {
		if up == id do return false
		p := get(w, up)
		if p == nil do return false
		up = p.parent
	}
	leave_parent(w, id, e)
	if parent != NONE {
		e.parent = parent
		append(&get(w, parent).children, id)
	}
	e.jumped = true
	return true
}

rename :: proc(w: ^World, id: Id, name: string) {
	if e := get(w, id); e != nil {
		delete(e.name)
		e.name = strings.clone(name)
	}
}

// The first one with a name.
find :: proc(w: ^World, name: string) -> Id {
	for e, i in w.entities do if e.alive && e.name == name do return id_of(w, i)
	return NONE
}

// ---------------------------------------------------------------- where they are

combine :: proc(parent, child: Pose) -> Pose {
	return {
		place = parent.place + linalg.quaternion_mul_vector3(parent.turn, child.place * parent.size),
		turn = parent.turn * child.turn,
		size = parent.size * child.size,
	}
}

// What is done in a tick is shown as a movement between two ticks. What is done in a frame is shown as it is.
set_pose :: proc(w: ^World, id: Id, pose: Pose, jump := false) {
	e := get(w, id)
	if e == nil do return
	if w.ticking && !jump {
		if e.moved != w.tick do e.before = e.now
		e.now, e.moved = pose, w.tick
	} else do e.now, e.before = pose, pose
	e.jumped |= jump
}

pose_in_world :: proc(w: ^World, id: Id) -> Pose {
	e := get(w, id)
	if e == nil do return REST
	pose := e.now
	for p := get(w, e.parent); p != nil; p = get(w, p.parent) do pose = combine(p.now, pose)
	return pose
}

// Where it is to be drawn: between the last two ticks.
pose_shown :: proc(w: ^World, id: Id) -> Pose {
	between :: proc(w: ^World, e: ^Entity) -> Pose {
		if e.moved != w.tick || w.tick == 0 do return e.now
		t := clamp(w.left / TICK, 0, 1)
		return {linalg.lerp(e.before.place, e.now.place, t), linalg.quaternion_slerp(e.before.turn, e.now.turn, t), math.lerp(e.before.size, e.now.size, t)}
	}
	e := get(w, id)
	if e == nil do return REST
	pose := between(w, e)
	for p := get(w, e.parent); p != nil; p = get(w, p.parent) do pose = combine(between(w, p), pose)
	return pose
}

// Planet-centred, as the renderer has it, and back.
on_planet :: proc(w: ^World, place: [3]f64) -> [3]f64 {
	return w.origin + linalg.quaternion_mul_vector3(w.turn, place)
}

from_planet :: proc(w: ^World, place: [3]f64) -> [3]f64 {
	return linalg.quaternion_mul_vector3(conj(w.turn), place - w.origin)
}

// Away from the middle of the planet.
up_at :: proc(w: ^World, place: [3]f64) -> [3]f64 {
	if w.origin == {} do return {0, 1, 0}
	return linalg.normalize(linalg.quaternion_mul_vector3(conj(w.turn), on_planet(w, place)))
}

// ---------------------------------------------------------------- time

// How many ticks are due after so many seconds. Each has to be done between begin_tick and end_tick.
ticks_due :: proc(w: ^World, seconds: f64) -> int {
	w.left += max(seconds, 0)
	due := int(w.left / TICK + 1e-9)
	if due > MOST_TICKS {
		due = MOST_TICKS
		w.left = 0
	} else do w.left = max(w.left - f64(due) * TICK, 0)
	return due
}

begin_tick :: proc(w: ^World) {
	w.tick += 1
	w.ticking = true
}

end_tick :: proc(w: ^World) {
	w.ticking = false
}
