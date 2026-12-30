package render

import "../gpu"
import "../material"
import "../profile"
import "core:math"
import "core:math/linalg"
import "core:slice"

// Things that move by themselves: machines, animals, flags, doors. The app owns them and changes them between frames;
// the renderer remembers what they looked like in the last frame, so that every filter over time can follow them.
//
// Any number of bodies share one mesh and are drawn at once. What moves a vertex may be the place of the body,
// bones, a wave that runs through the model, or new vertices for the mesh; all of them write their movement.

// Must match Thing_Vertex in shaders/things_common.slang.
Thing_Vertex :: struct {
	place:   [3]f32,
	normal:  [2]i16, // on an octahedron; see pack_normal
	joints:  [4]u8,
	weights: [4]u8, // add up to 255; all zero for a mesh without bones
	uv:      [2]f32, // place in the pictures of its material
}

@(private)
MESH_COPIES :: gpu.FRAMES_IN_FLIGHT + 2 // each frame on its way may read the newest shape and the one before it

Mesh :: struct {
	vertices: [MESH_COPIES]gpu.Buffer, // only the first, unless the shape changes
	indices:  gpu.Buffer,
	count:    int, // of indices
	points:   int, // of vertices
	center:   [3]f32, // of a ball around all of it
	radius:   f32,
	joints:   [][4]f32, // a ball around what each bone moves
	now:      int, // which copy is drawn
	before:   int, // which one was drawn in the last frame
	changed:  bool, // since the last frame
	replaced: bool, // by something that has nothing to do with it
}

// From the rest pose of the model to where a bone puts it. The last row is always 0, 0, 0, 1 and left out.
Bone :: [3][4]f32

Wave :: struct {
	along: [3]f64, // the way it runs, in radians per metre of the model
	push:  [3]f64, // how far it moves a point at most, in metres of the model
	speed: f64,    // radians per second
}

Body :: struct {
	mesh:      int, // number in Things.meshes
	place:     [3]f64, // planet-centred, metres
	turn:      quaternion256,
	size:      f64,
	color:     [3]f32, // of the light it sends back, linear
	roughness: f32,
	metal:     bool,
	material:  int, // number in Materials.list plus one; 0 is the plain colour above
	own:       [4]f32, // numbers of this body alone, for its material to use
	soil:      Soil, // see rest_on_ground
	hidden:    bool,
	no_shadow: bool,
	no_probe:  bool, // left out of the pictures of probes, such as something shiny that would mirror itself
	pose:      []Bone, // owned by the app; empty for a stiff thing
	wave:      Wave,
	// Set this when it is somewhere else or in another pose without having moved there. The renderer clears it.
	jumped:    bool,

	past:      Past_Body, // kept by the renderer
}

// The ground a body stands in: up to `width` metres above it, the body looks more and more like the ground, so that no hard line
// shows where a stone goes into the earth.
Soil :: struct {
	width: f32, // 0 for none
	color: [3]f32,
	up:    [3]f64, // out of the ground, which counts as flat under the body
	place: [3]f64, // on the ground, planet-centred
}

Past_Body :: struct {
	known: bool,
	mesh:  int,
	place: [3]f64,
	turn:  quaternion256,
	size:  f64,
	wave:  f64,
	pose:  [dynamic]Bone,
	number: u32, // 1 to 127, stays with the body; materials make their chances from it
}

// Must be made with make_things and be destroyed after the renderer that shows it.
Things :: struct {
	meshes: [dynamic]Mesh,
	bodies: [dynamic]Body, // add, change and remove at will between frames; removing goes through remove_body
	decals: [dynamic]Decal, // the same; they own nothing, so they can just be removed
}

// Must match Body in shaders/things_common.slang.
@(private)
Body_Constants :: struct {
	now, before:       [3][4]f32,
	color, wave, push: [4]f32,
	info:              [4]u32,
	own:               [4]f32,
	foot, soil:        [4]f32,
}

@(private)
MAX_DRAWN :: 16_384 // bodies in one view; they come from the upload ring

// Things farther away than this cast no shadow, metres.
@(private)
THING_SHADOWS :: 60.0

