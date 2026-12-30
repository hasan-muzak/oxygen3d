package render

import "../gpu"
import "../material"
import "../profile"
import "core:math/linalg"
import "core:slice"

// What a view sees of a crowd. The GPU goes through it, or the CPU with the same rules, to compare the two.
//
// The picture is drawn in two steps when things may hide each other: first who was seen in the last frame, which hides
// most of the rest; then, asked with the depth of this very frame, whoever else is not hidden. So nothing is ever missing because of an
// old depth, also after a jump.

Crowd_Way :: enum {
	GPU,
	CPU, // looks at every member in turn, for comparison and for finding mistakes
}

// Whether to ask what is hidden behind something. Both give the same picture. It pays where very much is hidden; elsewhere another look
// at the depth and another pass cost more than they save.
Hidden_Things :: enum {
	Auto,    // tries the other way for a few frames every now and then
	Draw,
	Leave_Out,
}

// May change from frame to frame.
Crowd_Look :: struct {
	way:        Crowd_Way,
	error:      f64, // pixels of the picture that a coarser level may be off
	smallest:   f64, // pixels; what is thinner fades away. 0 keeps everything
	hidden:     Hidden_Things,
	shadow_error: f64, // times the error that may show, for shadows
	side_error: f64, // the same in mirrors and probes
	early:      bool, // choose beside the last frame instead of after it
	frozen:     bool, // what is seen stays what it was, to look at it from elsewhere
}

DEFAULT_CROWD_LOOK :: Crowd_Look{error = 1, smallest = 0.5, early = true, shadow_error = 2, side_error = 2}

// Of the picture, some frames ago.
Crowd_Numbers :: struct {
	triangles: int,
	drawn:   int, // things that change over between two levels count twice
	late:    int, // of them in the second step
	outside, hidden, small: int, // members, by what turned them down. Chunks that were turned down count with all their places
	chunks:  int, // that were looked into
	lost:    int, // no room; there will be in the next frames
}

@(private)
Crowd_View :: struct {
	state, list, arguments: gpu.Buffer, // what draws read
	room, lots: int,
	// From the CPU instead, in this frame.
	by_cpu:    bool,
	cpu_state, cpu_list: gpu.Buffer_Slice,
	cpu_arguments: [gpu.FRAMES_IN_FLIGHT + 1]gpu.Buffer,
	turn:      int,
	used:      int, // in this frame, counted from 1
	busy:      bool, // a frame in flight may still read it, so nothing may be written early
}

// Only used while choosing.
@(private)
Crowd_Work :: struct {
	chosen, found: gpu.Buffer,
	chosen_room, found_room: int,
}

@(private)
HEARD :: gpu.FRAMES_IN_FLIGHT + 1

@(private)
Crowd_Draw :: struct {
	apply, tell: gpu.Compute_Pipeline,
	start, chunks, places, arrange, sort: [2]gpu.Compute_Pipeline, // without and with asking the depth
	shrink:   gpu.Compute_Pipeline,
	solid, fading, shadow, side: gpu.Render_Pipeline,
	eye:      gpu.Buffer_Slice, // of this frame
	// A view gets buffers that no frame in flight uses. With the same ones again, choosing for a frame would have to wait until the last
	// draw of the frame before has read them, and the GPU would stand still in between.
	views:    [dynamic; 48]Crowd_View,
	picture, late, sun, around: ^Crowd_View, // of this frame, or chosen last
	work:     [2]Crowd_Work, // for all views; the second for what is chosen early
	seen:     [gpu.FRAMES_IN_FLIGHT + 1]gpu.Buffer, // one for each frame, so an old one can be read while a new one is written
	seen_room: int,
	seen_last: int, // written last
	seen_read: int, // by this frame, in both steps
	farthest: gpu.Texture,
	levels:   [14]gpu.Texture,
	level_count: int,
	told:     gpu.Buffer, // two views for each frame on its way
	frame:    int,
	numbers:  Crowd_Numbers,
	asking:   bool, // for what is hidden, in this frame
	asked:    [HEARD]bool, // in the last frames
	pays:     bool, // as far as the last trial says
	load:     [2]int, // of a frame without and with asking, see crowd_decide
	room:     int, // members a view can hold
	stopped:  Maybe(Crowd_Stop), // the look that is kept
	moving_cascade: bool,
}

