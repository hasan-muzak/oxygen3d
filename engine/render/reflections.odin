package render

import "../gpu"
import "../planet"
import "../profile"
import "core:math"
import "core:math/linalg"
import "core:slice"

// Reflections of what the picture does not show.
//
// A mirror is a flat piece of the world, such as a pond or a glass front. A second camera behind it looks through it, cut
// out to just what can be seen in it. A probe is a picture of everything around one place, blurred for every roughness, that
// surfaces in its volume mirror. Both are drawn like the picture itself, but lit more simply and without any
// reflections of this kind, so a mirror in a mirror shows the sky instead of going on for ever.
//
// Without any mirror or probe in the world there are no passes, no memory, and nothing of this in the lighting shader.

// These match shaders/reflections_common.slang.
MAX_PLANAR :: 2 // mirrors in one picture; the largest on the screen win
MAX_PROBES :: 32

Mirror :: struct {
	place:   [3]f64, // its middle, planet-centred
	normal:  [3]f64, // out of the side that mirrors
	up:      [3]f64, // along its height, for one with a size
	size:    [2]f64, // half its width and height, metres; 0 for a surface without an end, such as water
	waves:   f64,    // how far the surface that shows it may lie from the plane, metres
	off:     bool,
}

Reflection_Probe :: struct {
	place:    [3]f64, // the middle of its volume, planet-centred
	turn:     quaternion256,
	size:     [3]f64, // half its sides, metres; the first is the radius of a ball
	ball:     bool,
	eye:      [3]f64, // where its picture is taken, from the middle
	fade:     f64,    // how far from its edge it begins to give way to what lies around it, metres
	priority: f64,    // the higher one wins where two overlap; else the smaller
	moving:   bool,   // taken again and again; others only when the sun, the ground or their settings have changed
	off:      bool,

	state:    Probe_State, // kept by the renderer
}

@(private)
Probe_State :: struct {
	slot:     int, // plus 1; 0 for none
	shown:    f64, // seconds since it has a picture
	taken:    Probe_Taken,
	seconds:  f64, // when that was
	grounds:  [6]u64, // what stood around it
	old:      bool, // something new stands there
}

// What a picture was taken for.
@(private)
Probe_Taken :: struct {
	eye, sun: [3]f64,
	plants:   int,
}

Reflections_Look :: struct {
	mirror_scale:  f64, // resolution of what is seen in mirrors, relative to the picture inside
	mirror_every:  int, // frames from one to the next
	mirror_least:  f64, // share of the picture that a mirror has to cover
	probe_size:    int, // width of a probe's picture; a power of two
	probe_memory:  f64, // megabytes for all of them at most; the most important ones get it
}

DEFAULT_REFLECTIONS :: Reflections_Look{0.5, 1, 0.0005, 128, 16}

@(private)
Planar_Constants :: struct {
	view_proj:                      matrix[4, 4]f32,
	eye, plane, right, up, middle:  [4]f32,
}

@(private)
Probe_Constants :: struct {
	x, y, z, middle, eye, info: [4]f32,
}

@(private)
Reflections_Constants :: struct {
	count:  [4]i32,
	planar: [MAX_PLANAR]Planar_Constants,
	probes: [MAX_PROBES]Probe_Constants,
}

// One more look at the world in this frame, from somewhere else than the camera.
@(private)
Side_View :: struct {
	probe:    bool,
	layer:    int, // of the mirrors, or side of the cube
	eye:      [3]f64,
	view:     matrix[4, 4]f32, // from places relative to `eye`
	rays:     [3][3]f64, // to the right edge, to the upper edge, to the middle
	planes:   [6][4]f64, // inwards, relative to `eye`
	clip:     [4]f64, // the same for what is drawn at all
	pixel:    f64, // radians
	ground:   planet.Casters,
	things:   Thing_List,
}

@(private)
Planar_Slot :: struct {
	mirror:  int, // plus 1
	drawn:   bool,
	frame:   u32,
	eye:     [3]f64,
	view:    matrix[4, 4]f32,
	per_radian: f64,
}