// What one view shows of them: bodies with the same mesh lie together.
@(private)
Thing_List :: struct {
	bodies: gpu.Buffer_Slice,
	runs:   [dynamic; 1024]Thing_Run,
	bones:  gpu.Buffer_Slice,
}

// Bodies that are drawn at once.
@(private)
Thing_Run :: struct {
	mesh:         int,
	shader:       int, // see body_shader; 0 for the plain colour
	level:        material.Level,
	first, count: int, // bodies
}

@(private)
Things_Draw :: struct {
	solid, shadow: gpu.Render_Pipeline,
	view, sun:     Thing_List, // of this frame
	glass:         Thing_List,
	behind:        gpu.Texture, // the picture before the glass; only once there was some
	cascade:       Cascade, // the shadow map of the things
	shown, casting: int,
}

pack_normal :: proc "contextless" (normal: [3]f32) -> [2]i16 {
	n := normal / (abs(normal.x) + abs(normal.y) + abs(normal.z))
	p := n.xy
	if n.z < 0 do p = {(1 - abs(n.y)) * (n.x >= 0 ? 1 : -1), (1 - abs(n.x)) * (n.y >= 0 ? 1 : -1)}
	return {i16(math.round(p.x * 32767)), i16(math.round(p.y * 32767))}
}

// ---------------------------------------------------------------- meshes

// `changing` for a mesh that gets new vertices through change_mesh. Returns its number.
add_mesh :: proc(t: ^Things, vertices: []Thing_Vertex, indices: []u32, changing := false) -> int {
	m := Mesh{count = len(indices), points = len(vertices)}
	for i in 0 ..< (changing ? MESH_COPIES : 1) {
		m.vertices[i] = gpu.create_buffer("things", len(vertices) * size_of(Thing_Vertex), true)
		copy(([^]Thing_Vertex)(m.vertices[i].mapped)[:len(vertices)], vertices)
	}
	m.indices = gpu.create_buffer("things", len(indices) * 4, true)
	copy(([^]u32)(m.indices.mapped)[:len(indices)], indices)
	mesh_bounds(&m, vertices)
	append(&t.meshes, m)
	return len(t.meshes) - 1
}

@(private)
mesh_bounds :: proc(m: ^Mesh, vertices: []Thing_Vertex) {
	ball :: proc(vertices: []Thing_Vertex, joint: int) -> [4]f32 {
		low, high: [3]f32 = 1e30, -1e30
		belongs :: proc(v: Thing_Vertex, joint: int) -> bool {
			if joint < 0 do return true
			for j, i in v.joints do if int(j) == joint && v.weights[i] > 0 do return true
			return false
		}
		for v in vertices do if belongs(v, joint) do low, high = linalg.min(low, v.place), linalg.max(high, v.place)
		if low.x > high.x do return {0, 0, 0, -1}
		c, r := (low + high) / 2, f32(0)
		for v in vertices do if belongs(v, joint) do r = max(r, linalg.length(v.place - c))
		return {c.x, c.y, c.z, r}
	}
	whole := ball(vertices, -1)
	m.center, m.radius = whole.xyz, max(whole.w, 0)
	count := 0
	for v in vertices do for j, i in v.joints do if v.weights[i] > 0 do count = max(count, int(j) + 1)
	delete(m.joints)
	m.joints = make([][4]f32, count)
	for &j, i in m.joints do j = ball(vertices, i)
}

// New vertices for a mesh made with `changing`, at most once per frame. They have to be the same points as before, so
// that their movement can be known; `another` says that they are not.
change_mesh :: proc(t: ^Things, mesh: int, vertices: []Thing_Vertex, another := false) {
	m := &t.meshes[mesh]
	assert(len(vertices) == m.points && m.vertices[1].native != nil)
	if !m.changed do m.now = (m.now + 1) % MESH_COPIES
	m.changed = true
	m.replaced ||= another
	copy(([^]Thing_Vertex)(m.vertices[m.now].mapped)[:len(vertices)], vertices)
	mesh_bounds(m, vertices)
}

remove_body :: proc(t: ^Things, body: int) {
	delete(t.bodies[body].past.pose)
	unordered_remove(&t.bodies, body)
}