@(private)
Crowd_Stop :: struct {
	look: Crowd_Select,
	eye:  Crowd_Eye,
}

// Must match Look in shaders/crowd_select.slang.
@(private)
Crowd_Select :: struct {
	planes: [6][4]f32,
	info:   [4]f32,
	sizes:  [4]f32,
	kinds:  [4]u32,
}

@(private)
crowd_init :: proc(d: ^Crowd_Draw, s: Settings) -> bool {
	d.apply = gpu.create_compute_pipeline("crowd_apply", "apply", {64, 1, 1}) or_return
	d.tell = gpu.create_compute_pipeline("crowd_tell", "tell", {1, 1, 1}) or_return
	for shader, i in ([2]string{"crowd_select", "crowd_select_late"}) {
		d.start[i] = gpu.create_compute_pipeline(shader, "start", {64, 1, 1}) or_return
		d.chunks[i] = gpu.create_compute_pipeline(shader, "look_at_chunks", {64, 1, 1}) or_return
		d.places[i] = gpu.create_compute_pipeline(shader, "look_at_places", {64, 1, 1}) or_return
		d.arrange[i] = gpu.create_compute_pipeline(shader, "arrange", {1, 1, 1}) or_return
		d.sort[i] = gpu.create_compute_pipeline(shader, "sort", {64, 1, 1}) or_return
	}
	d.shrink = gpu.create_compute_pipeline("farthest", "shrink", {8, 8, 1}) or_return
	if s.shadows do d.shadow = gpu.create_render_pipeline({shader = "crowd_shadow", vertex = "vertex_main", depth = .D32F, depth_write = true, depth_clamp = true}) or_return
	d.told = gpu.create_buffer("crowd numbers", HEARD * 2 * CROWD_STATS * 4, true)
	d.room = 1 << 16
	return crowd_pipelines(d, s)
}

@(private)
crowd_pipelines :: proc(d: ^Crowd_Draw, s: Settings) -> bool {
	gpu.destroy_render_pipeline(&d.solid)
	gpu.destroy_render_pipeline(&d.fading)
	targets := [2]gpu.Format{GBUFFER_NORMALS, MOVED}
	moving := with_moving(s)
	desc := gpu.Render_Pipeline_Desc {
		shader = moving ? "crowd_moving" : "crowd", vertex = "vertex_main", fragment = "fragment_main",
		color = GBUFFER_COLORS, more_colors = targets[:moving ? 2 : 1], depth = .D32F, depth_write = true,
	}
	d.solid = gpu.create_render_pipeline(desc) or_return
	desc.shader = moving ? "crowd_moving_fade" : "crowd_fade"
	d.fading = gpu.create_render_pipeline(desc) or_return
	return true
}

@(private)
crowd_free_view :: proc(d: ^Crowd_Draw) -> ^Crowd_View {
	oldest := 0
	for v, i in d.views do if v.used < d.views[oldest].used do oldest = i
	busy := len(d.views) == 0 || d.views[oldest].used > d.frame - gpu.FRAMES_IN_FLIGHT
	if busy && len(d.views) < cap(d.views) {
		append(&d.views, Crowd_View{})
		oldest, busy = len(d.views) - 1, false
	}
	d.views[oldest].busy = busy
	d.views[oldest].used = d.frame
	return &d.views[oldest]
}

// Whether changes and choices can run beside the frames that are still drawn. All of them then follow each other on the second queue,
// so not until every frame that did it otherwise is finished.
@(private)
crowd_early :: proc(r: ^Renderer) -> bool {
	return r.crowd_look.early && r.settings.crowd.copied > gpu.FRAMES_IN_FLIGHT
}

@(private)
crowd_view_destroy :: proc(v: ^Crowd_View) {
	for b in ([]^gpu.Buffer{&v.state, &v.list, &v.arguments}) do gpu.destroy_buffer(b)
	for &b in v.cpu_arguments do gpu.destroy_buffer(&b)
	v^ = {}
}