@(private)
Side_Targets :: struct {
	colors, normals, depth: gpu.Texture,
}

Local_Reflections :: struct {
	// May change from frame to frame; probes are taken away with remove_probe.
	mirrors:   [dynamic]Mirror,
	probes:    [dynamic]Reflection_Probe,
	look:      Reflections_Look,

	views:     [MAX_PLANAR + 1]Side_View,
	view_count: int, // in this frame
	planar:    gpu.Texture, // a layer for every mirror, with mips
	planar_far: gpu.Texture,
	slots:     [MAX_PLANAR]Planar_Slot,
	targets:   [2]Side_Targets, // of mirrors and of probes
	around:    gpu.Texture, // the probe that is being taken
	light:     gpu.Texture, // all probes: a layer for every roughness of every slot
	owners:    [MAX_PROBES + 1]int, // probe of every slot, plus 1
	count:     int, // slots; one more than probes that can have one, to work in
	spare:     int, // the one to work in
	job:       int, // probe that is being taken, plus 1
	step:      int, // of that
	watched:   int, // probe and side that was last compared with the world
	seen:      planet.Casters,
	selection: Selection,
	terrain, things, holes, solid: gpu.Render_Pipeline,
	light_mirror, light_probe, blur: gpu.Compute_Pipeline,
}

// Takes a probe away. The others may change their numbers.
remove_probe :: proc(r: ^Renderer, probe: int) {
	rf := &r.reflections
	forget_probes(rf)
	unordered_remove(&rf.probes, probe)
}

// Puts others in the place of all there are.
replace_probes :: proc(r: ^Renderer, probes: []Reflection_Probe) {
	rf := &r.reflections
	forget_probes(rf)
	clear(&rf.probes)
	append(&rf.probes, ..probes)
	for &p in rf.probes do p.state = {}
}

@(private)
forget_probes :: proc(rf: ^Local_Reflections) {
	for &p in rf.probes do p.state = {}
	rf.owners, rf.spare, rf.job, rf.step, rf.watched = {}, 0, 0, 0, 0
}

@(private)
has_mirrors :: proc(rf: ^Local_Reflections) -> bool {
	for m in rf.mirrors do if !m.off do return true
	return false
}

@(private)
has_probes :: proc(rf: ^Local_Reflections) -> bool {
	for p in rf.probes do if !p.off do return true
	return false
}

@(private)
with_local :: proc(r: ^Renderer) -> bool {
	return r.settings.outdoors && (has_mirrors(&r.reflections) || has_probes(&r.reflections))
}

@(private)
free_mirrors :: proc(rf: ^Local_Reflections) {
	for t in ([]^gpu.Texture{&rf.planar, &rf.planar_far, &rf.targets[0].colors, &rf.targets[0].normals, &rf.targets[0].depth}) do gpu.destroy_texture(t)
	rf.slots = {}
}

@(private)
free_probes :: proc(rf: ^Local_Reflections) {
	for t in ([]^gpu.Texture{&rf.around, &rf.light, &rf.targets[1].colors, &rf.targets[1].normals, &rf.targets[1].depth}) do gpu.destroy_texture(t)
	forget_probes(rf)
	rf.count = 0
}

// Everything on the GPU. What the app has placed stays.
@(private)
reflections_free :: proc(rf: ^Local_Reflections) {
	free_mirrors(rf)
	free_probes(rf)
	selection_destroy(&rf.selection)
	for p in ([]^gpu.Render_Pipeline{&rf.terrain, &rf.things, &rf.holes, &rf.solid}) do gpu.destroy_render_pipeline(p)
	for p in ([]^gpu.Compute_Pipeline{&rf.light_mirror, &rf.light_probe, &rf.blur}) do gpu.destroy_compute_pipeline(p)
}

@(private)
reflections_destroy :: proc(rf: ^Local_Reflections) {
	reflections_free(rf)
	for &v in rf.views do planet.destroy_casters(&v.ground)
	planet.destroy_casters(&rf.seen)
	delete(rf.mirrors)
	delete(rf.probes)
	rf^ = {}
}

