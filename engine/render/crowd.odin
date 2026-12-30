package render

import "../gpu"
import "../profile"
import "core:math"
import "core:math/linalg"

// Many stiff things: stones, houses, crates, machines, up to millions of them. Their places stay on the GPU, which finds out in every
// frame what is seen, how fine it has to be, and what to draw. The CPU only sends what changed. Things that bend or
// change their shape belong into Things, whose bodies the CPU looks at one by one.
//
// Places lie in chunks of 64 from the same cell of space, so most of a large world is turned down by the chunk.

// These match shaders/crowd_common.slang.
@(private)
CHUNK :: 64
@(private)
CELL :: 64.0
@(private)
MAX_LOTS :: 1024
@(private)
CROWD_STATE :: 3 * MAX_LOTS + 16
@(private)
CROWD_STATS :: 13
MAX_CROWD_LEVELS :: 8
MAX_CROWD_SHAPES :: 4095

Crowd_Flag :: enum u32 {
	No_Shadow = 12,
	No_Probe  = 13, // left out of the pictures of probes
	Moves     = 14, // often: its shadow is drawn in every frame, and its movement is known to the filters over time
	Stands_For_All = 15, // of its group, from far away; also in shadows and mirrors, whatever its other flags say
}
Crowd_Flags :: bit_set[Crowd_Flag; u32]

@(private)
Chunk :: struct {
	cell:   [3]i32,
	used:   u32,
	middle: [3]f32,
	radius: f32,
}

@(private)
Placed :: struct {
	at:   [3]f32,
	kind: u32,
	turn: [4]i16,
	wide: [3]f16,
	flock: u16,
}

@(private)
Paint :: struct {
	color:  [4]f16,
	info:   u32,
	unused: u32,
	own:    [4]f32,
}

@(private)
Shape_Record :: struct {
	ball:   [4]f32,
	first, levels: u32,
	reach:  f32,
	unused: u32,
	errors: [MAX_CROWD_LEVELS]f32,
}

@(private)
Flock :: struct {
	cell:   [3]i32,
	error:  f32,
	middle: [3]f32,
	radius: f32,
}

@(private)
Lot :: struct {
	lot, first_index, index_count, more: u32,
}

@(private)
Crowd_Eye :: struct {
	cell:        [4]i32,
	spot:        [4]f32,
	cell_before: [4]i32,
	spot_before: [4]f32,
}

@(private)
Place_Change :: struct {
	place, unused0, unused1, unused2: u32,
	now, before: Placed,
	paint: Paint,
}

@(private)
Chunk_Change :: struct {
	chunk, unused0, unused1, unused2: u32,
	value: Chunk,
}

// One of the crowd. Stays valid while it exists, wherever it moves; a number that was given up is never mistaken for another.
Member :: struct {
	number, generation: u32,
}

// What a member looks like and where it is.
Member_Desc :: struct {
	shape:     int, // from add_crowd_shape
	place:     [3]f64, // planet-centred, metres
	turn:      quaternion256,
	stretch:   [3]f64, // in its own directions; may differ and may be negative
	color:     [3]f32,
	roughness: f32,
	metal:     bool,
	material:  int, // as Body.material, or 0 for that of the shape; see crowd_materials.odin
	own:       [4]f32,
	group:     int, // from add_crowd_group, or 0
	flags:     Crowd_Flags,
}

// One level of detail, the finest first.
Crowd_Level :: struct {
	vertices: []Thing_Vertex,
	indices:  []u32,
	error:    f32, // how far its surface is from the finest one at most, in metres of the model
}

@(private)
Chunk_Info :: struct {
	using record: Chunk,
	count: int, // places in use
	dirty: bool,
}

@(private)
Entry :: struct {
	place, generation: u32,
	used: bool,
}