@(private)
crowd_free_depth :: proc(d: ^Crowd_Draw) {
	for &t in d.levels do gpu.destroy_view(&t)
	gpu.destroy_texture(&d.farthest)
}

@(private)
crowd_destroy :: proc(d: ^Crowd_Draw) {
	for p in ([]^gpu.Compute_Pipeline{&d.apply, &d.tell, &d.shrink}) do gpu.destroy_compute_pipeline(p)
	for list in ([]^[2]gpu.Compute_Pipeline{&d.start, &d.chunks, &d.places, &d.arrange, &d.sort}) do for &p in list do gpu.destroy_compute_pipeline(&p)
	for p in ([]^gpu.Render_Pipeline{&d.solid, &d.fading, &d.shadow, &d.side}) do gpu.destroy_render_pipeline(p)
	for &v in d.views do crowd_view_destroy(&v)
	for &w in d.work {
		gpu.destroy_buffer(&w.chosen)
		gpu.destroy_buffer(&w.found)
	}
	for &b in d.seen do gpu.destroy_buffer(&b)
	gpu.destroy_buffer(&d.told)
	crowd_free_depth(d)
	d^ = {}
}

// Reads the numbers of a frame that is finished for certain, so nothing waits. A view that was too small gets more room.
@(private)
crowd_hear :: proc(d: ^Crowd_Draw) {
	d.frame += 1
	if d.frame <= HEARD do return
	words := ([^]u32)(d.told.mapped)[(d.frame % HEARD) * 2 * CROWD_STATS:][:2 * CROWD_STATS]
	first, late := words[:CROWD_STATS], words[CROWD_STATS:]
	n := &d.numbers
	last := late[7] + late[9] + late[10] > 0 ? late : first // the second step saw all of it, the first only a part
	n^ = {
		triangles = int(first[12] + late[12]), drawn = int(first[0] + late[0]), late = int(late[0]), outside = int(last[9]), hidden = int(last[10]), small = int(last[11]), chunks = int(last[7]),
		lost = max(0, int(first[0]) - d.room) + max(0, int(late[0]) - d.room),
	}
	d.load[int(d.asked[d.frame % HEARD])] = n.triangles + 60 * n.drawn
	if most := max(int(first[0]), int(late[0])); most > d.room do d.room = most + most / 4
	profile.counter("crowd drawn", f64(n.drawn))
	profile.counter("crowd hidden", f64(n.hidden))
	profile.counter("crowd outside", f64(n.outside))
	for &w in words do w = 0
}

// Whether this frame asks what is hidden. Every 128 frames the other way gets eight frames to show what it draws.
//
// On an Apple M4, a million triangles and 17,000 things take about the same 0.15 ms, and asking costs what 2.5 million triangles do.
@(private)
crowd_decide :: proc(r: ^Renderer) {
	TRIAL, PERIOD :: 8 + HEARD, 128
	d := &r.crowd
	at := d.frame % PERIOD
	if at == TRIAL do d.pays = d.load[0] - d.load[1] > (d.pays ? 1_500_000 : 2_500_000)
	switch r.crowd_look.hidden {
	case .Auto:      d.asking = at < 8 ? !d.pays : d.pays
	case .Draw:      d.asking = false
	case .Leave_Out: d.asking = true
	}
	d.asking &&= r.crowd_look.way == .GPU && !r.crowd_look.frozen
	d.asked[d.frame % HEARD] = d.asking
}

@(private)
crowd_view_fit :: proc(v: ^Crowd_View, w: ^Crowd_Work, d: ^Crowd_Draw, c: ^Crowd) {
	if v.state.native == nil do v.state = gpu.create_buffer("crowd view", CROWD_STATE * 4, false)
	if w.chosen_room < c.on_gpu.room {
		w.chosen_room = c.on_gpu.room
		gpu.destroy_buffer(&w.chosen)
		w.chosen = gpu.create_buffer("crowd view", w.chosen_room * 4, false)
	}
	if w.found_room < d.room {
		w.found_room = d.room
		gpu.destroy_buffer(&w.found)
		w.found = gpu.create_buffer("crowd view", w.found_room * 8, false)
	}
	if v.room < d.room {
		v.room = d.room
		gpu.destroy_buffer(&v.list)
		v.list = gpu.create_buffer("crowd view", v.room * 8, false)
	}
	if v.lots < len(c.lots) {
		v.lots = len(c.lots)
		gpu.destroy_buffer(&v.arguments)
		v.arguments = gpu.create_buffer("crowd view", v.lots * 2 * size_of(gpu.Draw_Arguments), false)
	}
}