// ---------------------------------------------------------------- choosing

// A camera that shows only the part of its picture from `low` to `high`, where the whole of it goes from -1 to 1.
@(private)
side_camera :: proc(v: ^Side_View, eye, forward, right, up: [3]f64, tangent, low, high: [2]f64, width: int) {
	middle, half := (low + high) / 2, (high - low) / 2
	x, y := right / tangent.x, up / tangent.y
	v.eye = eye
	row :: proc(v: [3]f64, m: ^matrix[4, 4]f32, i: int) { for c in 0 ..< 3 do m[i, c] = f32(v[c]) }
	v.view = {}
	row((x - forward * middle.x) / half.x, &v.view, 0)
	row((y - forward * middle.y) / half.y, &v.view, 1)
	row(forward, &v.view, 3)
	v.view[2, 3] = NEAR
	v.rays = {right * tangent.x * half.x, up * tangent.y * half.y, forward + right * tangent.x * middle.x + up * tangent.y * middle.y}
	for i in 0 ..< 4 {
		// The two rays through the corners of each side.
		a, b := v.rays[2], v.rays[2]
		switch i {
		case 0: a, b = a - v.rays[0], up
		case 1: a, b = a + v.rays[0], up
		case 2: a, b = a - v.rays[1], right
		case 3: a, b = a + v.rays[1], right
		}
		n := linalg.normalize(linalg.cross(a, b))
		if linalg.dot(n, v.rays[2]) < 0 do n = -n
		v.planes[i] = {n.x, n.y, n.z, 0}
	}
	v.planes[4] = {forward.x, forward.y, forward.z, 0}
	v.planes[5] = {0, 0, 0, 1}
	v.clip = {0, 0, 0, 1}
	v.pixel = 2 * linalg.length(v.rays[0]) / f64(width)
}

@(private)
Mirror_Seen :: struct {
	mirror:    int,
	share:     f64, // of the picture
	low, high: [2]f64,
}

// Whether and where the mirror stands in the picture.
@(private)
mirror_in_view :: proc(m: ^Mirror, camera: Camera, tangent: [2]f64) -> (s: Mirror_Seen, ok: bool) {
	EDGE :: 1.04 // a little more, so that waves find something beyond the edge
	s.low, s.high, s.share = -EDGE, EDGE, 1
	if m.off || linalg.dot(camera.position - m.place, m.normal) < 0.01 do return
	if m.size.x <= 0 {
		// It is seen if any corner of the picture looks down on it.
		for i in 0 ..< 4 {
			d := camera.forward + camera.right * tangent.x * (i & 1 == 0 ? -1 : 1) + camera.up * tangent.y * (i & 2 == 0 ? -1 : 1)
			if linalg.dot(d, m.normal) < 0 do return s, true
		}
		return
	}
	right := linalg.normalize(linalg.cross(m.up, m.normal))
	low, high: [2]f64 = 1e30, -1e30
	behind := 0
	for i in 0 ..< 4 {
		d := m.place + right * m.size.x * (i & 1 == 0 ? -1 : 1) + m.up * m.size.y * (i & 2 == 0 ? -1 : 1) - camera.position
		z := linalg.dot(d, camera.forward)
		if z < NEAR {
			behind += 1
			continue
		}
		at := [2]f64{linalg.dot(d, camera.right), linalg.dot(d, camera.up)} / (z * tangent)
		low, high = linalg.min(low, at), linalg.max(high, at)
	}
	if behind == 4 do return
	if behind > 0 do return s, true // it reaches past the eye
	grow := (high - low) * 0.04 + 0.01
	s.low, s.high = linalg.max(low - grow, [2]f64{-EDGE, -EDGE}), linalg.min(high + grow, [2]f64{EDGE, EDGE})
	size := s.high - s.low
	if size.x <= 0 || size.y <= 0 do return
	s.share = min(size.x * size.y / 4, 1)
	return s, true
}