destroy_things :: proc(t: ^Things) {
	for &m in t.meshes {
		for &b in m.vertices do gpu.destroy_buffer(&b)
		gpu.destroy_buffer(&m.indices)
		delete(m.joints)
	}
	for &b in t.bodies do delete(b.past.pose)
	delete(t.meshes)
	delete(t.bodies)
	delete(t.decals)
	t^ = {}
}

// A new body that stands still.
make_body :: proc(mesh: int, place: [3]f64, color: [3]f32 = 0.5, roughness: f32 = 0.7) -> Body {
	return {mesh = mesh, place = place, turn = 1, size = 1, color = color, roughness = roughness}
}

// ---------------------------------------------------------------- drawing

@(private)
with_things :: proc(s: Settings) -> bool {
	return s.things != nil
}

@(private)
things_init :: proc(d: ^Things_Draw, s: Settings) -> bool {
	if s.shadows {
		d.shadow = gpu.create_render_pipeline({
			shader = "things_shadow", vertex = "vertex_main", depth = .D32F, depth_write = true, depth_clamp = true,
		}) or_return
	}
	return things_pipelines(d, s)
}

@(private)
things_pipelines :: proc(d: ^Things_Draw, s: Settings) -> bool {
	gpu.destroy_render_pipeline(&d.solid)
	targets := [2]gpu.Format{GBUFFER_NORMALS, MOVED}
	moving := with_moving(s)
	d.solid = gpu.create_render_pipeline({
		shader = moving ? "things_moving" : "things", vertex = "vertex_main", fragment = "fragment_main",
		color = GBUFFER_COLORS, more_colors = targets[:moving ? 2 : 1], depth = .D32F, depth_write = true,
	}) or_return
	return true
}

@(private)
things_destroy :: proc(d: ^Things_Draw) {
	gpu.destroy_render_pipeline(&d.solid)
	gpu.destroy_render_pipeline(&d.shadow)
	gpu.destroy_texture(&d.behind)
	d^ = {}
}

// A ball around a body, as it is now.
body_bounds :: proc(t: ^Things, b: ^Body) -> (center: [3]f64, radius: f64) {
	m := &t.meshes[b.mesh]
	c, r := linalg.array_cast(m.center, f64), f64(m.radius)
	if len(b.pose) > 0 && len(m.joints) > 0 {
		// Every point lies between where its bones put it, so it stays in the box around their balls.
		low, high: [3]f64 = 1e30, -1e30
		for j, i in m.joints {
			if j.w < 0 || i >= len(b.pose) do continue
			rows := &b.pose[i]
			at := [3]f64{}
			grow := 0.0
			for k in 0 ..< 3 {
				at[k] = f64(linalg.dot(rows[k].xyz, j.xyz) + rows[k].w)
				grow = max(grow, f64(linalg.length(rows[k].xyz)))
			}
			// A row of a turn has the length 1; more than that is stretched, at most by the root of 3.
			reach := f64(j.w) * (grow < 1.001 ? 1 : grow * 1.7320508)
			low, high = linalg.min(low, at - reach), linalg.max(high, at + reach)
		}
		if low.x <= high.x do c, r = (low + high) / 2, linalg.length(high - low) / 2
	}
	r += linalg.length(b.wave.push)
	return b.place + linalg.quaternion_mul_vector3(b.turn, c * b.size), r * b.size
}

@(private)
to_world :: proc(turn: quaternion256, size: f64, place: [3]f64) -> (rows: [3][4]f32) {
	m := linalg.matrix3_from_quaternion(turn)
	for i in 0 ..< 3 do rows[i] = {f32(m[i, 0] * size), f32(m[i, 1] * size), f32(m[i, 2] * size), f32(place[i])}
	return
}

@(private)
wave_at :: proc(w: Wave, seconds: f64) -> f64 {
	return wrap(w.speed * seconds, 2 * math.PI)
}