@(private)
crowd_choose :: proc(r: ^Renderer, v: ^Crowd_View, look: Crowd_Select, eye: Crowd_Eye, name: string, frame := gpu.Buffer_Slice{}, told := -1, early := false) {
	d, c := &r.crowd, r.settings.crowd
	look, eye := look, eye
	soon := early && !v.busy
	if d.seen_room < c.on_gpu.room {
		d.seen_room = c.on_gpu.room
		for &b in d.seen {
			gpu.destroy_buffer(&b)
			b = gpu.create_buffer("crowd view", d.seen_room * 8, false) // whatever is in it: both steps read the same
		}
	}
	w := &d.work[int(soon)]
	crowd_view_fit(v, w, d, c)
	look.sizes.x = f32(v.room)
	v.by_cpu = r.crowd_look.way == .CPU
	if v.by_cpu {
		crowd_choose_by_cpu(c, v, look, eye)
		return
	}
	late := frame.buffer.native != nil
	i := int(late)
	buffers: [dynamic; 15]gpu.Buffer_Slice
	append(&buffers, gpu.upload(&look), gpu.upload(&eye), whole(c.on_gpu.chunks), whole(c.on_gpu.placed), whole(c.shape_table), whole(c.flock_table), whole(c.lot_table))
	append(&buffers, whole(v.state), whole(w.chosen), whole(w.found), whole(v.list), whole(v.arguments), whole(d.seen[d.seen_read]), whole(d.seen[(d.seen_last + 1) % len(d.seen)]))
	if late do append(&buffers, frame)
	textures := [1]gpu.Texture{d.farthest}
	b := gpu.Bindings{buffers = buffers[:], textures = textures[:late ? 1 : 0]}
	if soon do gpu.begin_early()
	defer if soon do gpu.end_early()
	gpu.begin_compute(name)
	gpu.dispatch(d.start[i], b, {(CROWD_STATE + 63) / 64, 1, 1})
	gpu.dispatch(d.chunks[i], b, {(len(c.chunks) + 63) / 64, 1, 1})
	gpu.dispatch_indirect(d.places[i], b, {v.state, (3 * MAX_LOTS + 4) * 4})
	gpu.dispatch(d.arrange[i], b, {1, 1, 1})
	gpu.dispatch_indirect(d.sort[i], b, {v.state, (3 * MAX_LOTS + 1) * 4})
	if told >= 0 {
		k := [4]u32{u32(((d.frame % HEARD) * 2 + told) * CROWD_STATS), 0, 0, 0}
		gpu.dispatch(d.tell, {buffers = {gpu.upload(&k), whole(v.state), whole(d.told)}}, {1, 1, 1})
	}
	gpu.end_compute()
}