@(private)
flip :: proc "contextless" (v, n: [3]f64) -> [3]f64 { return v - n * (2 * linalg.dot(v, n)) }

@(private)
plan_mirrors :: proc(r: ^Renderer, camera: Camera, tangent: [2]f64) {
	rf := &r.reflections
	if !has_mirrors(rf) {
		if rf.planar.native != nil do free_mirrors(rf)
		return
	}
	seen: [dynamic; 64]Mirror_Seen
	for &m, i in rf.mirrors {
		s, ok := mirror_in_view(&m, camera, tangent)
		s.mirror = i + 1
		if ok && s.share >= rf.look.mirror_least && len(seen) < cap(seen) do append(&seen, s)
	}
	slice.sort_by(seen[:], proc(a, b: Mirror_Seen) -> bool { return a.share > b.share })
	if len(seen) > MAX_PLANAR do resize(&seen, MAX_PLANAR)
	// A mirror keeps its layer as long as it is seen.
	for &slot in rf.slots {
		stays := false
		for s in seen do stays ||= s.mirror == slot.mirror
		if !stays do slot = {}
	}
	if len(seen) == 0 do return
	scale := clamp(rf.look.mirror_scale, 0.1, 1)
	w, h := max(16, int(f64(r.scene.desc.width) * scale)), max(16, int(f64(r.scene.desc.height) * scale))
	if rf.planar.desc.width != w || rf.planar.desc.height != h {
		free_mirrors(rf)
		rf.planar = gpu.create_texture({label = "mirrors", width = w, height = h, layers = MAX_PLANAR, format = .RGBA16F, usage = {.Sampled, .Storage}, mips = true})
		rf.planar_far = gpu.create_texture({label = "mirrors", width = w, height = h, layers = MAX_PLANAR, format = .R16F, usage = {.Sampled, .Storage}})
	}
	for s in seen {
		at := -1
		for slot, i in rf.slots do if slot.mirror == s.mirror do at = i
		if at < 0 do for slot, i in rf.slots do if slot.mirror == 0 do at = i
		slot := &rf.slots[at]
		slot.mirror = s.mirror
		if slot.drawn && r.frame - slot.frame < u32(max(rf.look.mirror_every, 1)) && !camera.cut do continue
		m := &rf.mirrors[s.mirror - 1]
		v := &rf.views[rf.view_count]
		rf.view_count += 1
		v.probe, v.layer = false, at
		high := linalg.dot(camera.position - m.place, m.normal)
		// Mirrored, but still turned the right way round: left and right change sides instead.
		forward, up := flip(camera.forward, m.normal), flip(camera.up, m.normal)
		side_camera(v, camera.position - m.normal * (2 * high), forward, -flip(camera.right, m.normal), up, tangent, {-s.high.x, s.low.y}, {-s.low.x, s.high.y}, w)
		// Only what lies in front of the mirror, a hair farther than its own surface.
		v.clip = {m.normal.x, m.normal.y, m.normal.z, -high - max(m.waves * 0.5, 0.002)}
		v.planes[5] = v.clip
		slot.drawn, slot.frame, slot.eye, slot.view, slot.per_radian = true, r.frame, v.eye, v.view, 1 / v.pixel
	}
}

@(private)
SIDES := [6][3]f64{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}

@(private)
probe_camera :: proc(v: ^Side_View, eye: [3]f64, side, size: int) {
	f := SIDES[side]
	right := SIDES[(side + 2) % 6]
	tangent := 1 + 4 / f64(size) // neighbours overlap a little
	side_camera(v, eye, f, right, linalg.cross(right, f), tangent, -1, 1, size)
	v.probe, v.layer = true, side
}

@(private)
probe_eye :: proc(p: ^Reflection_Probe) -> [3]f64 {
	turn := p.turn == {} ? 1 : p.turn
	return p.place + linalg.quaternion_mul_vector3(turn, p.eye)
}

@(private)
probe_radius :: proc(p: ^Reflection_Probe) -> f64 { return p.ball ? p.size.x : linalg.length(p.size) }