// Chooses what the camera and the sun see. Once per frame, after shadows_plan.
@(private)
things_prepare :: proc(r: ^Renderer, planes: [5][3]f64, camera, eye_before: [3]f64, sun: [3]f64, with_shadows: bool) {
	d, t, mats := &r.things, r.settings.things, r.settings.materials
	profile.zone("things")
	seen := make([dynamic]Seen_Body, context.temp_allocator)
	casting := make([dynamic]Seen_Body, context.temp_allocator)
	glass := make([dynamic]Seen_Glass, context.temp_allocator)
	rf := &r.reflections
	beside: [len(rf.views)][dynamic]Seen_Body
	for &b in beside do b.allocator = context.temp_allocator
	towards, behind := cascade_depth(d.cascade.radius)
	for &b, i in t.bodies {
		if b.hidden || b.mesh < 0 || b.mesh >= len(t.meshes) || b.size <= 0 do continue
		center, radius := body_bounds(t, &b)
		radius += material_reach(mats, &b, radius)
		if b.past.number == 0 {
			if mats != nil do mats.numbered += 1
			b.past.number = u32((mats != nil ? mats.numbered : 1) * 79 % 127) + 1
		}
		at := center - camera
		far := linalg.length(at)
		inside := true
		for plane in planes do if linalg.dot(plane, at) < -radius do inside = false
		if inside {
			shader, level := body_shader(mats, &b, radius, far, r.look_scale, r.temporal.moving ? .Moving : .Solid)
			if shader > 0 && is_glass(mats, shader) do append(&glass, Seen_Glass{{b.mesh, i, shader, level}, far})
			else if shader != GONE do append(&seen, Seen_Body{b.mesh, i, shader, level})
		}
		views: for &v, k in rf.views[:rf.view_count] {
			if v.probe && b.no_probe do continue
			from := center - v.eye
			for plane in v.planes do if linalg.dot(plane.xyz, from) + plane.w < -radius do continue views
			shader, level := body_shader(mats, &b, radius, linalg.length(from), r.look_scale, .Side)
			if shader != GONE do append(&beside[k], Seen_Body{b.mesh, i, shader, level})
		}
		if with_shadows && !b.no_shadow {
			q := center - d.cascade.center
			x, y, z := linalg.dot(q, d.cascade.right), linalg.dot(q, d.cascade.up), linalg.dot(q, sun)
			if abs(x) < d.cascade.radius + radius && abs(y) < d.cascade.radius + radius && z < towards && z > -behind {
				shader, level := body_shader(mats, &b, radius, far, r.look_scale, .Shadow)
				if shader != GONE do append(&casting, Seen_Body{b.mesh, i, shader, level})
			}
		}
	}
	d.shown, d.casting = min(len(seen), MAX_DRAWN), min(len(casting), MAX_DRAWN)
	profile.counter("things", f64(d.shown))
	fill_list(r, &d.view, seen[:d.shown], camera, eye_before)
	// From far to near, each over the ones behind it.
	slice.sort_by(glass[:], proc(a, b: Seen_Glass) -> bool { return a.far > b.far })
	panes := make([]Seen_Body, min(len(glass), MAX_DRAWN), context.temp_allocator)
	for &p, i in panes do p = glass[len(glass) - len(panes) + i].body
	fill_list(r, &d.glass, panes, camera, eye_before, sorted = true)
	fill_list(r, &d.sun, casting[:d.casting], camera, eye_before)
	for &v, k in rf.views[:rf.view_count] do fill_list(r, &v.things, beside[k][:min(len(beside[k]), MAX_DRAWN)], camera, eye_before)
}

@(private)
Seen_Glass :: struct {
	body: Seen_Body,
	far:  f64,
}

@(private)
Seen_Body :: struct {
	mesh, body, shader: int,
	level: material.Level,
}

