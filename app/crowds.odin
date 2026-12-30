package main

import "../engine/planet"
import "../engine/render"
import "core:fmt"
import "core:math"
import "core:math/linalg"

// Places full of stiff things, made from numbers alone, to load the engine in different ways. They say how it scales and
// nothing about how fast a place made by artists would be. The same numbers give the same place.

Crowd_Scene :: enum {
	None,
	Rocks,   // stones all over the mountains, from pebbles to boulders
	City,    // streets of houses that hide each other, with things standing around
	Open,    // everything can be seen: things floating over the land
	Dynamic, // stones, a tenth of which fly, and some come and go
}

// How much of the work is done in the new way, to compare.
Crowd_Steps :: enum {
	All,
	Bodies,    // one by one, as Things
	CPU,       // chosen by the CPU, drawn in the same way
	Frustum,   // the GPU leaves out what is beside the picture
	Levels,    // and chooses levels of detail
	Occlusion, // and always asks what is hidden; All asks where it pays
}

Crowds :: struct {
	scene:   Crowd_Scene,
	crowd:   render.Crowd,
	things:  render.Things, // the same as bodies, with Crowd_Steps.Bodies
	members: [dynamic]render.Member,
	descs:   [dynamic]render.Member_Desc,
	flying:  int, // the first of them move
	rng:     u64,
}

@(private = "file")
Mesh_Data :: struct {
	vertices: [dynamic]render.Thing_Vertex,
	indices:  [dynamic]u32,
}

@(private = "file")
box :: proc(m: ^Mesh_Data, low, high: [3]f32) {
	c, h := (low + high) / 2, (high - low) / 2
	for axis in 0 ..< 3 do for way in ([2]f32{-1, 1}) {
		n, a, b: [3]f32
		n[axis], a[(axis + 1) % 3], b[(axis + 2) % 3] = way, 1, 1
		first := u32(len(m.vertices))
		for k in ([4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}) do append(&m.vertices, render.Thing_Vertex{place = c + (n + a * k.x + b * k.y) * h, normal = render.pack_normal(n), uv = k * 0.5 + 0.5})
		append(&m.indices, first, first + 1, first + 2, first, first + 2, first + 3)
	}
}

@(private = "file")
level_of :: proc(m: Mesh_Data, error: f32 = 0) -> render.Crowd_Level {
	return {m.vertices[:], m.indices[:], error}
}

// A stone with about 9000 triangles, and coarser ones.
@(private = "file")
rock_levels :: proc(kind: int) -> []render.Crowd_Level {
	m: Mesh_Data
	m.vertices.allocator, m.indices.allocator = context.temp_allocator, context.temp_allocator
	AROUND, ALONG :: 96, 48
	for j in 0 ..= ALONG do for i in 0 ..= AROUND {
		a, b := f32(i % AROUND) / AROUND * 2 * math.PI, f32(j) / ALONG * math.PI
		d := [3]f32{math.sin(b) * math.cos(a), math.cos(b), math.sin(b) * math.sin(a)}
		r, wide, high := f32(1), f32(1.7), f32(0.28)
		for _ in 0 ..< 5 {
			s := d * wide + f32(kind) * 3.7
			r += high * math.sin(s.x + 1.3 * math.sin(s.y * 1.1)) * math.sin(s.y + 0.7 * math.sin(s.z * 1.3)) * math.sin(s.z + math.sin(s.x * 0.9))
			wide, high = wide * 2.1, high * 0.45
		}
		append(&m.vertices, render.Thing_Vertex{place = d * r * {1, 0.7, 0.85}, uv = {f32(i) / AROUND, f32(j) / ALONG}})
	}
	W :: AROUND + 1
	normals := make([][3]f32, len(m.vertices), context.temp_allocator)
	for j in 0 ..< ALONG do for i in 0 ..< AROUND {
		k := u32(j * W + i)
		for t in ([2][3]u32{{k, k + 1, k + W + 1}, {k, k + W + 1, k + W}}) {
			n := linalg.cross(m.vertices[t.y].place - m.vertices[t.x].place, m.vertices[t.z].place - m.vertices[t.x].place)
			if linalg.length(n) < 1e-9 do continue
			append(&m.indices, t.x, t.y, t.z)
			for v in t do normals[v] += n
		}
	}
	for j in 0 ..= ALONG {
		sum := normals[j * W] + normals[j * W + AROUND]
		normals[j * W], normals[j * W + AROUND] = sum, sum
	}
	for &v, i in m.vertices {
		n := normals[i]
		if linalg.dot(n, v.place) < 0 do n = -n
		v.normal = render.pack_normal(linalg.normalize(linalg.length(n) > 1e-9 ? n : v.place))
	}
	out := make([]render.Crowd_Level, 6, context.temp_allocator)
	out[0] = level_of(m)
	for size, i in ([5]f32{0.075, 0.14, 0.26, 0.5, 0.9}) do out[i + 1] = render.simplify(m.vertices[:], m.indices[:], size, context.temp_allocator)
	return out
}