// The same rules as in crowd_select.slang, one member after the other.
@(private)
crowd_choose_by_cpu :: proc(c: ^Crowd, v: ^Crowd_View, look: Crowd_Select, eye: Crowd_Eye) {
	profile.zone("crowd by CPU")
	found := make([dynamic][2]u32, context.temp_allocator)
	crowd_look_at_all(c, look, eye, &found)
	state := make([]u32, CROWD_STATE, context.temp_allocator)
	if len(found) > 1_000_000 do resize(&found, 1_000_000) // eight megabytes of the upload ring
	for f in found do state[f.y & 0xffff] += 1
	sum := u32(0)
	for i in 0 ..< MAX_LOTS {
		state[MAX_LOTS + i] = sum
		sum += state[i]
	}
	list := make([][2]u32, max(len(found), 1), context.temp_allocator)
	for f in found {
		lot := f.y & 0xffff
		list[state[MAX_LOTS + lot] + state[2 * MAX_LOTS + lot]] = {f.x, f.y >> 16}
		state[2 * MAX_LOTS + lot] += 1
	}
	v.turn = (v.turn + 1) % len(v.cpu_arguments)
	a := &v.cpu_arguments[v.turn]
	if a.size < len(c.lots) * 2 * size_of(gpu.Draw_Arguments) {
		gpu.destroy_buffer(a)
		a^ = gpu.create_buffer("crowd view", len(c.lots) * 2 * size_of(gpu.Draw_Arguments), true)
	}
	draws := ([^]gpu.Draw_Arguments)(a.mapped)
	for l, i in c.lots do for fading in 0 ..< 2 {
		draws[fading * len(c.lots) + i] = {indices = l.index_count, instances = state[int(l.lot) + fading * MAX_LOTS / 2], first_index = l.first_index}
	}
	v.cpu_state, v.cpu_list = gpu.upload_slice(state), gpu.upload_slice(list)
}

// Place, then lot and fade.
@(private)
crowd_look_at_all :: proc(c: ^Crowd, look: Crowd_Select, eye: Crowd_Eye, found: ^[dynamic][2]u32) {
	from :: proc(cell: [3]i32, at: [3]f32, eye: Crowd_Eye) -> [3]f32 {
		d := cell - eye.cell.xyz
		return {f32(d.x), f32(d.y), f32(d.z)} * CELL + (at - eye.spot.xyz)
	}
	may_stand :: proc(look: Crowd_Select, error, distance: f32) -> f32 {
		share := error / max(look.info.z, look.info.y * look.sizes.z * distance / look.info.x)
		return look.kinds.z != 0 ? (share < 1 ? 1 : 0) : clamp((1 - share) / 0.15, 0, 1)
	}
	emit :: proc(found: ^[dynamic][2]u32, place: int, lot: u32, fade: f32, holes: bool) {
		append(found, [2]u32{u32(place), lot | (u32(clamp(fade, 0, 1) * 255 + 0.5) | (holes ? 256 : 0)) << 16})
	}
	next: for p, place in c.places {
		if p.kind & 4095 == 0 || p.kind & look.kinds.x != look.kinds.x || p.kind & look.kinds.y != 0 do continue
		s := &c.shapes[(p.kind & 4095) - 1]
		stretch := [3]f32{f32(p.wide.x), f32(p.wide.y), f32(p.wide.z)}
		size := max(abs(stretch.x), abs(stretch.y), abs(stretch.z))
		radius := s.ball.w * size
		q := linalg.normalize(quaternion(x = f32(p.turn.x) / 32767, y = f32(p.turn.y) / 32767, z = f32(p.turn.z) / 32767, w = f32(p.turn.w) / 32767))
		middle := from(c.chunks[place / CHUNK].cell, p.at + linalg.quaternion_mul_vector3(q, s.ball.xyz * stretch), eye)
		far := radius + linalg.length(middle) * look.sizes.w
		for plane in look.planes do if linalg.dot(plane.xyz, middle) + plane.w < -far do continue next
		distance := max(linalg.length(middle) - radius, 0.05)
		shown := look.info.w > 0 ? clamp(2 * radius / distance * look.info.x / look.info.w - 1, 0, 1) : 1
		if s.reach > 0 do shown *= clamp((s.reach - distance) / (0.1 * s.reach), 0, 1)
		if radius * 2 < look.sizes.y do shown = 0
		if look.kinds.z != 0 do shown = shown > 0.5 ? 1 : 0
		stands := p.kind & (1 << 15) != 0
		if p.flock != 0 {
			g := &c.flocks[p.flock - 1]
			together := may_stand(look, g.error, max(linalg.length(from(g.cell, g.middle, eye)) - g.radius, 0.05))
			shown *= stands ? together : 1 - together
		}
		if shown <= 0 do continue
		for level := int(s.levels) - 1; level >= 0; level -= 1 {
			share := level == 0 ? 1 : may_stand(look, s.errors[level] * size, distance)
			if share <= 0 do continue
			lot := s.first + u32(level)
			switch {
			case share >= 1 && shown >= 1: emit(found, place, lot, 1, false)
			case share >= 1:               emit(found, place, lot + MAX_LOTS / 2, shown, stands)
			case:
				emit(found, place, lot + MAX_LOTS / 2, share * shown, true)
				emit(found, place, lot - 1 + MAX_LOTS / 2, (1 - share) * shown, false)
			}
			break
		}
	}
}

