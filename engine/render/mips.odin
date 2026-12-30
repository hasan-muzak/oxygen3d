package render

import "../gpu"
import "../profile"
import "core:hash"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"

// Pictures of trees and stones, of which every one lies in memory as large as it is seen. They are not cut into pages like
// those of materials (textures.odin): a picture of leaves is small, seen as a whole or not at all, and read through holes
// millions of times in a frame, where a look at a table for every sample would cost more than it saves.
//
// There are three arrays of textures. In the first lies every picture at 256 pixels, for good, so there is always something
// to show. In the others, at 1024 and 2048, are places for those that are seen from nearby. While the GPU chooses what to
// draw it notes how near every level of detail comes; from the meshes it is known how many pixels of a picture lie on a
// metre, and so which size is worth having. A thread reads it from the file with all its smaller copies.

@(rodata)
MIP_SIZES := [3]int{256, 1024, MODEL_TEXTURE}
@(private)
MIP_COPIES :: gpu.FRAMES_IN_FLIGHT + 1
@(private)
MIP_FADE :: 0.4 // seconds in which a finer picture comes in
@(private)
MIP_WAIT :: 180 // frames that something must be too fine before it goes
@(private)
MIP_READS :: 2 // pictures on their way at once

// One thing drawn with a picture: how many of its pixels lie on a metre.
@(private)
Mip_User :: struct {
	bucket: u32,
	layer:  i32,
	dense:  f32,
}

@(private)
Mip_Place :: struct {
	size:    int, // of MIP_SIZES
	slot:    int, // in that array
	next:    int, // the size that is on its way, or -1
	shown:   f32, // mips finer than this are not used yet
	idle:    int, // frames in which less would have done
	failed:  bool, // cannot be read; what there is goes on being shown
	seen:    f32, // mip of the picture that would do, 0 for all of it
}

@(private)
Mip_Slot :: struct {
	layer:   int, // or -1
	free_at: int,
}

@(private)
Mip_Read :: struct {
	state:   enum { Free, Asked, Reading, Here, Failed },
	layer:   int,
	size:    int,
	slot:    int,
	since:   time.Tick,
	free_at: int,
	buffer:  gpu.Buffer,
}

Mip_Numbers :: struct {
	changed:  int, // pictures that got finer or coarser, since the start
	bytes:    int, // read from files since the start
	failed:   int,
	latency:  f32, // ms from the wish to the picture, of the last one
	bias:     f32, // mips that all are coarser by, because of the limit for memory
	fine:     [3]int, // pictures of each size now
}

Mips :: struct {
	layers:   int,
	files:    [2]^os.File, // colours and details; every picture with all its copies, one after the other
	arrays:   [3][2]gpu.Texture,
	places:   []Mip_Place,
	slots:    [3][dynamic]Mip_Slot,
	users:    [dynamic]Mip_User,
	seen:     [MIP_COPIES]gpu.Buffer, // from scatter_select.slang: how near each level of detail came
	ignored:  gpu.Buffer, // the same from shadows and mirrors
	table:    gpu.Buffer_Slice, // of this frame
	reads:    [MIP_READS]Mip_Read,
	frame:    int,
	now:      int,
	allowed:  int, // bytes, see memory.odin; 0 before anyone has said
	frozen:   bool,
	whole:    bool, // all of them at their full size, as before
	numbers:  Mip_Numbers,
	guard:    sync.Mutex,
	work:     sync.Cond,
	quit:     bool,
	reader:   ^thread.Thread,
}

// Bytes of one picture, colours and details, at one of MIP_SIZES with all its smaller copies.
@(private)
mip_bytes :: proc(size: int) -> int { return 2 * chain_bytes(size) }

@(private)
first_mip :: proc(size: int) -> int { return math.ilogb(f64(MODEL_TEXTURE)) - math.ilogb(f64(MIP_SIZES[size])) }

@(private)
chain_bytes :: proc(size: int) -> (bytes: int) {
	for mip := first_mip(size); MODEL_TEXTURE >> uint(mip) > 0; mip += 1 do bytes += compressed_size(mip)
	return
}