@(private)
fill_list :: proc(r: ^Renderer, list: ^Thing_List, chosen: []Seen_Body, camera, eye_before: [3]f64, sorted := false) {
	clear(&list.runs)
	if len(chosen) == 0 do return
	t := r.settings.things
	bones := make([dynamic]Bone, context.temp_allocator)
	append(&bones, Bone{})
	if !sorted do slice.sort_by(chosen, proc(a, b: Seen_Body) -> bool { 
		if a.shader != b.shader do return a.shader < b.shader
		if a.level != b.level do return a.level < b.level
		return a.mesh != b.mesh ? a.mesh < b.mesh : a.body < b.body
	})
	out := make([]Body_Constants, len(chosen), context.temp_allocator)
	for c, i in chosen {
		b, m := &t.bodies[c.body], &t.meshes[c.mesh]
		if n := len(list.runs); n > 0 && list.runs[n - 1].mesh == c.mesh && list.runs[n - 1].shader == c.shader && list.runs[n - 1].level == c.level do list.runs[n - 1].count += 1
		else if n < cap(list.runs) do append(&list.runs, Thing_Run{c.mesh, c.shader, c.level, i, 1})
		else do break
		p := &b.past
		d := b.place - p.place
		// Nothing that shows how it moved goes this far in one frame.
		fresh := !p.known || b.jumped || m.replaced || p.mesh != b.mesh || len(p.pose) != len(b.pose) || linalg.dot(d, d) > 100 * 100
		k := &out[i]
		k.now = to_world(b.turn, b.size, b.place - camera)
		k.soil = {} // this memory has been used before
		if b.soil.width > 0 {
			k.foot = vec4(b.soil.up, linalg.dot(b.soil.up, b.soil.place - camera))
			k.soil = {b.soil.color.r, b.soil.color.g, b.soil.color.b, b.soil.width}
		}
		k.before = fresh ? to_world(b.turn, b.size, b.place - eye_before) : to_world(p.turn, p.size, p.place - eye_before)
		k.color = {b.color.r, b.color.g, b.color.b, b.roughness}
		wave := wave_at(b.wave, r.seconds)
		k.wave = vec4(b.wave.along, wave)
		k.push = vec4(b.wave.push, fresh ? wave : p.wave)
		k.info.w = (b.metal ? 2 : 0) | (fresh ? 256 : 0) | p.number << 9
		if mats := r.settings.materials; mats != nil && b.material > 0 && b.material <= len(mats.states) do k.info.w |= u32(mats.states[b.material - 1].first) << 16
		k.own = b.own
		if len(b.pose) > 0 && len(b.pose) >= len(m.joints) {
			k.info.x, k.info.z = u32(len(bones)), 1
			append(&bones, ..b.pose)
			k.info.y = k.info.x
			if !fresh {
				k.info.y = u32(len(bones))
				append(&bones, ..p.pose[:])
			}
		}
	}
	list.bodies = gpu.upload_slice(out)
	list.bones = gpu.upload_slice(bones[:])
}

// What they look like now is what they will have looked like in the next frame.
@(private)
things_remember :: proc(r: ^Renderer) {
	t := r.settings.things
	for &b in t.bodies {
		p := &b.past
		known := !b.hidden && b.size > 0
		p.known, p.mesh, p.place, p.turn, p.size, p.wave = known, b.mesh, b.place, b.turn, b.size, wave_at(b.wave, r.seconds)
		resize(&p.pose, len(b.pose))
		copy(p.pose[:], b.pose)
		b.jumped = false
	}
	for &m in t.meshes do m.before, m.changed, m.replaced = m.now, false, false
}

// Glass, over the finished light. It sees what the picture showed before it, so not other glass.
@(private)
things_draw_glass :: proc(r: ^Renderer, frame: gpu.Buffer_Slice) {
	d, t, mats := &r.things, r.settings.things, r.settings.materials
	if len(d.glass.runs) == 0 do return
	w, h := r.scene.desc.width, r.scene.desc.height
	if d.behind.desc.width != w || d.behind.desc.height != h {
		gpu.destroy_texture(&d.behind)
		d.behind = gpu.create_texture({label = "behind glass", width = w, height = h, format = .RGBA16F, usage = {.Sampled, .Target}, mips = true})
	}
	gpu.copy_layers(r.scene, d.behind, 1)
	gpu.generate_mips(d.behind)
	gpu.begin_render("glass", r.scene, r.depth, keep = 1)
	for run in d.glass.runs {
		m := &t.meshes[run.mesh]
		bodies := d.glass.bodies
		bodies.offset += run.first * size_of(Body_Constants)
		pipe := &mats.pipes[mats.groups[run.shader - 1].shown.keys[run.level][.Glass]]
		buffers: [dynamic; 16]gpu.Buffer_Slice
		append(&buffers, frame, gpu.Buffer_Slice{buffer = m.vertices[m.now]}, d.glass.bones, bodies)
		bind_materials(mats, &buffers)
		append(&buffers, gpu.Buffer_Slice{buffer = r.exposure.state})
		gpu.draw_indexed_u32(pipe.pipeline, {
			buffers  = buffers[:],
			textures = material_textures(mats, d.behind, r.sky_light.mirror),
			samplers = {material_sampler(mats, r), r.sampler},
		}, m.indices, m.count, run.count)
	}
	gpu.end_render()
}