// ---------------------------------------------------------------- the picture

@(private)
crowd_height :: proc(r: ^Renderer) -> f64 {
	return f64(r.scene.desc.height) / f64(r.scale)
}

// Chooses for the picture. After crowd_update.
@(private)
crowd_look :: proc(r: ^Renderer, planes: [5][3]f64) {
	d, k, c := &r.crowd, r.crowd_look, r.settings.crowd
	pixels := r.look_scale * crowd_height(r)
	look := Crowd_Select {
		info  = {f32(pixels), f32(max(k.error, 0.01)), 0, f32(k.smallest)},
		sizes = {0, 0, 1, f32(1.5 / pixels)},
		kinds = {0, 0, 0, crowd_asks_depth(r) ? 1 : 0},
	}
	for p, i in planes do look.planes[i] = vec4(p, 0)
	look.planes[5] = {0, 0, 0, 1e9}
	// Early, only with what was seen in a frame that is finished for certain.
	early := crowd_early(r)
	d.picture = crowd_free_view(d)
	d.seen_read = (d.seen_last + (early && !k.frozen ? len(d.seen) + 1 - gpu.FRAMES_IN_FLIGHT : 0)) % len(d.seen)
	if !k.frozen do d.stopped = nil
	else {
		if d.stopped == nil {
			// Whoever was seen last stays, since nobody asks the depth any more.
			look.kinds.w = d.asked[(d.frame + HEARD - 1) % HEARD] ? 1 : 0
			d.stopped = Crowd_Stop{look, c.eye}
		}
		s := d.stopped.?
		crowd_choose(r, d.picture, s.look, s.eye, "crowd look", told = 0, early = early)
		return
	}
	crowd_choose(r, d.picture, look, c.eye, "crowd look", told = 0, early = early)
}

@(private)
crowd_asks_depth :: proc(r: ^Renderer) -> bool {
	return with_crowd(r.settings) && r.crowd.asking
}

@(private)
// `special`: only what goes into the pass for special surfaces, or only the rest.
crowd_draw :: proc(r: ^Renderer, v: ^Crowd_View, pass: material.Pass, solid, fading: gpu.Render_Pipeline, frame: gpu.Buffer_Slice, view := gpu.Buffer_Slice{}, special := false) {
	c, d := r.settings.crowd, &r.crowd
	if len(c.lots) == 0 || len(c.chunks) == 0 do return
	buffers: [dynamic; 12]gpu.Buffer_Slice
	append(&buffers, frame)
	if view.buffer.native != nil do append(&buffers, view)
	append(&buffers, whole(c.vertices), d.eye, whole(c.on_gpu.chunks), whole(c.on_gpu.placed), whole(c.on_gpu.before), whole(c.on_gpu.paints))
	append(&buffers, v.by_cpu ? v.cpu_state : whole(v.state), v.by_cpu ? v.cpu_list : whole(v.list), whole(c.lot_table))
	arguments := v.by_cpu ? v.cpu_arguments[v.turn] : v.arguments
	if crowd_has_materials(r) {
		crowd_draw_materials(r, buffers[:], arguments, pass, solid, fading, special)
		return
	}
	if special do return
	gpu.draw_indirect(solid, {buffers = buffers[:]}, c.indices, arguments, 0, len(c.lots), size_of(Lot))
	if fading.native != nil do gpu.draw_indirect(fading, {buffers = buffers[:]}, c.indices, arguments, len(c.lots), len(c.lots), size_of(Lot))
}