// Looks of the camera at the probes: how much each matters, 0 for not at all.
@(private)
probe_worth :: proc(p: ^Reflection_Probe, camera: Camera, planes: [5][3]f64) -> f64 {
	if p.off || p.size.x <= 0 do return 0
	radius := probe_radius(p)
	d := p.place - camera.position
	worth := (1 + max(p.priority, 0)) * radius / (radius + max(linalg.length(d) - radius, 0))
	for plane in planes do if linalg.dot(plane, d) < -radius do return worth * 0.25 / (p.state.slot > 0 ? 1 : 1.3)
	return worth / (p.state.slot > 0 ? 1 : 1.3) // those that have a place keep it a little longer
}

@(private)
plan_probes :: proc(r: ^Renderer, view: ^planet.View, camera: Camera) {
	rf := &r.reflections
	if !has_probes(rf) {
		if rf.light.native != nil do free_probes(rf)
		return
	}
	size := clamp(math.next_power_of_two(rf.look.probe_size), 32, 512)
	bytes := size * size * 8 * MIRROR_LAYERS
	wanted := 0
	for p in rf.probes do if !p.off do wanted += 1
	most := clamp(int(rf.look.probe_memory * 1024 * 1024) / bytes - 1, 1, MAX_PROBES)
	count := min(math.next_power_of_two(wanted), most) + 1
	if rf.light.desc.width != size || rf.count != count {
		free_probes(rf)
		rf.count = count
		rf.light = gpu.create_texture({label = "probes of reflections", width = size, height = size, layers = count * MIRROR_LAYERS, format = .RGBA16F, usage = {.Sampled, .Storage}})
		rf.around = gpu.create_texture({label = "probes of reflections", width = size, height = size, format = .RGBA16F, usage = {.Sampled, .Storage}, mips = true})
	}

	Ranked :: struct { probe: int, worth: f64 }
	ranks := make([dynamic]Ranked, context.temp_allocator)
	for &p, i in rf.probes {
		if worth := probe_worth(&p, camera, view.planes); worth > 0 do append(&ranks, Ranked{i + 1, worth})
		if p.off && p.state.slot > 0 {
			rf.owners[p.state.slot - 1] = 0
			p.state = {}
		}
	}
	slice.sort_by(ranks[:], proc(a, b: Ranked) -> bool { return a.worth > b.worth })
	if len(ranks) > count - 1 do resize(&ranks, count - 1)
	// A slot goes to somebody else only once they need it.
	if rf.job > 0 && rf.probes[rf.job - 1].off do rf.job = 0
	if rf.job == 0 {
		best := 0.0
		for rank in ranks {
			p := &rf.probes[rank.probe - 1]
			s := &p.state
			age := r.seconds - s.seconds
			urgency := 0.0
			turned := linalg.length(s.taken.sun - r.sun.direction)
			switch {
			case s.slot == 0: urgency = 1000
			case linalg.length(s.taken.eye - probe_eye(p)) > 0.01: urgency = 100
			case p.moving: urgency = 10 * (0.1 + age)
			case turned > 0.02: urgency = 20 * turned
			case (s.old || s.taken.plants != r.scatter.version) && age > 0.5: urgency = 1
			}
			if urgency * rank.worth > best do best, rf.job, rf.step = urgency * rank.worth, rank.probe, 0
		}
		if rf.job > 0 {
			p := &rf.probes[rf.job - 1]
			p.state.taken = {probe_eye(p), r.sun.direction, r.scatter.version}
		}
	}
	if rf.job > 0 && rf.step < 6 {
		v := &rf.views[rf.view_count]
		rf.view_count += 1
		probe_camera(v, rf.probes[rf.job - 1].state.taken.eye, rf.step, size)
	} else if rf.job == 0 && r.settings.terrain {
		// With nothing to do, look whether the ground around one of them has changed since.
		rf.watched = (rf.watched + 1) % (len(rf.probes) * 6)
		p := &rf.probes[rf.watched / 6]
		if p.state.slot > 0 {
			look: Side_View
			probe_camera(&look, p.state.taken.eye, rf.watched % 6, size)
			see_ground(r, view, &look, &rf.seen)
			if rf.seen.signature != p.state.grounds[rf.watched % 6] do p.state.old = true
		}
	}
	if rf.job > 0 do for rank in ranks do if rank.probe == rf.job do return
	if rf.job > 0 && rf.probes[rf.job - 1].state.slot == 0 do rf.job, rf.view_count = 0, rf.step < 6 ? rf.view_count - 1 : rf.view_count // no longer wanted
}