@(private)
open_mips :: proc(m: ^Mips, layers: int, files: [2]string, users: [dynamic]Mip_User) -> (problem: string) {
	m.layers, m.users = layers, users
	for path, i in files {
		err: os.Error
		if m.files[i], err = os.open(path); err != nil do return fmt.tprintf("cannot read %s (%v)", path, err)
		size, wrong := os.file_size(m.files[i])
		if wrong != nil || int(size) != layers * model_layer_bytes() do return fmt.tprintf("%s must hold %d bytes", path, layers * model_layer_bytes())
	}
	m.places = make([]Mip_Place, layers)
	for &p, i in m.places do p = {slot = i, next = -1, seen = 100}
	for &b in m.seen {
		b = gpu.create_buffer("model wishes", MAX_BUCKETS * 4, true, unordered = true)
		mem.zero(b.mapped, b.size)
	}
	m.ignored = gpu.create_buffer("model wishes", MAX_BUCKETS * 4, false, unordered = true)
	// The small ones are read at once: they are what there always is.
	bytes := chain_bytes(0)
	small := make([]byte, bytes)
	defer delete(small)
	for i in 0 ..< 2 {
		m.arrays[0][i] = gpu.create_texture({label = "model pictures", width = MIP_SIZES[0], height = MIP_SIZES[0], layers = layers, format = .BC3, usage = {.Sampled}, cpu_read = true, mips = true})
		for layer in 0 ..< layers {
			if !read_mips(m.files[i], layer, 0, small) do return fmt.tprintf("cannot read %s", files[i])
			rest := small
			for mip := 0; MIP_SIZES[0] >> uint(mip) > 0; mip += 1 {
				gpu.write_compressed(m.arrays[0][i], rest, layer, mip)
				rest = rest[compressed_size(mip + first_mip(0)):]
			}
		}
	}
	for layer in 0 ..< layers do append(&m.slots[0], Mip_Slot{layer = layer})
	for size in 1 ..< len(MIP_SIZES) do for &t in m.arrays[size] do t = no_places()
	return
}

// Bytes that all of them take now.
mips_bytes :: proc(m: ^Mips) -> int { return mips_want(m).now }

// After gpu.wait_idle.
@(private)
close_mips :: proc(m: ^Mips) {
	if m.reader != nil {
		sync.lock(&m.guard)
		m.quit = true
		sync.unlock(&m.guard)
		sync.cond_broadcast(&m.work)
		thread.join(m.reader)
		thread.destroy(m.reader)
	}
	for f in m.files do if f != nil do os.close(f)
	for &a in m.arrays do for &t in a do gpu.destroy_texture(&t)
	for &b in m.seen do gpu.destroy_buffer(&b)
	for &r in m.reads do gpu.destroy_buffer(&r.buffer)
	gpu.destroy_buffer(&m.ignored)
	for s in m.slots do delete(s)
	delete(m.places)
	delete(m.users)
	m^ = {}
}

@(private = "file")
read_mips :: proc(f: ^os.File, layer, size: int, out: []byte) -> bool {
	bytes := chain_bytes(size)
	at := i64(layer + 1) * i64(model_layer_bytes()) - i64(bytes) // the smallest copies come last
	for done := 0; done < bytes; {
		n, err := os.read_at(f, out[done:bytes], at + i64(done))
		if n <= 0 || err != nil && done + n < bytes do return false
		done += n
	}
	return true
}

@(private = "file")
read_pictures :: proc(data: rawptr) {
	m := (^Mips)(data)
	for {
		at := -1
		{
			sync.guard(&m.guard)
			for at < 0 {
				if m.quit do return
				for r, i in m.reads do if r.state == .Asked do at = i
				if at < 0 do sync.cond_wait(&m.work, &m.guard)
			}
			m.reads[at].state = .Reading
		}
		r := &m.reads[at]
		half := chain_bytes(r.size)
		ok := true
		for f, i in m.files do ok &&= read_mips(f, r.layer, r.size, r.buffer.mapped[i * half:][:half])
		sync.guard(&m.guard)
		r.state = ok ? .Here : .Failed
	}
}

// Pictures that are on their way.
mips_pending :: proc(r: ^Renderer) -> (n: int) {
	if !r.settings.scatter do return
	m := &r.settings.models.mips
	sync.guard(&m.guard)
	for x in m.reads do if x.state != .Free do n += 1
	for p, i in m.places do if p.next >= 0 || p.shown > 0 || size_wanted(m, i) > p.size do n += 1
	if m.frame < 3 * MIP_COPIES do n += 1
	return
}