// The second step: who else is to be seen, now that most of what hides something is drawn.
@(private)
crowd_draw_late :: proc(r: ^Renderer, planes: [5][3]f64, frame: gpu.Buffer_Slice, targets: []gpu.Texture) {
	d := &r.crowd
	w, h := max(1, r.depth.desc.width / 2), max(1, r.depth.desc.height / 2)
	if d.farthest.desc.width != w || d.farthest.desc.height != h {
		crowd_free_depth(d)
		d.farthest = gpu.create_texture({label = "farthest depth", width = w, height = h, format = .R32F, usage = {.Sampled, .Storage}, mips = true})
		d.level_count = 0
		for i in 0 ..< len(d.levels) {
			if max(w, h) >> uint(i) == 0 do break
			d.levels[i] = gpu.create_mip_view(d.farthest, i)
			d.level_count += 1
		}
	}
	gpu.begin_compute("farthest depth")
	below := r.depth
	for level in d.levels[:d.level_count] {
		k := [4]u32{u32(below.desc.width), u32(below.desc.height), 0, 0}
		gpu.dispatch(d.shrink, {{gpu.upload(&k)}, {below, level}, {r.sampler}}, {groups(level.desc.width), groups(level.desc.height), 1})
		below = level
	}
	gpu.end_compute()
	pixels := r.look_scale * crowd_height(r)
	look := Crowd_Select {
		info  = {f32(pixels), f32(max(r.crowd_look.error, 0.01)), 0, f32(r.crowd_look.smallest)},
		sizes = {0, 0, 1, f32(1.5 / pixels)},
	}
	for p, i in planes do look.planes[i] = vec4(p, 0)
	look.planes[5] = {0, 0, 0, 1e9}
	d.late = crowd_free_view(d)
	crowd_choose(r, d.late, look, r.settings.crowd.eye, "crowd look again", frame, 1)
	d.seen_last = (d.seen_last + 1) % len(d.seen)
	gpu.begin_render("scene again", r.lighting.colors, r.depth, load = .Keep, more_colors = targets, keep_depth = true)
	crowd_draw(r, d.late, r.temporal.moving ? .Crowd_Moving : .Crowd_Solid, d.solid, d.fading, frame)
	gpu.end_render()
}

// ---------------------------------------------------------------- shadows, mirrors and probes

// Chooses for a shadow map. `moving`: only those that move, for the map that is drawn in every frame; otherwise only the others.
@(private)
crowd_look_from_sun :: proc(r: ^Renderer, map_: ^Cascade, camera: [3]f64, texel: f64, moving: bool) {
	d := camera - map_.center
	k := r.crowd_look
	look := Crowd_Select {
		info   = {f32(r.look_scale * crowd_height(r)), f32(max(k.error, 0.01)), f32(texel * 0.5), 0},
		sizes  = {0, f32(texel), f32(k.shadow_error), 0},
		kinds  = {moving ? 1 << 14 : 0, 1 << 12 | (moving ? 0 : 1 << 14), 1, 0},
	}
	look.planes = {
		vec4(map_.right, map_.radius + linalg.dot(d, map_.right)), vec4(-map_.right, map_.radius - linalg.dot(d, map_.right)),
		vec4(map_.up, map_.radius + linalg.dot(d, map_.up)), vec4(-map_.up, map_.radius - linalg.dot(d, map_.up)),
		{0, 0, 0, 1e9}, {0, 0, 0, 1e9},
	}
	r.crowd.sun = crowd_free_view(&r.crowd)
	crowd_choose(r, r.crowd.sun, look, r.settings.crowd.eye, "crowd in the sun", early = crowd_early(r))
}

// Chooses for a mirror or a side of a probe, whose planes lie around `eye`.
@(private)
crowd_look_from :: proc(r: ^Renderer, planes: [6][4]f64, eye, camera: [3]f64, probe: bool) {
	k := r.crowd_look
	look := Crowd_Select {
		info  = {f32(r.look_scale * crowd_height(r)), f32(max(k.error, 0.01)), 0, 0},
		sizes = {0, probe ? 0.3 : 0, f32(k.side_error) * (probe ? 2 : 1), 0},
		kinds = {0, probe ? 1 << 13 : 0, 1, 0},
	}
	for p, i in planes do look.planes[i] = p == {} ? {0, 0, 0, 1e9} : vec4(p.xyz, p.w + linalg.dot(p.xyz, camera - eye))
	r.crowd.around = crowd_free_view(&r.crowd)
	crowd_choose(r, r.crowd.around, look, r.settings.crowd.eye, "crowd in mirrors", early = crowd_early(r))
}