// Must be made with make_crowd, and destroyed after the renderer that shows it.
Crowd :: struct {
	entries:       [dynamic]Entry,
	free_entries:  [dynamic]u32,
	count:         int, // members now
	moving:        int, // of them with the flag
	places:        [dynamic]Placed, // 64 for each chunk; the same as on the GPU, but for what waits in `changed`
	last:          [dynamic]Placed, // as they were in the last frame
	paints:        [dynamic]Paint,
	owners:        [dynamic]u32, // entry of each place
	queued:        [dynamic]bool,
	changed:       [dynamic]u32, // places the GPU does not know yet
	chunks:        [dynamic]Chunk_Info,
	dirty:         [dynamic]int, // chunks
	free_chunks:   [dynamic]int,
	open:          map[[3]i32][dynamic]int, // chunks of a cell with room
	shapes:        [dynamic]Shape_Record,
	lots:          [dynamic]Lot, // of whole ones, without the fading ones
	flocks:        [dynamic]Flock,
	looks:         [dynamic]Shape_Look, // of the shapes
	problem:       string, // with their materials, or empty; a constant
	version:       int, // counts changes of what stands still, for shadows
	tables_changed: bool,
	points, corners: int, // vertices and indices in use

	vertices, indices: gpu.Buffer,
	shape_table, lot_table, flock_table: gpu.Buffer,
	on_gpu:        struct { chunks, placed, before, paints: gpu.Buffer, room: int }, // room in chunks
	sent:          int, // places in the last frame
	copied:        int, // frames since its buffers were made or copied, which happens among the passes of a frame
	eye, eye_before: Crowd_Eye,
}

make_crowd :: proc() -> (c: Crowd) {
	c.entries, c.places, c.chunks = make([dynamic]Entry), make([dynamic]Placed), make([dynamic]Chunk_Info)
	c.open = make(map[[3]i32][dynamic]int)
	return
}

destroy_crowd :: proc(c: ^Crowd) {
	for b in ([]^gpu.Buffer{&c.vertices, &c.indices, &c.shape_table, &c.lot_table, &c.flock_table, &c.on_gpu.chunks, &c.on_gpu.placed, &c.on_gpu.before, &c.on_gpu.paints}) do gpu.destroy_buffer(b)
	for _, l in c.open do delete(l)
	delete(c.open)
	delete(c.entries); delete(c.free_entries); delete(c.places); delete(c.last); delete(c.paints); delete(c.owners); delete(c.queued)
	delete(c.changed); delete(c.chunks); delete(c.dirty); delete(c.free_chunks); delete(c.shapes); delete(c.lots); delete(c.flocks)
	for l in c.looks do delete(l.materials)
	delete(c.looks)
	c^ = {}
}

// Not while a frame is being recorded. `reach`: not drawn from farther away than this, 0 for no limit.
add_crowd_shape :: proc(c: ^Crowd, levels: []Crowd_Level, reach := 0.0) -> int {
	assert(len(levels) > 0 && len(levels) <= MAX_CROWD_LEVELS && len(c.shapes) < MAX_CROWD_SHAPES && len(c.lots) + len(levels) <= MAX_LOTS / 2)
	s := Shape_Record{first = u32(len(c.lots)), levels = u32(len(levels)), reach = f32(reach)}
	low, high: [3]f32 = 1e30, -1e30
	for l in levels do for v in l.vertices do low, high = linalg.min(low, v.place), linalg.max(high, v.place)
	s.ball.xyz = (low + high) / 2
	for l in levels do for v in l.vertices do s.ball.w = max(s.ball.w, linalg.length(v.place - s.ball.xyz))
	grown :: proc(b: ^gpu.Buffer, label: string, used, more: int) {
		if used + more <= b.size do return
		n := gpu.create_buffer(label, max(used + more, b.size * 2, 1 << 16), true)
		if used > 0 do copy(n.mapped[:used], b.mapped[:used])
		gpu.destroy_buffer(b)
		b^ = n
	}
	for l, i in levels {
		s.errors[i] = i == 0 ? 0 : max(l.error, s.errors[i - 1])
		grown(&c.vertices, "crowd shapes", c.points * size_of(Thing_Vertex), len(l.vertices) * size_of(Thing_Vertex))
		copy(([^]Thing_Vertex)(c.vertices.mapped)[c.points:][:len(l.vertices)], l.vertices)
		grown(&c.indices, "crowd shapes", c.corners * 4, len(l.indices) * 4)
		out := ([^]u32)(c.indices.mapped)[c.corners:][:len(l.indices)]
		for n, k in l.indices do out[k] = n + u32(c.points)
		append(&c.lots, Lot{lot = u32(len(c.lots)), first_index = u32(c.corners), index_count = u32(len(l.indices)), more = u32(i)})
		c.points += len(l.vertices)
		c.corners += len(l.indices)
	}
	append(&c.shapes, s)
	append(&c.looks, Shape_Look{radius = s.ball.w})
	c.tables_changed = true
	return len(c.shapes) - 1
}

