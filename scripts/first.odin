package scripts

import "../engine/script"
import "../engine/world"
import "core:math"
import "core:math/linalg"

// Three small scripts to begin with. Change a number, save the file, and the game that is running takes it over.

// Turns around.
Spinner :: struct {
	using me: script.Script,
	degrees:  f64, // in a second
}

spinner_tick :: proc(self: ^Spinner, g: ^script.Game) {
	pose := world.get(&g.world, self.entity).now
	pose.turn = linalg.normalize(linalg.quaternion_angle_axis_f64(math.to_radians(self.degrees * g.delta), {0, 1, 0}) * pose.turn)
	world.set_pose(&g.world, self.entity, pose)
}

// Jumps with the space bar, and when the clock strikes.
Hopper :: struct {
	using me: script.Script,
	strength: f64, // metres per second
	speed:    f64,
	floor:    f64,
}

hopper_start :: proc(self: ^Hopper, g: ^script.Game) {
	self.floor = world.get(&g.world, self.entity).now.place.y
}

hopper_tick :: proc(self: ^Hopper, g: ^script.Game) {
	pose := world.get(&g.world, self.entity).now
	if .Space in g.input.pressed do hop(self, pose.place.y)
	self.speed -= 9.81 * g.delta
	pose.place.y += self.speed * g.delta
	if pose.place.y <= self.floor do pose.place.y, self.speed = self.floor, 0
	world.set_pose(&g.world, self.entity, pose)
}

hopper_message :: proc(self: ^Hopper, g: ^script.Game, m: script.Message) {
	if m.name == "strike" do hop(self, world.get(&g.world, self.entity).now.place.y)
}

hop :: proc(self: ^Hopper, height: f64) {
	if height <= self.floor + 0.01 do self.speed = self.strength
}

// Tells everybody every three seconds.
Clock :: struct {
	using me: script.Script,
	strikes:  int,
}

clock_start :: proc(self: ^Clock, g: ^script.Game) {
	script.every(g, self, 3)
}

clock_timer :: proc(self: ^Clock, g: ^script.Game, what: int) {
	self.strikes += 1
	script.send(g, world.NONE, "strike", self.entity, f64(self.strikes))
}