// A house with windows and ledges, `floors` high; then without them; then a block.
@(private = "file")
house_levels :: proc(wide, deep: f32, floors: int) -> []render.Crowd_Level {
	STOREY :: 3.2
	high := f32(floors) * STOREY
	fine, plain, block: Mesh_Data
	for m in ([]^Mesh_Data{&fine, &plain, &block}) do m.vertices.allocator, m.indices.allocator = context.temp_allocator, context.temp_allocator
	for m in ([]^Mesh_Data{&fine, &plain, &block}) do box(m, {-wide / 2, -3, -deep / 2}, {wide / 2, high, deep / 2})
	for f in 0 ..< floors {
		y := f32(f) * STOREY
		for m in ([]^Mesh_Data{&fine, &plain}) do box(m, {-wide / 2 - 0.25, y + STOREY - 0.3, -deep / 2 - 0.25}, {wide / 2 + 0.25, y + STOREY - 0.1, deep / 2 + 0.25})
		for along_x in ([2]bool{true, false}) {
			length := along_x ? wide : deep
			for i in 0 ..< int(length / 2.4) do for way in ([2]f32{-1, 1}) {
				at := (f32(i) + 0.5) * length / f32(int(length / 2.4)) - length / 2
				out := (along_x ? deep : wide) / 2
				for part in 0 ..< 2 { // sill and shutter
					low, size := part == 0 ? [3]f32{at - 0.8, y + 0.8, out} : {at - 0.9, y + 0.8, out}, part == 0 ? [3]f32{1.6, 0.1, 0.18} : {0.15, 1.6, 0.12}
					a, b := low, low + size
					if way < 0 do a.z, b.z = -b.z, -a.z
					if !along_x do a, b = {a.z, a.y, a.x}, {b.z, b.y, b.x}
					box(&fine, a, b)
				}
			}
		}
	}
	out := make([]render.Crowd_Level, 3, context.temp_allocator)
	out[0], out[1], out[2] = level_of(fine), level_of(plain, 0.2), level_of(block, 0.3)
	return out
}

@(private = "file")
random :: proc(k: ^Crowds, low, high: f64) -> f64 { // splitmix64
	k.rng += 0x9e3779b97f4a7c15
	z := k.rng
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return low + (high - low) * f64((z ~ (z >> 31)) >> 11) / (1 << 53)
}