// What the last picture drew.
Crowd_Count :: struct {
	drawn, triangles: int,
	levels: [MAX_CROWD_LEVELS]int, // things that change over between two count in both
}

// Waits for the GPU and copies, so it is for tests and tools.
crowd_count :: proc(r: ^Renderer) -> (n: Crowd_Count) {
	d, c := &r.crowd, r.settings.crowd
	if c == nil || len(c.lots) == 0 do return
	gpu.wait_idle()
	for v in ([]^Crowd_View{d.picture, d.late}) {
		if v == nil || (v == d.late && !crowd_asks_depth(r)) do continue
		bytes: []byte
		draws: [^]gpu.Draw_Arguments
		if v.by_cpu do draws = ([^]gpu.Draw_Arguments)(v.cpu_arguments[v.turn].mapped)
		else if v.arguments.native != nil {
			bytes = gpu.fetch_buffer(v.arguments, v.arguments.size)
			draws = ([^]gpu.Draw_Arguments)(raw_data(bytes))
		} else do continue
		defer delete(bytes)
		for s in c.shapes do for level in 0 ..< int(s.levels) do for fading in 0 ..< 2 {
			a := draws[int(s.first) + level + fading * len(c.lots)]
			n.drawn += int(a.instances)
			n.triangles += int(a.instances) * int(a.indices) / 3
			n.levels[level] += int(a.instances)
		}
	}
	return
}

// What the first step chose for the last picture, sorted: place, then lot and fade. Waits for the GPU, for tests.
crowd_list :: proc(r: ^Renderer, allocator := context.allocator) -> [][2]u32 {
	v, c := r.crowd.picture, r.settings.crowd
	gpu.wait_idle()
	state, list: []byte
	if v.by_cpu do state, list = v.cpu_state.buffer.mapped[v.cpu_state.offset:][:CROWD_STATE * 4], v.cpu_list.buffer.mapped[v.cpu_list.offset:][:v.cpu_list.buffer.size - v.cpu_list.offset]
	else do state, list = gpu.fetch_buffer(v.state, v.state.size), gpu.fetch_buffer(v.list, v.list.size)
	defer if !v.by_cpu { delete(state); delete(list) }
	words, pairs := ([^]u32)(raw_data(state)), ([^][2]u32)(raw_data(list))
	out := make([dynamic][2]u32, allocator)
	for l in c.lots do for fading in 0 ..< u32(2) {
		lot := l.lot + fading * MAX_LOTS / 2
		for i in 0 ..< words[lot] {
			e := pairs[words[MAX_LOTS + lot] + i]
			append(&out, [2]u32{e.x, lot | e.y << 16})
		}
	}
	slice.sort_by(out[:], proc(a, b: [2]u32) -> bool { return a.x != b.x ? a.x < b.x : a.y < b.y })
	return out[:]
}

// Whether the GPU holds what the CPU thinks it holds. Waits for it, for tests.
crowd_agrees :: proc(r: ^Renderer) -> bool {
	c := r.settings.crowd
	gpu.wait_idle()
	placed := gpu.fetch_buffer(c.on_gpu.placed, len(c.places) * size_of(Placed))
	paints := gpu.fetch_buffer(c.on_gpu.paints, len(c.paints) * size_of(Paint))
	chunks := gpu.fetch_buffer(c.on_gpu.chunks, len(c.chunks) * size_of(Chunk))
	defer { delete(placed); delete(paints); delete(chunks) }
	for p, i in c.places {
		q := ([^]Placed)(raw_data(placed))[i]
		if q.kind != p.kind || (p.kind != 0 && (q != p || ([^]Paint)(raw_data(paints))[i] != c.paints[i])) do return false
	}
	for k, i in c.chunks do if ([^]Chunk)(raw_data(chunks))[i] != k.record do return false
	return true
}