@(private)
see_ground :: proc(r: ^Renderer, view: ^planet.View, v: ^Side_View, out: ^planet.Casters) {
	box := planet.Caster_View{center = v.eye, planes = v.planes[:], reach = v.probe ? 8000 : 40_000}
	planet.collect_casters(&r.terrain.planet, view, &box, out)
}

// Chooses what to look at in this frame. Between planet.select and planet.load.
@(private)
reflections_plan :: proc(r: ^Renderer, view: ^planet.View, camera: Camera, tangent: [2]f64) {
	rf := &r.reflections
	rf.view_count = 0
	if !with_local(r) {
		if rf.planar.native != nil || rf.light.native != nil || rf.terrain.native != nil do reflections_free(rf)
		return
	}
	profile.zone("reflections plan")
	plan_mirrors(r, camera, tangent)
	plan_probes(r, view, camera)
	if r.settings.terrain do for &v in rf.views[:rf.view_count] {
		see_ground(r, view, &v, &v.ground)
		if v.probe do rf.probes[rf.job - 1].state.grounds[v.layer] = v.ground.signature
	}
}

// ---------------------------------------------------------------- drawing

@(private)
need_side :: proc(p: ^gpu.Render_Pipeline, shader: string, desc := gpu.Render_Pipeline_Desc{}) -> gpu.Render_Pipeline {
	if p.native == nil {
		d, ok := desc, false
		d.shader, d.vertex, d.fragment = shader, "vertex_main", "fragment_main"
		d.color, d.more_colors, d.depth = GBUFFER_COLORS, {GBUFFER_NORMALS}, .D32F
		if p^, ok = gpu.create_render_pipeline(d); !ok do panic("cannot load a shader for reflections")
	}
	return p^
}