@(private)
mips_want :: proc(m: ^Mips) -> (w: Memory_Want) {
	for a in m.arrays do for t in a do w.now += gpu.texture_bytes(t)
	w.least = mip_bytes(0) * m.layers
	for _, i in m.places do w.wanted += mip_bytes(m.whole ? 2 : size_for(m.places[i].seen, 0))
	w.wanted = max(w.wanted + mip_bytes(0) * m.layers, w.least)
	return
}

// The least of MIP_SIZES that has the mip.
@(private)
size_for :: proc(seen, bias: f32) -> int {
	for size in 0 ..< len(MIP_SIZES) - 1 do if seen + bias >= f32(first_mip(size)) do return size
	return len(MIP_SIZES) - 1
}

@(private = "file")
size_wanted :: proc(m: ^Mips, layer: int) -> int { 
	p := &m.places[layer]
	size := m.whole ? len(MIP_SIZES) - 1 : size_for(p.seen, m.numbers.bias)
	return p.failed ? min(size, p.size) : size
}

// Before anything is chosen. `scale` as in scatter_look, `rows` is the height of the picture inside, and `finer` how many
// mips finer than usual textures are read.
@(private)
mips_frame :: proc(m: ^Mips, scale: f64, rows: int, finer: f32, dt: f64) {
	profile.zone("model pictures")
	if m.reader == nil do m.reader = thread.create_and_start_with_data(m, read_pictures, context) // not before it lies where it stays
	m.frame += 1
	m.now = (m.now + 1) % MIP_COPIES
	near := ([^]u32)(m.seen[m.now].mapped)
	if !m.frozen {
		for &p in m.places do p.seen = 100
		for u in m.users {
			if near[u.bucket] == 0 do continue
			// Pixels of the screen on a metre there, against pixels of the picture.
			pixels := f32(near[u.bucket]) / NEAR_STEPS * f32(scale) * f32(rows)
			p := &m.places[u.layer]
			p.seen = min(p.seen, max(math.log2(u.dense / pixels) + finer, 0))
		}
	}
	mem.zero(near, MAX_BUCKETS * 4)
	gpu.begin_copies()
	{
		sync.guard(&m.guard)
		if m.frame > MIP_COPIES && !m.frozen do choose_mips(m)
		take_mips(m)
	}
	gpu.end_copies()
	table := make([][2]u32, m.layers, context.temp_allocator)
	m.numbers.fine = {}
	for &p, i in m.places {
		p.shown = max(p.shown - f32((dt > 0 ? dt : 1.0 / 60) / MIP_FADE) * 3, 0) // also while time stands still
		table[i] = {u32(p.size) << 16 | u32(p.slot), transmute(u32)p.shown}
		m.numbers.fine[p.size] += 1
	}
	m.table = gpu.upload_slice(table)
}

// Must match NEAR_STEPS in shaders/scatter_common.slang.
@(private)
NEAR_STEPS :: 65536

@(private = "file")
choose_mips :: proc(m: ^Mips) {
	// Coarser for all when they do not fit. Always worked out from what is seen, so it cannot swing.
	m.numbers.bias = 0
	if m.allowed > 0 && !m.whole do for m.numbers.bias < 4 {
		sum := mip_bytes(0) * m.layers
		many: [3]int
		for p in m.places do many[size_for(p.seen, m.numbers.bias)] += 1
		for n, size in many do if size > 0 do sum += n * mip_bytes(size)
		if sum <= m.allowed do break
		m.numbers.bias += 0.25
	}
	short := m.allowed > 0 && mips_want(m).now > m.allowed
	// The places that are needed, all at once, so that the arrays need not grow again for the next one.
	need: [3]int
	for &p, i in m.places {
		wanted := size_wanted(m, i)
		if wanted >= p.size do p.idle = 0
		else {
			p.idle += 1
			// What was fine a moment ago may be so again when the camera turns back.
			if p.next < 0 && (p.idle > MIP_WAIT || short) do coarser(m, i, wanted)
		}
		// It leaves its place only when it has another.
		next := p.next >= 0 ? p.next : wanted
		need[p.size] += 1
		if next != p.size do need[next] += 1
	}
	for size in 1 ..< len(MIP_SIZES) {
		n := need[size]
		have := len(m.slots[size])
		if n > have || n < have * 2 / 3 && (m.frame % 256 == 0 || short) do set_places(m, size, n)
	}
	// The one that lacks most comes first.
	passed := make([]bool, m.layers, context.temp_allocator)
	for {
		best, most := -1, f32(0)
		for p, i in m.places do if !passed[i] && p.next < 0 && size_wanted(m, i) > p.size {
			if lack := f32(first_mip(p.size)) - p.seen; best < 0 || lack > most do best, most = i, lack
		}
		if best < 0 do return
		passed[best] = true
		if !finer(m, best) && !can_read(m) do return
	}
}