// Members with this group give way to the one with Stands_For_All where `error` metres do not show any more: farther away, a whole
// village is one shape. The ball has to hold all of them. At most 65535.
add_crowd_group :: proc(c: ^Crowd, middle: [3]f64, radius, error: f64) -> int {
	cell, at := cell_of(middle)
	assert(len(c.flocks) < 65535)
	append(&c.flocks, Flock{cell, f32(error), at, f32(radius)})
	c.tables_changed = true
	return len(c.flocks)
}

// ---------------------------------------------------------------- members

@(private)
cell_of :: proc "contextless" (p: [3]f64) -> (cell: [3]i32, at: [3]f32) {
	for i in 0 ..< 3 {
		n := math.floor(p[i] / CELL + 0.5)
		cell[i], at[i] = i32(n), f32(p[i] - n * CELL)
	}
	return
}

@(private)
placed_of :: proc(d: Member_Desc) -> (p: Placed, cell: [3]i32) {
	cell, p.at = cell_of(d.place)
	flags := d.flags
	// When the members of a group give way, nobody else is left for shadows and mirrors.
	if .Stands_For_All in flags do flags -= {.No_Shadow, .No_Probe}
	p.kind = u32(d.shape + 1) | transmute(u32)flags
	q := linalg.normalize(d.turn)
	for v, i in ([4]f64{q.x, q.y, q.z, q.w}) do p.turn[i] = i16(math.round(v * 32767))
	for v, i in d.stretch do p.wide[i] = f16(v)
	p.flock = u16(d.group)
	return
}

@(private)
queue :: proc(c: ^Crowd, place: u32) {
	if !c.queued[place] do append(&c.changed, place)
	c.queued[place] = true
}

@(private)
touch :: proc(c: ^Crowd, chunk: int) {
	if !c.chunks[chunk].dirty do append(&c.dirty, chunk)
	c.chunks[chunk].dirty = true
}

@(private)
take_place :: proc(c: ^Crowd, cell: [3]i32) -> u32 {
	l, known := &c.open[cell]
	if !known {
		c.open[cell] = make([dynamic]int, c.entries.allocator)
		l = &c.open[cell]
	}
	if len(l) == 0 {
		chunk: int
		if len(c.free_chunks) > 0 do chunk = pop(&c.free_chunks)
		else {
			chunk = len(c.chunks)
			append(&c.chunks, Chunk_Info{})
			for _ in 0 ..< CHUNK {
				append(&c.places, Placed{})
				append(&c.last, Placed{})
				append(&c.paints, Paint{})
				append(&c.owners, 0)
				append(&c.queued, false)
			}
		}
		c.chunks[chunk].cell = cell
		append(l, chunk)
	}
	chunk := l[len(l) - 1]
	k := &c.chunks[chunk]
	k.count += 1
	if k.count == CHUNK do pop(l)
	for i in 0 ..< CHUNK do if c.places[chunk * CHUNK + i].kind == 0 {
		touch(c, chunk)
		return u32(chunk * CHUNK + i)
	}
	panic("a chunk with room has no free place")
}

@(private)
leave_place :: proc(c: ^Crowd, place: u32) {
	chunk := int(place) / CHUNK
	k := &c.chunks[chunk]
	c.places[place], c.last[place] = {}, {}
	queue(c, place)
	touch(c, chunk)
	l := &c.open[k.cell]
	if k.count == CHUNK do append(l, chunk)
	k.count -= 1
	if k.count > 0 do return
	for other, i in l do if other == chunk {
		unordered_remove(l, i)
		break
	}
	if len(l) == 0 {
		delete(l^)
		delete_key(&c.open, k.cell)
	}
	append(&c.free_chunks, chunk)
}