@(private)
draw_side :: proc(r: ^Renderer, v: ^Side_View, usual: Frame_Constants, camera: [3]f64, air, shadows: gpu.Buffer_Slice) {
	rf := &r.reflections
	out := v.probe ? rf.around : rf.planar
	w, h := out.desc.width, out.desc.height
	t := &rf.targets[v.probe ? 1 : 0]
	fit(&t.colors, "sides", w, h, GBUFFER_COLORS, {.Sampled, .Target})
	fit(&t.normals, "sides", w, h, GBUFFER_NORMALS, {.Sampled, .Target})
	fit(&t.depth, "sides", w, h, .D32F, {.Sampled, .Target})

	from := v.eye - camera
	clip := [3]f64{v.clip.x, v.clip.y, v.clip.z}
	k := usual
	k.view_proj = v.view
	for i in ([3]int{0, 1, 3}) do k.view_proj[i, 3] -= f32(linalg.dot([3]f64{f64(v.view[i, 0]), f64(v.view[i, 1]), f64(v.view[i, 2])}, from))
	k.ray_x, k.ray_y, k.ray_z = vec4(v.rays[0], 0), vec4(v.rays[1], 0), vec4(v.rays[2], 0)
	k.view.w = f32(v.pixel)
	k.size = {u32(w), u32(h), 0, k.size.w}
	k.jitter = {0, 0, 0, 1}
	k.eye = vec4(from, 0)
	k.clip = vec4(clip, v.clip.w - linalg.dot(clip, from))
	frame := gpu.upload(&k)

	plants := r.settings.scatter
	if plants {
		if rf.selection.state.native == nil do selection_init(&rf.selection, r.scatter.models)
		scatter_look_from(&r.scatter, &rf.selection, v.planes, v.eye, camera, r.look_scale, v.probe ? 1 : 0, v.probe ? 0.5 : 0)
	}
	crowd := with_crowd(r.settings) && r.settings.crowd.count > 0
	if crowd do crowd_look_from(r, v.planes, v.eye, camera, v.probe)
	normals := [1]gpu.Texture{t.normals}
	gpu.begin_render(v.probe ? "probe" : "mirror", t.colors, t.depth, more_colors = normals[:])
	if with_things(r.settings) do things_draw(r, &v.things, .Side, need_side(&rf.things, "things_side", {depth_write = true}), frame, {})
	if crowd do crowd_draw(r, r.crowd.around, .Crowd_Side, need_side(&r.crowd.side, "crowd_side", {depth_write = true}), {}, frame)
	if plants do scatter_draw(r, &rf.selection, need_side(&rf.holes, "scatter_holes_side", {depth_write = true}), frame)
	if r.settings.terrain {
		p := need_side(&rf.terrain, r.terrain.material != nil ? "terrain_layers_side" : "terrain_side", {depth_write = true, cull = r.terrain.pipeline.cull})
		quarter := r.terrain.index_count / 4
		terrain_draw_patches(r, p, frame, v.ground.whole[:], 0, r.terrain.index_count)
		for q, i in v.ground.quarters do terrain_draw_patches(r, p, frame, q[:], i * quarter, quarter)
	}
	if plants do scatter_draw(r, &rf.selection, need_side(&rf.solid, "scatter_side", {depth_equal = true}), frame)
	gpu.end_render()

	side := [2][4]f32{k.clip, {f32(v.layer), f32(max(4, r.quality.march_steps / 4)), 0, 0}}
	weather, indirect := r.settings.weather, r.settings.indirect
	a := &r.atmosphere
	buffers: [dynamic; 8]gpu.Buffer_Slice
	textures: [dynamic; 20]gpu.Texture
	append(&buffers, frame, gpu.upload(&side), air, shadows, gpu.Buffer_Slice{buffer = r.sky_light.harmonics})
	maps := r.shadows.maps.native != nil ? r.shadows.maps : r.sky_light.mirror
	append(&textures, t.depth, t.colors, t.normals, maps, a.transmittance, a.multiple, a.irradiance, r.sky_light.mirror)
	if weather {
		append(&buffers, r.weather.constants)
		append(&textures, r.clouds.depths, r.weather.map_, r.clouds.detail)
	}
	if indirect {
		append(&buffers, r.indirect.constants)
		append(&textures, r.indirect.heights, r.indirect.probes[0], r.indirect.probes[1], r.indirect.probes[2])
	}
	append(&textures, out)
	if !v.probe do append(&textures, rf.planar_far)
	NAMES := [2][2][2]string {
		{{"side_light_planar", "side_light_planar_indirect"}, {"side_light_planar_weather", "side_light_planar_weather_indirect"}},
		{{"side_light", "side_light_indirect"}, {"side_light_weather", "side_light_weather_indirect"}},
	}
	p := need(v.probe ? &rf.light_probe : &rf.light_mirror, NAMES[int(v.probe)][int(weather)][int(indirect)], "light_side")
	gpu.begin_compute(v.probe ? "probe light" : "mirror light")
	gpu.dispatch(p, {buffers[:], textures[:], {r.sampler, r.tiling}}, {groups(w), groups(h), 1})
	gpu.end_compute()
}