@(private)
has_special :: proc(r: ^Renderer) -> bool {
	if r.settings.materials == nil do return false
	if with_crowd(r.settings) do for l in r.settings.crowd.looks do if l.special do return true
	if !with_things(r.settings) do return false
	for run in r.things.view.runs do if is_special(r.settings.materials, run.shader) do return true
	return false
}

// `view` is the matrix of a shadow map, or nothing for the picture. `p` is for bodies without a material. Those with one
// that writes more than the usual targets are drawn on their own, with `special`.
@(private)
things_draw :: proc(r: ^Renderer, list: ^Thing_List, pass: material.Pass, p: gpu.Render_Pipeline, frame: gpu.Buffer_Slice, view: gpu.Buffer_Slice, special := false) {
	t, mats := r.settings.things, r.settings.materials
	moving := pass == .Moving
	pictures := mats != nil ? material_textures(mats) : nil
	for run in list.runs {
		if (pass == .Solid || pass == .Moving) && is_special(mats, run.shader) != special do continue
		level := run.level
		if pass == .Wish {
			if run.shader == 0 do continue
			shader: int
			if shader, level = group_shader(mats, run.shader - 1, run.level == .Far, .Wish); shader == 0 do continue
		}
		m := &t.meshes[run.mesh]
		buffers: [dynamic; 16]gpu.Buffer_Slice
		append(&buffers, frame)
		if view.buffer.native != nil do append(&buffers, view)
		append(&buffers, gpu.Buffer_Slice{buffer = m.vertices[m.now]})
		if moving do append(&buffers, gpu.Buffer_Slice{buffer = m.vertices[m.before]})
		bodies := list.bodies
		bodies.offset += run.first * size_of(Body_Constants)
		append(&buffers, list.bones, bodies)
		if run.shader == 0 {
			gpu.draw_indexed_u32(p, {buffers = buffers[:]}, m.indices, m.count, run.count)
			continue
		}
		v := mats.groups[run.shader - 1].shown
		pipe := &mats.pipes[v.keys[level][pass]]
		bind_materials(mats, &buffers)
		gpu.draw_indexed_u32(pipe.pipeline, {buffers = buffers[:], textures = pictures, samplers = {material_sampler(mats, r)}}, m.indices, m.count, run.count)
	}
}

// Their shadows, in the last layer of the maps. Drawn in every frame, since they move; the maps of what stands still
// can then be kept.
@(private)
things_draw_shadows :: proc(r: ^Renderer, frame: gpu.Buffer_Slice, camera: [3]f64) {
	d, s := &r.things, &r.shadows
	crowd := with_crowd(r.settings) && r.settings.crowd.moving > 0
	casting := with_things(r.settings) && d.casting > 0
	d.cascade.drawn = casting || crowd
	if !d.cascade.drawn do return
	if crowd do crowd_look_from_sun(r, &d.cascade, camera, 2 * d.cascade.radius / f64(s.quality.shadow_size), true)
	view := shadow_view(cascade_constants(&d.cascade, camera, s.quality.shadow_size))
	gpu.begin_render("thing shadows", {}, s.maps, layer = len(s.cascades))
	view_slice := gpu.upload(&view)
	if casting do things_draw(r, &d.sun, .Shadow, d.shadow, frame, view_slice)
	if crowd do crowd_draw(r, r.crowd.sun, .Crowd_Shadow, r.crowd.shadow, {}, frame, view_slice)
	gpu.end_render()
}