crowds_start :: proc(k: ^Crowds, scene: Crowd_Scene, count: int, camera: ^Fly_Camera, ground: ^planet.Ground, bodies: bool) {
	k.scene, k.rng = scene, 7
	k.crowd = render.make_crowd()
	c := &k.crowd
	view := camera_basis(camera)
	heading := linalg.normalize(camera.heading)
	spot :: proc(camera: ^Fly_Camera, view: render.Camera, heading: [3]f64, ground: ^planet.Ground, right, ahead, high: f64) -> (place, up: [3]f64) {
		up = linalg.normalize(camera.position + view.right * right + heading * ahead)
		return up * (ground_radius(ground, up, true) + high), up
	}
	upright :: proc(up: [3]f64, angle: f64) -> quaternion256 {
		return linalg.quaternion_angle_axis_f64(angle, up) * linalg.quaternion_between_two_vector3_f64({0, 1, 0}, up)
	}
	switch scene {
	case .None: return
	case .Rocks, .Open, .Dynamic:
		shapes: [6]int
		for &s, i in shapes do s = render.add_crowd_shape(c, rock_levels(i))
		// As dense as 100,000 of them in a circle of 1500 m; more of them reach farther.
		reach := 1500 * math.sqrt(max(f64(count), 1000) / 100_000)
		if scene == .Dynamic do k.flying = count / 10
		for i in 0 ..< count {
			r, a := reach * math.sqrt(random(k, 0, 1)), random(k, 0, 2 * math.PI)
			size := 0.15 * math.pow(20, math.pow(random(k, 0, 1), 3))
			high := scene == .Open ? random(k, 10, 90) : i < k.flying ? random(k, 3, 30) : -0.1 * size
			if scene == .Open do size = random(k, 0.4, 1.6)
			place, up := spot(camera, view, heading, ground, r * math.cos(a), r * math.sin(a), high)
			shade := f32(random(k, 0.12, 0.4))
			d := render.Member_Desc {
				shape = shapes[int(random(k, 0, 5.999))], place = place, turn = upright(up, random(k, 0, 6.28)), stretch = size * [3]f64{random(k, 0.7, 1.4), random(k, 0.7, 1.2), 1},
				color = {shade, shade * f32(random(k, 0.85, 1)), shade * f32(random(k, 0.7, 0.95))}, roughness = f32(random(k, 0.6, 0.95)),
			}
			if i < k.flying do d.flags = {.Moves}
			append(&k.descs, d)
		}
	case .City:
		kinds: [8]int
		highest: [8]f64
		blocks: [8]render.Crowd_Level
		for &s, i in kinds {
			floors := 3 + i * i * 2 / 5 + i
			levels := house_levels(14 + f32(i % 3) * 4, 12 + f32(i % 2) * 5, floors)
			s, highest[i], blocks[i] = render.add_crowd_shape(c, levels), f64(floors) * 3.2, levels[2]
		}
		crate := Mesh_Data{}
		crate.vertices.allocator, crate.indices.allocator = context.temp_allocator, context.temp_allocator
		box(&crate, {-0.5, 0, -0.5}, {0.5, 1, 0.5})
		thing := render.add_crowd_shape(c, {level_of(crate)})
		// One house for nine smaller things, in squares of 4 x 4 houses with one shape for each square from far away.
		houses := max(count / 10, 16)
		side := int(math.ceil(math.sqrt(f64(houses) / 16)))
		for sy in 0 ..< side do for sx in 0 ..< side {
			at := [2]f64{(f64(sx) - f64(side) / 2) * 130, f64(sy) * 130 + 25}
			middle, up := spot(camera, view, heading, ground, at.x + 48, at.y + 48, 0)
			frame := upright(up, 0)
			all := Mesh_Data{}
			all.vertices.allocator, all.indices.allocator = context.temp_allocator, context.temp_allocator
			group := render.add_crowd_group(c, middle, 110, 0.6)
			square := len(k.descs) // where the things of this square begin
			for i in 0 ..< 16 {
				if len(k.descs) >= count do break
				kind := int(random(k, 0, 7.999))
				place, _ := spot(camera, view, heading, ground, at.x + f64(i % 4) * 32, at.y + f64(i / 4) * 32, 0)
				shade := f32(random(k, 0.25, 0.6))
				append(&k.descs, render.Member_Desc{shape = kinds[kind], place = place, turn = frame, stretch = 1, color = {shade, shade * 0.95, shade * 0.85}, roughness = 0.8, group = group})
				offset := linalg.quaternion_mul_vector3(linalg.quaternion_inverse(frame), place - middle)
				first := u32(len(all.vertices))
				for v in blocks[kind].vertices {
					w := v
					w.place += linalg.array_cast(offset, f32)
					append(&all.vertices, w)
				}
				for n in blocks[kind].indices do append(&all.indices, first + n)
				for _ in 0 ..< 9 {
					if len(k.descs) >= count do break
					// Along the street in front of the house.
					where_, up2 := spot(camera, view, heading, ground, at.x + f64(i % 4) * 32 + random(k, -14, 14), at.y + f64(i / 4) * 32 - random(k, 10, 14), 0)
					append(&k.descs, render.Member_Desc{shape = thing, place = where_, turn = upright(up2, random(k, 0, 6.28)), stretch = {random(k, 0.4, 1.5), random(k, 0.4, 1.8), random(k, 0.4, 1.5)}, color = {f32(random(k, 0.1, 0.7)), f32(random(k, 0.1, 0.5)), f32(random(k, 0.1, 0.5))}, roughness = 0.6})
				}
			}
			if len(all.vertices) == 0 do continue
			// 80 squares at most get a shape of their own: they share a table of 512 levels.
			if len(c.lots) < 400 {
				one := render.add_crowd_shape(c, {level_of(all)})
				append(&k.descs, render.Member_Desc{shape = one, place = middle, turn = frame, stretch = 1, color = {0.42, 0.4, 0.36}, roughness = 0.8, group = group, flags = {.Stands_For_All}})
			} else do for &d in k.descs[square:] do d.group = 0
		}
	}
	if bodies {
		// The finest shape for each, as things have no levels.
		for s in 0 ..< len(c.shapes) {
			l := c.lots[c.shapes[s].first]
			vertices := ([^]render.Thing_Vertex)(c.vertices.mapped)[:c.points]
			indices := make([]u32, l.index_count, context.temp_allocator)
			copy(indices, ([^]u32)(c.indices.mapped)[l.first_index:][:l.index_count])
			low, high := max(u32), u32(0)
			for i in indices do low, high = min(low, i), max(high, i)
			for &i in indices do i -= low
			render.add_mesh(&k.things, vertices[low:][:high - low + 1], indices)
		}
		for d in k.descs {
			if .Stands_For_All in d.flags do continue
			b := render.make_body(d.shape, d.place, d.color, d.roughness)
			b.turn, b.size = d.turn, linalg.max(d.stretch) // bodies grow the same in all directions
			append(&k.things.bodies, b)
		}
		return
	}
	for d in k.descs do append(&k.members, render.add_member(c, d))
	fmt.printfln("%v: %d members, %d shapes, %d chunks", scene, c.count, len(c.shapes), len(c.chunks))
}

