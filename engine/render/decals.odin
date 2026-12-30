package render

import "../gpu"
import "../material"
import "../profile"
import "core:math"
import "core:math/linalg"
import "core:slice"

// Decals: boxes that change the colour, normal, roughness and metal of whatever lies in them, before the light, so weather,
// shadows and all models of light work on them. Their materials have the model Decal, whose opacity says how much. The
// pass reads the G-buffer at its own pixel while writing it (input attachments), so one lies properly over the other.
//
// They lie on everything that is in the picture: ground, plants, things and crowds. Mirrors and probes do not show them,
// and glass does not take them. Light of their own is left out, since the G-buffer has no room for it.

Decal :: struct {
	place:    [3]f64, // middle of the box, planet-centred, metres
	turn:     quaternion256, // z points out of the surface, x to the right of the picture, y up
	size:     [3]f64, // whole width, height and depth, metres
	material: int, // as Body.material
	color:    [3]f32, // what Body_Color says
	own:      [4]f32,
	share:    f32, // 0 to 1
	steep:    f32, // degrees between a surface and z from which on it gets nothing; from 25 before that it gets less
	order:    int, // higher ones lie over lower ones; otherwise the later over the earlier
	hidden:   bool,
}

make_decal :: proc(place: [3]f64, turn: quaternion256, size: [3]f64, number: int) -> Decal {
	return {place = place, turn = turn, size = size, material = number, color = 1, share = 1, steep = 80}
}

// Turned so that it lies on a surface with this normal, its picture upright as far as `up` allows.
decal_turn :: proc(normal, up: [3]f64) -> quaternion256 {
	z := linalg.normalize(normal)
	x := linalg.cross(up, z)
	if linalg.length(x) < 1e-4 do x = linalg.cross(abs(z.x) < 0.9 ? [3]f64{1, 0, 0} : [3]f64{0, 1, 0}, z)
	x = linalg.normalize(x)
	y := linalg.cross(z, x)
	return linalg.quaternion_from_matrix3(matrix[3, 3]f64{x.x, y.x, z.x, x.y, y.y, z.y, x.z, y.z, z.z})
}

@(private)
MAX_DECALS :: 4096 // in one picture

@(private)
decals_draw :: proc(r: ^Renderer, planes: [5][3]f64, frame: gpu.Buffer_Slice, camera: [3]f64) {
	t, mats := r.settings.things, r.settings.materials
	if mats == nil || len(t.decals) == 0 do return
	Seen :: struct {
		decal, order, shader: int,
		level: material.Level,
	}
	seen := make([dynamic]Seen, context.temp_allocator)
	for &d, i in t.decals {
		if d.hidden || d.share <= 0 || min(d.size.x, d.size.y, d.size.z) <= 0 || d.material <= 0 || d.material > len(mats.states) do continue
		s := &mats.states[d.material - 1]
		if s.group < 0 || mats.groups[s.group].shown == nil || mats.groups[s.group].shown.model != .Decal do continue
		at, radius := d.place - camera, linalg.length(d.size) / 2
		inside := true
		for plane in planes do if linalg.dot(plane, at) < -radius do inside = false
		if !inside do continue
		small := radius * r.look_scale / max(linalg.length(at), 1e-3) < f64(mats.groups[s.group].far_size)
		if shader, level := group_shader(mats, s.group, small, .Decal); shader > 0 do append(&seen, Seen{i, d.order, shader, level})
	}
	profile.counter("decals", f64(len(seen)))
	if len(seen) == 0 do return
	slice.stable_sort_by(seen[:], proc(a, b: Seen) -> bool { return a.order < b.order })
	if len(seen) > MAX_DECALS do resize(&seen, MAX_DECALS)
	out := make([]Body_Constants, len(seen), context.temp_allocator)
	for s, i in seen {
		d, k := &t.decals[s.decal], &out[i]
		k.now = to_world(d.turn, 1, d.place - camera)
		k.color = {d.color.r, d.color.g, d.color.b, 1}
		k.wave = vec4(d.size, 0)
		k.push = {min(d.share, 1), math.cos(math.to_radians(d.steep)), math.cos(math.to_radians(max(d.steep - 25, 0))), 0}
		k.info.w = u32(s.decal * 79 % 127 + 1) << 9 | u32(mats.states[d.material - 1].first) << 16
		k.own = d.own
	}
	bodies := gpu.upload_slice(out)
	normals := [1]gpu.Texture{r.lighting.normals}
	gpu.begin_render("decals", r.lighting.colors, more_colors = normals[:], keep = 2)
	for first := 0; first < len(seen); {
		s := seen[first]
		count := 1
		for first + count < len(seen) && seen[first + count].shader == s.shader && seen[first + count].level == s.level do count += 1
		slice := bodies
		slice.offset += first * size_of(Body_Constants)
		pipe := &mats.pipes[mats.groups[s.shader - 1].shown.keys[s.level][.Decal]]
		buffers: [dynamic; 12]gpu.Buffer_Slice
		append(&buffers, frame, slice)
		bind_materials(mats, &buffers)
		gpu.draw(pipe.pipeline, {
			buffers  = buffers[:],
			textures = material_textures(mats, r.depth),
			samplers = {material_sampler(mats, r)},
		}, 36, count)
		first += count
	}
	gpu.end_render()
}