// Between frames, as everything that changes the crowd.
add_member :: proc(c: ^Crowd, d: Member_Desc) -> (m: Member) {
	assert(d.shape >= 0 && d.shape < len(c.shapes) && d.group >= 0 && d.group <= len(c.flocks))
	if len(c.free_entries) > 0 do m.number = pop(&c.free_entries)
	else {
		m.number = u32(len(c.entries))
		append(&c.entries, Entry{})
	}
	e := &c.entries[m.number]
	record, cell := placed_of(d)
	place := take_place(c, cell)
	e.place, e.used = place, true
	m.generation = e.generation
	c.places[place], c.last[place] = record, {} // not there before
	c.paints[place] = {color = {f16(d.color.r), f16(d.color.g), f16(d.color.b), f16(d.roughness)}, info = (d.metal ? 2 : 0) | (m.number & 127) << 9 | u32(material_for(c, d)) << 16, own = d.own}
	c.owners[place] = m.number
	c.count += 1
	if .Moves in d.flags do c.moving += 1
	else do c.version += 1
	queue(c, place)
	return
}

has_member :: proc(c: ^Crowd, m: Member) -> bool {
	return int(m.number) < len(c.entries) && c.entries[m.number].used && c.entries[m.number].generation == m.generation
}

remove_member :: proc(c: ^Crowd, m: Member) -> bool {
	if !has_member(c, m) do return false
	e := &c.entries[m.number]
	if c.places[e.place].kind & (1 << 14) == 0 do c.version += 1
	else do c.moving -= 1
	leave_place(c, e.place)
	e.used = false
	e.generation += 1
	append(&c.free_entries, m.number)
	c.count -= 1
	return true
}

// `jumped`: it did not move there, so nothing that shows movement may follow it.
move_member :: proc(c: ^Crowd, m: Member, place: [3]f64, turn: quaternion256, stretch: [3]f64, jumped := false) -> bool {
	if !has_member(c, m) do return false
	e := &c.entries[m.number]
	was := c.places[e.place]
	p, cell := placed_of({place = place, turn = turn, stretch = stretch})
	p.kind, p.flock = was.kind, was.flock
	if home := int(e.place) / CHUNK; c.chunks[home].cell != cell {
		// Another chunk. Where it was in the last frame goes with it.
		last, paint, old := c.last[e.place], c.paints[e.place], c.chunks[home].cell
		leave_place(c, e.place)
		e.place = take_place(c, cell)
		for i in 0 ..< 3 do last.at[i] += f32(old[i] - cell[i]) * CELL
		c.last[e.place], c.paints[e.place], c.owners[e.place] = last, paint, m.number
	}
	c.places[e.place] = p
	if jumped do c.last[e.place] = {}
	if p.kind & (1 << 14) == 0 do c.version += 1
	touch(c, int(e.place) / CHUNK)
	queue(c, e.place)
	return true
}

member_place :: proc(c: ^Crowd, m: Member) -> (place: [3]f64, ok: bool) {
	if !has_member(c, m) do return
	p := c.entries[m.number].place
	cell, at := c.chunks[p / CHUNK].cell, c.places[p].at
	for i in 0 ..< 3 do place[i] = f64(cell[i]) * CELL + f64(at[i])
	return place, true
}

// ---------------------------------------------------------------- to the GPU

@(private)
MAX_CHANGES :: 40_000 // in one frame; more of them wait for the next ones

// Members the GPU does not know yet.
crowd_pending :: proc(r: ^Renderer) -> int {
	return r.settings.crowd == nil ? 0 : len(r.settings.crowd.changed)
}

@(private)
with_crowd :: proc(s: Settings) -> bool {
	return s.crowd != nil
}

// The ball around a chunk.
@(private)
measure_chunk :: proc(c: ^Crowd, chunk: int) {
	k := &c.chunks[chunk]
	k.dirty = false
	k.used = 0
	low, high: [3]f32 = 1e30, -1e30
	reach :: proc(c: ^Crowd, p: Placed) -> f32 {
		ball := c.shapes[(p.kind & 4095) - 1].ball
		return f32(max(abs(p.wide.x), abs(p.wide.y), abs(p.wide.z))) * (ball.w + linalg.length(ball.xyz))
	}
	for p, i in c.places[chunk * CHUNK:][:CHUNK] do if p.kind != 0 {
		k.used = u32(i + 1)
		r := reach(c, p)
		low, high = linalg.min(low, p.at - r), linalg.max(high, p.at + r)
	}
	if k.used == 0 do return
	k.middle, k.radius = (low + high) / 2, 0
	for p in c.places[chunk * CHUNK:][:k.used] do if p.kind != 0 do k.radius = max(k.radius, linalg.length(p.at - k.middle) + reach(c, p))
	k.radius *= 1.0001
}

