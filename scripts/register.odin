package scripts

import "../engine/script"
import "../engine/world"

// All kinds of scripts of this game. The engine finds these two procedures by their names.

@(export)
oxygen_shape :: proc() -> script.Shape_Of_Data { return script.SHAPE }

@(export)
oxygen_scripts :: proc(r: ^script.Registry) {
	r.begin = begin
	script.add_kind(r, Spinner, tick = spinner_tick)
	script.add_kind(r, Hopper, start = hopper_start, tick = hopper_tick, message = hopper_message)
	script.add_kind(r, Clock, start = clock_start, timer = clock_timer)
}

// Makes the world when the game begins.
begin :: proc(g: ^script.Game) {
	w := &g.world
	post := world.create(w, "post")
	place_on_ground(g, post, {0, 0, -8}, 1)
	world.get(w, post).look = {shape = .Box, size = {0.4, 2, 0.4}, color = {0.35, 0.2, 0.1}, roughness = 0.8}
	arm := world.create(w, "arm", post)
	world.set_pose(w, arm, {{0, 1.2, 0}, 1, 1})
	world.get(w, arm).look = {shape = .Box, size = {3, 0.25, 0.25}, color = {0.7, 0.15, 0.1}, roughness = 0.4}
	script.add(g, arm, Spinner).degrees = 90
	clock := world.create(w, "clock")
	script.add(g, clock, Clock)
	for i in 0 ..< 5 {
		ball := world.create(w, "ball")
		place_on_ground(g, ball, {f64(i) * 1.6 - 3.2, 0, -5}, 0.4)
		world.get(w, ball).look = {shape = .Ball, size = 0.8, color = {0.1 + 0.18 * f32(i), 0.45, 0.8 - 0.15 * f32(i)}, roughness = 0.3}
		script.add(g, ball, Hopper).strength = 3 + f64(i) * 0.6
	}
}

place_on_ground :: proc(g: ^script.Game, id: world.Id, place: [3]f64, above: f64) {
	place := place
	if height, ok := script.above_ground(g, place); ok do place.y -= height
	place.y += above
	world.set_pose(&g.world, id, {place, 1, 1}, jump = true)
}