// Its smaller copies are in memory already.
@(private = "file")
coarser :: proc(m: ^Mips, layer, size: int) {
	p := &m.places[layer]
	slot := layer
	if size > 0 {
		if slot = take_place(m, size, layer); slot < 0 do return
		skip := first_mip(size) - first_mip(p.size)
		for i in 0 ..< 2 do for mip := 0; MIP_SIZES[size] >> uint(mip) > 0; mip += 1 {
			gpu.copy_mip(m.arrays[p.size][i], m.arrays[size][i], p.slot, slot, mip + skip, mip)
		}
	}
	leave_place(m, p.size, p.slot)
	p.size, p.slot, p.idle, p.shown = size, slot, 0, 0
	m.numbers.changed += 1
}

@(private = "file")
finer :: proc(m: ^Mips, layer: int) -> bool {
	p := &m.places[layer]
	size := size_wanted(m, layer)
	for &r in m.reads do if r.state == .Free && r.free_at <= m.frame {
		slot := take_place(m, size, layer)
		if slot < 0 do return false
		if r.buffer.native == nil do r.buffer = gpu.create_buffer("model pictures on their way", mip_bytes(len(MIP_SIZES) - 1), true)
		r.state, r.layer, r.size, r.slot, r.since = .Asked, layer, size, slot, time.tick_now()
		p.next = size
		sync.cond_signal(&m.work)
		return true
	}
	return false
}

@(private = "file")
can_read :: proc(m: ^Mips) -> bool {
	for r in m.reads do if r.state == .Free && r.free_at <= m.frame do return true
	return false
}

@(private = "file")
take_mips :: proc(m: ^Mips) {
	idle := true
	for &r in m.reads {
		if r.state != .Free do idle = false
		if r.state == .Failed {
			m.places[r.layer].failed, m.places[r.layer].next = true, -1
			leave_place(m, r.size, r.slot)
			m.numbers.failed += 1
			r.state = .Free
			continue
		}
		if r.state != .Here do continue
		p := &m.places[r.layer]
		half := chain_bytes(r.size)
		for i in 0 ..< 2 {
			at := i * half
			for mip := 0; MIP_SIZES[r.size] >> uint(mip) > 0; mip += 1 {
				gpu.fill_mip({r.buffer, at}, m.arrays[r.size][i], r.slot, mip)
				at += compressed_size(mip + first_mip(r.size))
			}
		}
		if p.size > 0 do leave_place(m, p.size, p.slot)
		p.shown = f32(first_mip(p.size) - first_mip(r.size)) + p.shown
		p.size, p.slot, p.next, p.idle = r.size, r.slot, -1, 0
		m.numbers.changed += 1
		m.numbers.bytes += 2 * half
		m.numbers.latency = f32(time.duration_milliseconds(time.tick_since(r.since)))
		r.state, r.free_at = .Free, m.frame + gpu.FRAMES_IN_FLIGHT
		break // one in a frame: 11 MB
	}
	if idle && m.frame % 256 == 0 do for &r in m.reads do gpu.destroy_buffer(&r.buffer)
}

@(private = "file")
take_place :: proc(m: ^Mips, size, layer: int) -> int {
	for &s, i in m.slots[size] do if s.layer < 0 && s.free_at <= m.frame {
		s.layer = layer
		return i
	}
	return -1
}

@(private = "file")
leave_place :: proc(m: ^Mips, size, slot: int) {
	if size > 0 do m.slots[size][slot] = {layer = -1, free_at = m.frame + gpu.FRAMES_IN_FLIGHT}
}