// Sends what changed. Once per frame, before anything looks at the crowd.
@(private)
crowd_update :: proc(r: ^Renderer, camera, eye_before: [3]f64) {
	profile.zone("crowd")
	c, d := r.settings.crowd, &r.crowd
	if c.tables_changed {
		table :: proc(b: ^gpu.Buffer, data: []byte) {
			gpu.destroy_buffer(b)
			b^ = gpu.create_buffer("crowd tables", max(len(data), 64), true)
			copy(b.mapped[:len(data)], data)
		}
		table(&c.shape_table, slice_bytes(c.shapes[:]))
		table(&c.flock_table, slice_bytes(c.flocks[:]))
		both := make([]Lot, len(c.lots) * 2, context.temp_allocator)
		for l, i in c.lots do both[i], both[len(c.lots) + i] = l, Lot{l.lot + MAX_LOTS / 2, l.first_index, l.index_count, l.more}
		if len(both) > 0 do both[0].more |= u32(len(both)) << 8
		table(&c.lot_table, slice_bytes(both))
		c.tables_changed = false
	}
	c.copied += 1
	if g := &c.on_gpu; len(c.chunks) > g.room {
		c.copied = 0
		room := max(len(c.chunks), g.room * 2, 256)
		grow :: proc(b: ^gpu.Buffer, room, used, each: int) {
			n := gpu.create_buffer("crowd", room * each, false)
			if used > 0 do gpu.copy_buffer(b^, n, used * each)
			gpu.destroy_buffer(b)
			b^ = n
		}
		grow(&g.chunks, room, g.room, size_of(Chunk))
		grow(&g.placed, room, g.room, size_of(Placed) * CHUNK)
		grow(&g.before, room, g.room, size_of(Placed) * CHUNK)
		grow(&g.paints, room, g.room, size_of(Paint) * CHUNK)
		g.room = room
	}
	count := min(len(c.changed), MAX_CHANGES)
	c.sent = count
	if count > 0 || len(c.dirty) > 0 {
		out := make([]Place_Change, max(count, 1), context.temp_allocator)
		again := make([dynamic]u32, context.temp_allocator)
		for place, i in c.changed[:count] {
			now, before := c.places[place], c.last[place]
			out[i] = {place = place, now = now, before = before, paint = c.paints[place]}
			c.queued[place] = false
			c.last[place] = now
			if before != now do append(&again, place) // in the next frame it will have stood still, unless it moves again
		}
		remove_range(&c.changed, 0, count)
		for place in again do queue(c, place)
		// Chunks after their places: both arrive in the same frame, unless there were too many.
		chunk_count := min(len(c.dirty), MAX_CHANGES)
		chunks := make([]Chunk_Change, max(chunk_count, 1), context.temp_allocator)
		for chunk, i in c.dirty[:chunk_count] {
			measure_chunk(c, chunk)
			chunks[i] = {chunk = u32(chunk), value = c.chunks[chunk].record}
		}
		remove_range(&c.dirty, 0, chunk_count)
		k := [4]u32{u32(count), u32(chunk_count), 1, 0}
		// The frame before may still draw them where they were.
		early := crowd_early(r)
		if early do gpu.begin_early(after_drawn = true)
		gpu.begin_compute("crowd update")
		gpu.dispatch(d.apply, {buffers = {gpu.upload(&k), gpu.upload_slice(out), gpu.upload_slice(chunks), whole(c.on_gpu.placed), whole(c.on_gpu.before), whole(c.on_gpu.paints), whole(c.on_gpu.chunks)}}, {(max(count, chunk_count) + 63) / 64, 1, 1})
		gpu.end_compute()
		if early do gpu.end_early()
	}
	cell, spot := cell_of(camera)
	past, past_spot := cell_of(eye_before)
	c.eye = {{cell.x, cell.y, cell.z, i32(len(c.chunks))}, {spot.x, spot.y, spot.z, 1}, {past.x, past.y, past.z, 0}, {past_spot.x, past_spot.y, past_spot.z, 0}}
	d.eye = gpu.upload(&c.eye)
	profile.counter("crowd", f64(c.count))
	profile.counter("crowd sent", f64(count))
	crowd_hear(d)
	crowd_decide(r)
}

@(private)
slice_bytes :: proc(s: []$T) -> []byte {
	return ([^]byte)(raw_data(s))[:len(s) * size_of(T)]
}