@(private)
reflections_draw :: proc(r: ^Renderer, usual: Frame_Constants, camera: [3]f64, air, shadows: gpu.Buffer_Slice) {
	rf := &r.reflections
	if !with_local(r) do return
	profile.zone("reflections")
	mirrors := false
	for &v in rf.views[:rf.view_count] {
		draw_side(r, &v, usual, camera, air, shadows)
		mirrors ||= !v.probe
	}
	if mirrors do gpu.generate_mips(rf.planar)
	if rf.job == 0 do return

	// Six frames for the sides, three for the roughnesses; then everybody sees it.
	rf.step += 1
	if rf.step <= 6 {
		if rf.step == 6 do gpu.generate_mips(rf.around)
		return
	}
	size := groups(rf.light.desc.width)
	gpu.begin_compute("probe blur")
	for layer in (rf.step - 7) * 2 ..< (rf.step - 6) * 2 {
		k := [4]f32{f32(layer), f32(r.quality.mirror_samples), f32(rf.spare), 0}
		gpu.dispatch(need(&rf.blur, "probe_blur", "blur_probe"), {{gpu.upload(&k)}, {rf.around, rf.light}, {r.tiling}}, {size, size, 1})
	}
	gpu.end_compute()
	if rf.step < 9 do return

	s := &rf.probes[rf.job - 1].state
	done := rf.spare
	next := s.slot - 1
	if next < 0 {
		// Whoever matters least gives up a slot.
		s.shown = r.seconds
		least := math.INF_F64
		for owner, i in rf.owners[:rf.count] {
			if i == done do continue
			worth := owner == 0 ? -1.0 : probe_worth(&rf.probes[owner - 1], r.camera, {})
			if worth < least do least, next = worth, i
		}
		if owner := rf.owners[next]; owner > 0 do rf.probes[owner - 1].state = {}
	}
	rf.owners[next] = 0
	rf.owners[done] = rf.job
	rf.spare = next
	s.slot, s.seconds, s.old = done + 1, r.seconds, false
	rf.job = 0
}

// What the lighting needs to know. After reflections_draw.
@(private)
reflections_constants :: proc(r: ^Renderer, camera: [3]f64) -> gpu.Buffer_Slice {
	rf := &r.reflections
	k: Reflections_Constants
	for &slot, i in rf.slots {
		if !slot.drawn {
			k.planar[i].middle.w = -1e30 // mirrors nothing
			continue
		}
		m := &rf.mirrors[slot.mirror - 1]
		at := m.place - camera
		up := m.size.x > 0 ? m.up : {}
		k.planar[i] = {
			view_proj = slot.view,
			eye    = vec4(slot.eye - camera, slot.per_radian),
			plane  = vec4(m.normal, -linalg.dot(m.normal, at)),
			right  = vec4(m.size.x > 0 ? linalg.normalize(linalg.cross(m.up, m.normal)) : {}, m.size.x),
			up     = vec4(up, m.size.y),
			middle = vec4(at, 0.01 + m.waves),
		}
		k.count.x = i32(i) + 1
	}
	order: [dynamic; 256]int
	for &p, i in rf.probes do if p.state.slot > 0 && !p.off && len(order) < cap(order) do append(&order, i)
	context.user_ptr = rf
	slice.sort_by(order[:], proc(a, b: int) -> bool {
		rf := (^Local_Reflections)(context.user_ptr)
		p, q := &rf.probes[a], &rf.probes[b]
		return p.priority != q.priority ? p.priority > q.priority : probe_radius(p) < probe_radius(q)
	})
	for i in order[:min(len(order), MAX_PROBES)] {
		p := &rf.probes[i]
		m := linalg.matrix3_from_quaternion(p.turn == {} ? 1 : p.turn)
		size := p.ball ? [3]f64{p.size.x, p.size.x, p.size.x} : p.size
		k.probes[k.count.y] = {
			x = vec4(m[0], size.x), y = vec4(m[1], size.y), z = vec4(m[2], size.z),
			middle = vec4(p.place - camera, p.fade),
			eye    = vec4(p.state.taken.eye - camera, f64(p.state.slot - 1)),
			info   = {p.ball ? 1 : 0, f32(clamp((r.seconds - p.state.shown) * 2, 0, 1)), 0, 0},
		}
		k.count.y += 1
	}
	return gpu.upload(&k)
}

// Probes that still wait for their first picture.
probes_pending :: proc(r: ^Renderer) -> (n: int) {
	if !r.settings.outdoors do return
	for p in r.reflections.probes do n += int(!p.off && p.state.slot == 0)
	return max(0, min(n, max(r.reflections.count - 1, 1) - (len(r.reflections.probes) - n)))
}