// Something has to be bound for an array that nothing is read from.
@(private = "file")
no_places :: proc() -> gpu.Texture {
	return gpu.create_texture({label = "model pictures", width = 4, height = 4, layers = 1, format = .BC3, usage = {.Sampled}, mips = true})
}

// Another number of places in one of the arrays. What is there moves to the front.
@(private = "file")
set_places :: proc(m: ^Mips, size, wanted: int) {
	used := 0
	for s in m.slots[size] do if s.layer >= 0 do used += 1
	count := max(wanted, used)
	if count == len(m.slots[size]) do return
	old := m.arrays[size]
	for &t in m.arrays[size] do t = count == 0 ? no_places() : gpu.create_texture({label = "model pictures", width = MIP_SIZES[size], height = MIP_SIZES[size], layers = count, format = .BC3, usage = {.Sampled}, mips = true})
	slots: [dynamic]Mip_Slot
	slots.allocator = m.slots[size].allocator.procedure != nil ? m.slots[size].allocator : context.allocator
	for s, i in m.slots[size] do if s.layer >= 0 {
		to := len(slots)
		append(&slots, Mip_Slot{layer = s.layer})
		p := &m.places[s.layer]
		if p.size == size && p.slot == i {
			for k in 0 ..< 2 do gpu.copy_some_layers(old[k], m.arrays[size][k], i, to, 1)
			p.slot = to
		}
		for &r in m.reads do if r.state != .Free && r.size == size && r.slot == i do r.slot = to
	}
	for len(slots) < count do append(&slots, Mip_Slot{layer = -1})
	delete(m.slots[size])
	m.slots[size] = slots
	for &t in old do gpu.destroy_texture(&t)
}

// Pixels of a picture on a metre of every part, from its mesh.
@(private)
mip_users :: proc(set: Model_Set, mesh: []byte) -> (users: [dynamic]Mip_User) {
	Corner :: struct {
		at:     [3]f32,
		normal: u32,
		uv:     [2][2]f32,
	}
	corners := mem.slice_data_cast([]Corner, mesh[:set.vertices * VERTEX_SIZE])
	numbers := mem.slice_data_cast([]u32, mesh[set.vertices * VERTEX_SIZE:])
	bucket: u32
	for model in set.models do for level in model.levels {
		for part in level.parts do for layer, which in ([2]i32{part.layer, part.second}) {
			if layer < 0 do continue
			Piece :: struct { space, dense: f32 }
			pieces := make([dynamic]Piece, context.temp_allocator)
			space: f32
			for k := int(part.first); k + 2 < int(part.first) + int(part.count); k += 3 {
				a, b, c := corners[numbers[k]], corners[numbers[k + 1]], corners[numbers[k + 2]]
				u, v := b.at - a.at, c.at - a.at
				n := [3]f32{u.y * v.z - u.z * v.y, u.z * v.x - u.x * v.z, u.x * v.y - u.y * v.x}
				area := math.sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
				p, q := b.uv[which] - a.uv[which], c.uv[which] - a.uv[which]
				if area < 1e-12 do continue
				append(&pieces, Piece{area, math.sqrt(abs(p.x * q.y - p.y * q.x) / area)})
				space += area
			}
			// So that nine tenths of it are sharp: pictures are not stretched evenly.
			slice.sort_by(pieces[:], proc(a, b: Piece) -> bool { return a.dense < b.dense })
			dense, sum: f32
			for x in pieces {
				dense = x.dense
				sum += x.space
				if sum >= space * 0.9 do break
			}
			append(&users, Mip_User{bucket, layer, max(MODEL_TEXTURE * dense, 1e-3)})
		}
		bucket += 1
	}
	return
}

// Where pictures made in memory are kept, so that they can be read again. Empty when they cannot be written.
@(private)
keep_pictures :: proc(colors, details: []byte) -> (files: [2]string) {
	os.make_directory_all("build/models")
	for data, i in ([2][]byte{colors, details}) {
		path := fmt.tprintf("build/models/%016x.bc3", hash.murmur64a(data))
		if info, err := os.stat(path, context.temp_allocator); err != nil || int(info.size) != len(data) {
			half := fmt.tprintf("%s.%d.new", path, os.get_pid())
			if os.write_entire_file(half, data) != nil || os.rename(half, path) != nil do return {}
		}
		files[i] = path
	}
	return
}