// One frame further, by frames and not by the clock.
crowds_step :: proc(k: ^Crowds, frame: int) {
	if k.scene != .Dynamic || len(k.members) == 0 do return
	t := f64(frame) / 60
	for i in 0 ..< k.flying {
		d := &k.descs[i]
		up := linalg.normalize(d.place)
		side := linalg.normalize(linalg.cross(up, [3]f64{0, 0, 1}))
		phase := f64(i) * 1.7
		at := d.place + (side * math.sin(t * 0.8 + phase) + linalg.cross(side, up) * math.cos(t * 0.8 + phase)) * 6
		render.move_member(&k.crowd, k.members[i], at, linalg.quaternion_angle_axis_f64(t * 1.5 + phase, side) * d.turn, d.stretch)
	}
	// A few come and go in every frame.
	for n in 0 ..< min(64, len(k.members) - k.flying) {
		i := k.flying + (frame * 64 + n) % (len(k.members) - k.flying)
		render.remove_member(&k.crowd, k.members[i])
		k.members[i] = render.add_member(&k.crowd, k.descs[i])
	}
}

crowds_look :: proc(r: ^render.Renderer, steps: Crowd_Steps, error: f64) {
	l := render.DEFAULT_CROWD_LOOK
	if error > 0 do l.error = error
	#partial switch steps {
	case .CPU:     l.way, l.hidden = .CPU, .Draw
	case .Frustum: l.error, l.smallest, l.hidden, l.shadow_error, l.side_error = 0.01, 0, .Draw, 1, 1
	case .Levels:  l.hidden = .Draw
	case .Occlusion: l.hidden = .Leave_Out
	}
	r.crowd_look = l
}

crowds_end :: proc(k: ^Crowds) {
	render.destroy_crowd(&k.crowd)
	render.destroy_things(&k.things)
	delete(k.members)
	delete(k.descs)
	k^ = {}
}
