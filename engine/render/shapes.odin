package render

import "core:math"
import "core:math/linalg"

// Simple meshes for things: made from formulas, so nothing has to be loaded.

@(private)
Shape :: struct {
	vertices: [dynamic]Thing_Vertex,
	indices:  [dynamic]u32,
}

@(private)
grid_shape :: proc(s: ^Shape, across, along: int, point: proc(u, v: f32, data: rawptr) -> [3]f32, normal: proc(u, v: f32, data: rawptr) -> [3]f32, data: rawptr) {
	first := u32(len(s.vertices))
	for j in 0 ..= along do for i in 0 ..= across {
		u, v := f32(i) / f32(across), f32(j) / f32(along)
		append(&s.vertices, Thing_Vertex{place = point(u, v, data), normal = pack_normal(normal(u, v, data)), uv = {u, v}})
	}
	w := u32(across + 1)
	for j in 0 ..< u32(along) do for i in 0 ..< u32(across) {
		a := first + j * w + i
		append(&s.indices, a, a + 1, a + w + 1, a, a + w + 1, a + w)
	}
}

@(private)
finish_shape :: proc(t: ^Things, s: ^Shape, changing := false) -> int {
	defer delete(s.vertices)
	defer delete(s.indices)
	return add_mesh(t, s.vertices[:], s.indices[:], changing)
}

// A ball with the radius 1.
add_ball :: proc(t: ^Things, around := 48) -> int {
	s: Shape
	at :: proc(u, v: f32, _: rawptr) -> [3]f32 {
		a, b := u * 2 * math.PI, v * math.PI
		return {math.sin(b) * math.cos(a), math.cos(b), math.sin(b) * math.sin(a)}
	}
	grid_shape(&s, around, around / 2, at, at, nil)
	return finish_shape(t, &s)
}

// A box of a size, with its middle at the origin.
add_box :: proc(t: ^Things, size: [3]f32) -> int {
	s: Shape
	Side :: struct { n, a, b, half: [3]f32 }
	for axis in 0 ..< 3 do for way in ([2]f32{-1, 1}) {
		side: Side
		side.half = size / 2
		side.n[axis] = way
		side.a[(axis + 1) % 3], side.b[(axis + 2) % 3] = 1, 1
		grid_shape(&s, 1, 1, proc(u, v: f32, data: rawptr) -> [3]f32 {
			k := (^Side)(data)
			return (k.n + k.a * (u * 2 - 1) + k.b * (v * 2 - 1)) * k.half
		}, proc(_, _: f32, data: rawptr) -> [3]f32 { return (^Side)(data).n }, &side)
	}
	return finish_shape(t, &s)
}

// A flat sheet in x and y, facing z, fine enough for waves.
add_sheet :: proc(t: ^Things, size: [2]f32, across, along: int) -> int {
	s: Shape
	size := size
	grid_shape(&s, across, along, proc(u, v: f32, data: rawptr) -> [3]f32 {
		k := (^[2]f32)(data)^
		return {(u - 0.5) * k.x, (v - 0.5) * k.y, 0}
	}, proc(_, _: f32, _: rawptr) -> [3]f32 { return {0, 0, 1} }, &size)
	return finish_shape(t, &s)
}

// A limb along y from the origin, with a bone at every joint: number i begins at height i * length / bones. Near a
// joint, both bones count.
add_limb :: proc(t: ^Things, length, radius: f32, bones: int) -> int {
	s: Shape
	k := [2]f32{length, radius}
	grid_shape(&s, 20, bones * 8, proc(u, v: f32, data: rawptr) -> [3]f32 {
		k := (^[2]f32)(data)^
		a := u * 2 * math.PI
		// Rounded ends, so it is closed.
		r := k.y * math.sqrt(max(1 - math.pow(abs(v * 2 - 1), 12), 0))
		return {math.cos(a) * r, v * k.x, math.sin(a) * r}
	}, proc(u, v: f32, _: rawptr) -> [3]f32 {
		a := u * 2 * math.PI
		return {math.cos(a), v < 0.01 ? -4 : v > 0.99 ? 4 : 0, math.sin(a)}
	}, &k)
	for &v in s.vertices {
		at := clamp(v.place.y / length * f32(bones), 0, f32(bones) - 0.001)
		i, f := int(at), at - math.floor(at)
		mix := f < 0.25 && i > 0 ? 0.5 - f * 2 : f > 0.75 && i < bones - 1 ? (f - 0.75) * 2 : 0
		other := f < 0.5 ? i - 1 : i + 1
		w := u8(mix * 255)
		v.joints = {u8(i), u8(clamp(other, 0, bones - 1)), 0, 0}
		v.weights = {255 - w, w, 0, 0}
	}
	return finish_shape(t, &s)
}

// The pose of a limb whose joints are each bent by an angle around z, one after the other. `pose` has one entry per bone.
bend_limb :: proc(pose: []Bone, length: f32, angles: []f32) {
	m := linalg.MATRIX4F32_IDENTITY
	step := length / f32(len(pose))
	for &bone, i in pose {
		up := f32(i) * step
		// Turn around the joint, which every bone before it has already moved.
		m = m * linalg.matrix4_translate_f32({0, up, 0}) * linalg.matrix4_rotate_f32(angles[i], {0, 0, 1}) * linalg.matrix4_translate_f32({0, -up, 0})
		for row in 0 ..< 3 do bone[row] = {m[row, 0], m[row, 1], m[row, 2], m[row, 3]}
	}
}
