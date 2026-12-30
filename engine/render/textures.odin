package render

import "../gpu"
import "../profile"
import "../texture"
import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Brings pages of pictures to the GPU as they are seen; see package texture and docs/textures.md. Shaders look up pages in
// a table (shaders/pages.slang) and note in a field of bits which ones they would have liked. Some frames later the CPU
// reads the notes, threads read the missing pages from files straight into memory that the GPU can copy from, and a few of
// them are copied in every frame. Nothing here ever waits for the GPU or for a file.

PAGE :: 128 // must match PAGE in shaders/pages.slang
@(private)
SHEET_PAGES :: 16 // pages lie side by side in squares of so many; single ones would be padded to several times their size
@(private)
SHEET_SLOTS :: SHEET_PAGES * SHEET_PAGES
@(private)
TABLE_PAGES :: [2]int{196_608, 65_536} // of folders, and of single pictures
@(private)
ALL_PAGES :: 262_144
@(private)
MAX_SHEETS :: 2048 // pictures
@(private)
SEEN_COPIES :: gpu.FRAMES_IN_FLIGHT + 1
@(private)
WISH_EVERY :: 2 // frames
@(private)
LATE :: SEEN_COPIES + WISH_EVERY // frames until a wish is heard
@(private)
WISH_SCALE :: 8 // pixels of the picture for one that asks. Must match shaders/pages.slang

Texture_Settings :: struct {
	folder_layers: int, // 256 pages each, 20.6 MB with all three planes
	single_layers: int, // 256 pages each, 6.9 MB
	limit:         int, // pages that may be used of each of the two; 0 for all
	cells:         int, // pages that can be on their way at once, 70 KB each
	per_frame:     int, // pages copied to the GPU in one frame at most
	readers:       int,
	cache:         string, // folder for cooked files
}

DEFAULT_TEXTURES :: Texture_Settings{folder_layers = 4, single_layers = 1, cells = 192, per_frame = 48, readers = 2, cache = "build/textures"}

// Must match Sheet in shaders/pages.slang. The first two stand for what is not there, and the first also says what holds
// for the whole frame.
@(private)
Sheet :: struct {
	shape: u32, // binary logarithms of width and height, 5 bits each, then the number of grids; the highest bit: is there
	mean:  [3]u32,
	first: [12]u32, // page of each grid, then the one with the small mips. In the first sheet: frame, what mips are off by, where wishes are off to
}

@(private)
Source_State :: enum u8 {
	Waiting, // to be cooked, or looked at
	Opening,
	Opened,  // by a thread; the frame takes it over
	Coming,  // its last page is on its way
	Ready,
	Missing,
}

// A picture that is read in pages. Its number stays the same when its files change.
Paged_Picture :: struct {
	path:    string,
	kind:    texture.Kind,
	state:   Source_State,
	file:    ^texture.File, // that pages come from
	next:    ^texture.File, // was cooked anew and takes its place
	space:   int, // in the cache for its kind, or -1
	changed: time.Time,
	problem: string,
	readers: int, // cells that read from `file`
	bad:     int, // pages that could not be read
}

@(private)
Cell_State :: enum u8 {
	Free,
	Asked,
	Reading,
	Here,
	Failed,
	Copied, // waits until the GPU is done with it
}

// A place in the memory that pages are read into.
@(private)
Page_Cell :: struct {
	state:   Cell_State,
	picture: int,
	file:    ^texture.File, // the page belongs to this one, not to one that came later
	page:    int, // in the cache
	local:   int, // in the file
	mip:     int, // the coarser, the more urgent
	wanted:  int, // frame in which it was last asked for
	asked:   time.Tick,
	free_at: int,
	tries:   int,
	problem: string, // a constant
}

Texture_Numbers :: struct {
	seen, missing:   int, // pages in the last notes
	coarser:         f32, // mips between what they asked for and what stood in for it, on average
	copied, bytes:   int, // in this frame
	copied_all:      int,
	bytes_all:       int,
	dropped:         int, // asked for and no longer wanted
	failed:          int,
	full:            f32, // share of the places that hold something seen just now
	bias:            f32, // mips that everything is coarser by, because not everything fits
	latency:         [256]f32, // of the last pages: ms from the wish to the copy
	latencies:       int,
}

Textures :: struct {
	allocator: runtime.Allocator, // of everything it keeps, whoever calls
	settings: Texture_Settings,
	caches:   [2]texture.Cache, // folders, and single pictures
	owners:   [2][dynamic]int, // of each space: the picture
	pools:    [3]gpu.Texture, // colour with height, slope, roughness with occlusion
	table:    gpu.Buffer,
	seen:     [SEEN_COPIES]gpu.Buffer,
	noted:    [SEEN_COPIES]bool, // by things, not only by glass and decals
	wishes:   gpu.Texture, // only depth
	now:      int,
	frame:    int,
	pictures: [dynamic]^Paged_Picture, // number + 2 is the sheet
	cells:    []Page_Cell,
	staging:  gpu.Buffer,
	cell_bytes: int,
	sheets:   gpu.Buffer_Slice, // of this frame
	sampler:  gpu.Sampler,
	guard:    sync.Mutex, // for cells, and for states of pictures
	work:     sync.Cond, // for readers
	cook:     sync.Cond,
	threads:  [dynamic]^thread.Thread,
	quit:     bool,
	quiet:    int, // frames since something was last missing or came
	heard:    bool, // wishes were read in this frame
	crowded, roomy: int, // times in a row that wishes filled the places, or left many of them alone
	frozen:   bool, // what is there stays, for a look at it
	numbers:  Texture_Numbers,
	extra_bias: f32, // set by the app
}

open_textures :: proc(t: ^Textures, settings := DEFAULT_TEXTURES) {
	t.allocator = context.allocator
	t.settings = settings
	t.settings.folder_layers, t.settings.single_layers = max(settings.folder_layers, 1), max(settings.single_layers, 1)
	t.settings.cells = clamp(settings.cells, 8, 1024)
	folders, singles := t.settings.folder_layers * SHEET_SLOTS, t.settings.single_layers * SHEET_SLOTS
	limit := settings.limit > 0 ? max(settings.limit, 16) : max(int)
	texture.init_cache(&t.caches[0], min(folders, limit), gpu.FRAMES_IN_FLIGHT)
	texture.init_cache(&t.caches[1], min(singles, limit), gpu.FRAMES_IN_FLIGHT)
	side := SHEET_PAGES * texture.page_side(PAGE)
	for &p, i in t.pools do p = gpu.create_texture({
		label = "texture pages", width = side, height = side, format = i == 0 ? .BC7 : .BC5, usage = {.Sampled}, levels = texture.LEVELS,
		layers = i == 0 ? t.settings.folder_layers + t.settings.single_layers : t.settings.folder_layers,
	})
	t.table = gpu.create_buffer("texture table", ALL_PAGES * size_of(texture.Entry), false)
	for &b in t.seen {
		b = gpu.create_buffer("texture wishes", ALL_PAGES / 8, true, unordered = true)
		mem.zero(b.mapped, b.size)
	}
	t.cell_bytes = mem.align_forward_int(texture.plane_bytes(.BC7, PAGE) + 2 * texture.plane_bytes(.BC5, PAGE), 256)
	t.cells = make([]Page_Cell, t.settings.cells)
	t.staging = gpu.create_buffer("texture pages on their way", t.cell_bytes * len(t.cells), true)
	t.sampler = gpu.create_page_sampler()
	for _ in 0 ..< max(settings.readers, 1) do append(&t.threads, thread.create_and_start_with_data(t, read_cells, context))
	append(&t.threads, thread.create_and_start_with_data(t, open_pictures, context))
}

// After gpu.wait_idle.
close_textures :: proc(t: ^Textures) {
	context.allocator = t.allocator
	sync.lock(&t.guard)
	t.quit = true
	sync.unlock(&t.guard)
	sync.cond_broadcast(&t.work)
	sync.cond_broadcast(&t.cook)
	for x in t.threads {
		thread.join(x)
		thread.destroy(x)
	}
	delete(t.threads)
	for &c in t.caches do if c.slots != nil do texture.destroy_cache(&c)
	for o in t.owners do delete(o)
	for p in t.pictures {
		drop_file(p.file)
		drop_file(p.next)
		delete(p.path)
		delete(p.problem)
		free(p)
	}
	delete(t.pictures)
	delete(t.cells)
	for &p in t.pools do gpu.destroy_texture(&p)
	for &b in t.seen do gpu.destroy_buffer(&b)
	gpu.destroy_texture(&t.wishes)
	gpu.destroy_buffer(&t.table)
	gpu.destroy_buffer(&t.staging)
	gpu.destroy_sampler(&t.sampler)
	t^ = {}
}

@(private)
drop_file :: proc(f: ^texture.File) {
	if f == nil do return
	texture.close_file(f)
	free(f)
}

// The pages that the ground and the materials read: the same ones, unless each has its own.
textures_in_use :: proc(r: ^Renderer) -> (all: [dynamic; 2]^Textures) {
	if m := r.settings.material; r.settings.terrain && m != nil && m.pages != nil do append(&all, m.pages)
	if m := r.settings.materials; m != nil && m.pages != nil && (len(all) == 0 || all[0] != m.pages) do append(&all, m.pages)
	return
}

// Pages of everything that is drawn; see textures_pending.
pictures_pending :: proc(r: ^Renderer) -> (n: int) {
	for t in textures_in_use(r) do n += textures_pending(t)
	return
}

// What pages.slang reads, in the order of its declarations.
@(private)
bind_pages :: proc(t: ^Textures, to: ^[dynamic; $N]gpu.Buffer_Slice) {
	append(to, t.sheets, gpu.Buffer_Slice{buffer = t.table}, gpu.Buffer_Slice{buffer = t.seen[t.now]})
}

// Its number for shaders. It may be read at once: until it is there, it is grey, or flat, and then its mean colour.
need_sheet :: proc(t: ^Textures, path: string, kind: texture.Kind) -> int {
	if path == "" do return plain_sheet(kind)
	context.allocator = t.allocator
	for p, i in t.pictures do if p.path == path && p.kind == kind do return i + 2
	if len(t.pictures) + 2 >= MAX_SHEETS do return plain_sheet(kind)
	p := new_clone(Paged_Picture{path = strings.clone(path), kind = kind, space = -1})
	sync.guard(&t.guard)
	append(&t.pictures, p)
	sync.cond_signal(&t.cook)
	return len(t.pictures) + 1
}

// Makes the files for several folders at once, unless they are there, and tells what is in them. In the temporary allocator.
cook_folders :: proc(t: ^Textures, folders: []string) -> (headers: []texture.Header, problem: string) {
	Job :: struct {
		folder, out: string,
		header:      texture.Header,
		problem:     string, // not in the temporary allocator, which belongs to the thread
	}
	context.allocator = runtime.default_allocator()
	jobs := make([]Job, len(folders), context.temp_allocator)
	threads := make([]^thread.Thread, len(folders), context.temp_allocator)
	for &j, i in jobs {
		j.folder, j.out = folders[i], texture.cooked_name(t.settings.cache, folders[i], .Folder)
		threads[i] = thread.create_and_start_with_data(&j, proc(data: rawptr) {
			j := (^Job)(data)
			how := texture.DEFAULT_COOK
			how.page = PAGE
			_, problem := texture.cook(j.folder, .Folder, j.out, how)
			if problem == "" {
				f: texture.File
				f, problem = texture.open_file(j.out)
				j.header = f.header
				texture.close_file(&f)
			}
			j.problem = strings.clone(problem)
			free_all(context.temp_allocator)
		}, runtime.default_context())
	}
	headers = make([]texture.Header, len(folders), context.temp_allocator)
	for x, i in threads {
		thread.join(x)
		thread.destroy(x)
		headers[i] = jobs[i].header
		if problem == "" do problem = strings.clone(jobs[i].problem, context.temp_allocator)
		delete(jobs[i].problem)
	}
	return
}

plain_sheet :: proc(kind: texture.Kind) -> int { return kind == .Data ? 1 : 0 }

// Pictures that are not there yet, and pages that are on their way or that the GPU may still ask for.
textures_pending :: proc(t: ^Textures) -> (n: int) {
	sync.guard(&t.guard)
	for p in t.pictures do if p.state != .Ready && p.state != .Missing || p.next != nil do n += 1
	for c in t.cells do if c.state != .Free && c.state != .Copied do n += 1
	if n == 0 && len(t.pictures) > 0 && t.quiet <= 2 * LATE do n = 1
	return
}

// Looks whether files have changed, and cooks those pictures again. The old ones stay until the new ones are there.
textures_look_at_files :: proc(t: ^Textures) {
	sync.guard(&t.guard)
	for p in t.pictures do if (p.state == .Ready || p.state == .Missing) && p.next == nil {
		if at := source_time(p.path, p.kind); at != p.changed do p.state = .Waiting
	}
	sync.cond_signal(&t.cook)
}

@(private)
source_time :: proc(path: string, kind: texture.Kind) -> (newest: time.Time) {
	files, _ := texture.sources_of(path, kind)
	for f in files do if f != "" do if at, err := os.last_write_time_by_name(f); err == nil && time.diff(newest, at) > 0 do newest = at
	return
}

// ---------------------------------------------------------------- threads

// Opens pictures, and cooks those whose files are newer than what was made from them.
@(private = "file")
open_pictures :: proc(data: rawptr) {
	t := (^Textures)(data)
	for {
		p: ^Paged_Picture
		{
			sync.guard(&t.guard)
			for p == nil {
				if t.quit do return
				for q in t.pictures do if q.state == .Waiting {
					p = q
					break
				}
				if p == nil do sync.cond_wait(&t.cook, &t.guard)
			}
			p.state = .Opening
		}
		changed := source_time(p.path, p.kind)
		name := texture.cooked_name(t.settings.cache, p.path, p.kind)
		problem: string
		// Without its sources, what was cooked from them before will do.
		if _, none := texture.sources_of(p.path, p.kind); none == "" || !os.exists(name) {
			how := texture.DEFAULT_COOK
			how.page = PAGE
			_, problem = texture.cook(p.path, p.kind, name, how)
		}
		f: ^texture.File
		if problem == "" {
			f = new(texture.File)
			if f^, problem = texture.open_file(name); problem != "" {
				free(f)
				f = nil
			}
		}
		{
			sync.guard(&t.guard)
			delete(p.problem)
			p.problem, p.changed = strings.clone(problem), changed
			if f != nil do p.next, p.state = f, .Opened
			else do p.state = p.file != nil ? .Ready : .Missing // the old one is better than none
		}
		free_all(context.temp_allocator)
	}
}

// Reads pages into their cells, the coarsest first.
@(private = "file")
read_cells :: proc(data: rawptr) {
	t := (^Textures)(data)
	for {
		at := -1
		cell: Page_Cell
		{
			sync.guard(&t.guard)
			for at < 0 {
				if t.quit do return
				for c, i in t.cells do if c.state == .Asked && (at < 0 || c.mip > t.cells[at].mip) do at = i
				if at < 0 do sync.cond_wait(&t.work, &t.guard)
			}
			t.cells[at].state = .Reading
			cell = t.cells[at]
		}
		problem := texture.read_page(cell.file, cell.local, t.staging.mapped[at * t.cell_bytes:][:t.cell_bytes])
		sync.guard(&t.guard)
		c := &t.cells[at]
		c.state, c.problem = problem == "" ? .Here : .Failed, problem
	}
}

// ---------------------------------------------------------------- every frame

// Before anything is drawn that reads pictures. `width` and `height` are of what will be drawn.
textures_frame :: proc(t: ^Textures, width, height: int) {
	profile.zone("textures")
	t.frame += 1
	t.now = (t.now + 1) % SEEN_COPIES
	for &c in t.caches do texture.next_frame(&c)
	n := &t.numbers
	n.copied, n.bytes = 0, 0
	t.quiet += 1

	gpu.begin_copies()
	{
		// Threads hold this only to change a few words.
		sync.guard(&t.guard)
		take_pictures(t)
		take_cells(t)
		read_wishes(t)
	}
	for &c, i in t.caches {
		// An empty place rests until no frame reads it any more, and pages are only asked for when there is one. With too
		// few of them, those that rest would hold up what is on its way.
		if !t.frozen do texture.keep_free(&c, min(t.settings.per_frame * (gpu.FRAMES_IN_FLIGHT + LATE), len(c.slots) / 4))
		base, offset := i == 0 ? 0 : TABLE_PAGES[0], i == 0 ? u32(0) : u32(t.settings.folder_layers * SHEET_SLOTS)
		// Neighbours go together, even with a few in between that have not changed.
		slice.sort_by(c.dirty[:], proc(a, b: [2]int) -> bool { return a[0] < b[0] })
		joined := 0
		for d in c.dirty {
			if joined > 0 && d[0] <= c.dirty[joined - 1][1] + 32 do c.dirty[joined - 1][1] = max(c.dirty[joined - 1][1], d[1])
			else {
				c.dirty[joined] = d
				joined += 1
			}
		}
		for d in c.dirty[:joined] {
			from := slice.clone(c.table[d[0]:d[1]], context.temp_allocator)
			for &e in from do e.slot += offset
			gpu.copy_range(gpu.upload_slice(from), t.table, (base + d[0]) * size_of(texture.Entry), len(from) * size_of(texture.Entry))
		}
		clear(&c.dirty)
	}
	gpu.end_copies()
	settle_bias(t)

	sheets := make([]Sheet, len(t.pictures) + 2, context.temp_allocator)
	sheets[0].mean = {pack({0.71, 0.71, 0.71, 0.5}), pack({0.5, 0.5, 0, 1}), pack({0.71, 1, 0, 1})}
	sheets[1].mean = {pack({0.5, 0.5, 0.71, 1}), sheets[0].mean[1], sheets[0].mean[2]}
	sheets[0].first[0] = u32(t.frame)
	sheets[0].first[1] = transmute(u32)(t.numbers.bias + t.extra_bias)
	// Another point of the coarse pixels in every frame, so that small things are met sooner or later.
	turn := t.frame / WISH_EVERY
	for size, k in ([2]int{width, height}) {
		base := k == 0 ? 2 : 3
		at, part := 0.0, 1.0
		for n := turn % 64 + 1; n > 0; n /= base {
			part /= f64(base)
			at += part * f64(n % base)
		}
		sheets[0].first[2 + k] = transmute(u32)f32((at - 0.5) * 2 * WISH_SCALE / f64(max(size, 1)))
	}
	for p, i in t.pictures {
		s := &sheets[i + 2]
		s.mean = sheets[plain_sheet(p.kind)].mean
		if p.space < 0 do continue
		h := &p.file.header
		for k in 0 ..< int(h.planes) do s.mean[k] = pack(h.mean[k])
		k := cache_of(p.kind)
		c := &t.caches[k]
		if !texture.ready(c, p.space) do continue
		at := c.spaces[p.space]
		base := (k == 0 ? 0 : TABLE_PAGES[0]) + at.first
		grids := len(at.layout.grids)
		for f, m in at.layout.first do s.first[m] = u32(base + f)
		s.first[grids] = u32(base + at.count - 1)
		s.shape = 1 << 31 | u32(math.ilogb(f64(h.width))) | u32(math.ilogb(f64(h.height))) << 5 | u32(grids) << 10
	}
	t.sheets = gpu.upload_slice(sheets)
	profile.counter("texture upload", f64(n.bytes), .Bytes)
}

@(private = "file")
pack :: proc(v: [4]f32) -> (p: u32) {
	for x, i in v do p |= u32(clamp(x, 0, 1) * 255 + 0.5) << uint(i * 8)
	return
}

@(private)
cache_of :: proc(kind: texture.Kind) -> int { return kind == .Folder ? 0 : 1 }

// Those that a thread has opened get their part of the table, and their last page is fetched.
@(private = "file")
take_pictures :: proc(t: ^Textures) {
	for p, i in t.pictures {
		k := cache_of(p.kind)
		c := &t.caches[k]
		if p.next != nil && p.readers == 0 {
			h := &p.next.header
			if p.space >= 0 do leave_space(t, p)
			drop_file(p.file)
			p.file, p.next, p.bad = p.next, nil, 0
			if room := TABLE_PAGES; !texture.fits(c, int(h.pages), room[k]) || int(h.page) != PAGE {
				p.state = .Missing
				delete(p.problem)
				p.problem = fmt.aprintf("%s: there is no room for so many pages", p.path)
				continue
			}
			p.space = texture.add_space(c, int(h.width), int(h.height), int(h.page))
			for len(t.owners[k]) <= p.space do append(&t.owners[k], -1)
			t.owners[k][p.space] = i
			p.state = .Coming
		}
		if p.state != .Coming do continue
		s := c.spaces[p.space]
		if texture.ready(c, p.space) do p.state = .Ready
		else if last := s.first + s.count - 1; !c.coming[last] do ask(t, k, last, 0)
	}
}

@(private = "file")
leave_space :: proc(t: ^Textures, p: ^Paged_Picture) {
	k := cache_of(p.kind)
	texture.remove_space(&t.caches[k], p.space)
	t.owners[k][p.space] = -1
	p.space = -1
}

// Copies pages that have arrived, and sorts out those that nobody waits for any more.
@(private = "file")
take_cells :: proc(t: ^Textures) {
	order := make([dynamic]int, context.temp_allocator)
	for &c, i in t.cells {
		p := c.state == .Free ? nil : t.pictures[c.picture]
		#partial switch c.state {
		case .Copied:
			if t.frame >= c.free_at do c.state = .Free
		case .Asked:
			old := p.next != nil
			// The last page of a picture is always wanted.
			if !old && (c.mip == max(int) || t.frame - c.wanted < 30) do break
			texture.stop_page(&t.caches[cache_of(p.kind)], c.page)
			p.readers -= 1
			c.state = .Free
			t.numbers.dropped += 1
		case .Failed:
			if c.tries < 2 && p.next == nil {
				c.tries += 1
				c.state = .Asked
				sync.cond_signal(&t.work)
				break
			}
			// It stays on its way for good, so nobody asks again. What stands in for it goes on doing so.
			p.readers -= 1
			p.bad += 1
			t.numbers.failed += 1
			if p.problem == "" do p.problem = fmt.aprintf("%s: %s", p.path, c.problem)
			if c.mip == max(int) do p.state = .Missing
			c.state = .Free
		case .Here: append(&order, i)
		}
	}
	context.user_ptr = t
	slice.sort_by(order[:], proc(a, b: int) -> bool {
		t := (^Textures)(context.user_ptr)
		return t.cells[a].mip > t.cells[b].mip
	})
	for i in order {
		if t.numbers.copied >= t.settings.per_frame do break
		cell := &t.cells[i]
		p := t.pictures[cell.picture]
		k := cache_of(p.kind)
		c := &t.caches[k]
		last := cell.mip == max(int)
		if t.frozen && !last do continue
		slot, ok := texture.take_slot(c, cell.page, last)
		if !ok {
			if last {
				c.coming[cell.page] = true // it waits for a place, however long that takes
				continue
			}
			p.readers -= 1
			cell.state = .Free
			continue
		}
		copy_page(t, k, slot, i, &p.file.header)
		texture.place_page(c, cell.page, slot)
		p.readers -= 1
		cell.state, cell.free_at = .Copied, t.frame + gpu.FRAMES_IN_FLIGHT
		n := &t.numbers
		n.copied += 1
		n.copied_all += 1
		n.bytes += int(p.file.header.page_bytes)
		n.bytes_all += int(p.file.header.page_bytes)
		n.latency[n.latencies % len(n.latency)] = f32(time.duration_milliseconds(time.tick_since(cell.asked)))
		n.latencies += 1
		t.quiet = 0
	}
}

@(private = "file")
copy_page :: proc(t: ^Textures, cache, slot, cell: int, h: ^texture.Header) {
	number := slot + (cache == 0 ? 0 : t.settings.folder_layers * SHEET_SLOTS)
	side := texture.page_side(PAGE)
	place := [2]int{number % SHEET_PAGES, number / SHEET_PAGES % SHEET_PAGES} * side
	at := cell * t.cell_bytes
	for format, plane in h.formats[:h.planes] do for level in 0 ..< texture.LEVELS {
		gpu.copy_blocks({t.staging, at}, t.pools[plane], {place.x >> uint(level), place.y >> uint(level)}, side >> uint(level), number / SHEET_SLOTS, level)
		at += texture.level_bytes(format, PAGE, level)
	}
}

// What shaders asked for some frames ago. The coarsest of the missing pages come first, so that something better than
// before shows soon.
@(private = "file")
read_wishes :: proc(t: ^Textures) {
	n := &t.numbers
	b := &t.seen[t.now]
	words := slice.reinterpret([]u64, b.mapped[:b.size])
	t.heard = t.noted[t.now]
	if t.heard do n.seen, n.missing = 0, 0
	behind := 0
	defer if t.heard do n.coarser = f32(behind) / f32(max(n.seen, 1))
	t.noted[t.now] = false
	Wish :: struct { cache, page, mip: int }
	wishes := make([dynamic]Wish, context.temp_allocator)
	for &word, w in words {
		for word != 0 {
			bit := int(intrinsics.count_trailing_zeros(word))
			word &= word - 1
			page := w * 64 + bit
			k := page < TABLE_PAGES[0] ? 0 : 1
			if k == 1 do page -= TABLE_PAGES[0]
			c := &t.caches[k]
			if page >= len(c.table) || c.spaces[c.owner[page]].free do continue // its picture has gone meanwhile
			n.seen += 1
			if c.in_slot[page] == texture.NO_PAGE do n.missing += 1
			behind += int(c.table[page].coarser)
			s := &c.spaces[c.owner[page]]
			// All that lie between it and what is there.
			for at := page; true; {
				there := c.in_slot[at] != texture.NO_PAGE
				mip, x, y := texture.page_place(s.layout, at - s.first)
				if texture.use_page(c, at) do append(&wishes, Wish{k, at, mip})
				else if c.coming[at] do for &cell in t.cells do if cell.page == at && cell.state == .Asked && cache_of(t.pictures[cell.picture].kind) == k do cell.wanted = t.frame
				if there || at == s.first + s.count - 1 do break
				at = s.first + texture.parent_page(s.layout, mip, x, y)
			}
		}
	}
	if t.frozen do return
	slice.sort_by(wishes[:], proc(a, b: Wish) -> bool { return a.mip > b.mip })
	// No more than there are places for, now or in some frames: they would be read for nothing.
	places: [2]int
	for &c, k in t.caches {
		for s in c.slots do if s.page == texture.NO_PAGE do places[k] += 1
	}
	for c in t.cells do if c.state != .Free && c.state != .Copied do places[cache_of(t.pictures[c.picture].kind)] -= 1
	short := false
	for w in wishes {
		if t.caches[w.cache].coming[w.page] do continue // several pages have the same one above them
		if places[w.cache] <= 0 {
			short = true
			continue
		}
		if !ask(t, w.cache, w.page, w.mip) do break
		places[w.cache] -= 1
	}
	if len(wishes) > 0 && !short do t.quiet = 0
}

// What shaders write keeps the GPU from leaving out what lies behind something else, so those that draw the picture do
// not ask for pages (3.3 ms for a cliff at 1080p). This draws the same things once more, much smaller and without any
// colours. Glass and decals ask for themselves.
@(private)
textures_draw_wishes :: proc(r: ^Renderer, t: ^Textures, frame: gpu.Buffer_Slice) {
	if t.frame % WISH_EVERY != 0 || len(t.pictures) == 0 do return
	fit(&t.wishes, "texture wishes", (r.scene.desc.width + WISH_SCALE - 1) / WISH_SCALE, (r.scene.desc.height + WISH_SCALE - 1) / WISH_SCALE, .D32F, {.Target})
	gpu.begin_render("texture wishes", {}, t.wishes)
	materials := r.settings.materials != nil && r.settings.materials.pages == t
	if materials && with_things(r.settings) do things_draw(r, &r.things.view, .Wish, {}, frame, {})
	if materials && with_crowd(r.settings) && crowd_has_materials(r) {
		crowd_draw(r, r.crowd.picture, .Crowd_Wish, {}, {}, frame)
		if crowd_asks_depth(r) do crowd_draw(r, r.crowd.late, .Crowd_Wish, {}, {}, frame)
	}
	// Last, as in the picture: what stands before it hides most of it.
	if r.settings.terrain && r.terrain.material != nil && r.terrain.material.pages == t do terrain_draw_patches(r, r.terrain.wishes, frame, r.terrain.planet.draws[:], 0, r.terrain.index_count)
	gpu.end_render()
	t.noted[t.now] = true
}

@(private = "file")
ask :: proc(t: ^Textures, cache, page, mip: int) -> bool {
	c := &t.caches[cache]
	owner := t.owners[cache][c.owner[page]]
	p := t.pictures[owner]
	if p.next != nil do return true // will be asked for again when the new one is there
	for &cell in t.cells do if cell.state == .Free {
		s := c.spaces[p.space]
		last := page == s.first + s.count - 1
		cell = {state = .Asked, picture = owner, file = p.file, page = page, local = page - s.first, mip = last ? max(int) : mip, wanted = t.frame, asked = time.tick_now()}
		p.readers += 1
		texture.start_page(c, page)
		sync.cond_signal(&t.work)
		return true
	}
	return false
}

// When more is seen than fits, everything gets a little coarser instead of some of it staying blurred, and finer again
// when there is plenty of room. In between nothing changes, or it would go up and down for ever.
@(private = "file")
settle_bias :: proc(t: ^Textures) {
	b := &t.numbers.bias
	if t.frozen || !t.heard do return
	full: f32
	for &c in t.caches {
		used := 0
		for s in c.slots do if s.page != texture.NO_PAGE && (s.pinned || c.frame - s.used < 2 * WISH_EVERY) do used += 1
		full = max(full, f32(used) / f32(len(c.slots)))
	}
	t.numbers.full = full
	// Some places are always empty, so that pages can come.
	t.crowded = full > 0.7 ? t.crowded + 1 : 0
	t.roomy = full < 0.45 ? t.roomy + 1 : 0
	if t.crowded >= 8 {
		b^ = min(b^ + 0.25, 4)
		t.crowded = 0
	}
	// A quarter of a mip finer needs up to 1.41 times as many pages, which must not make it crowded again.
	if t.roomy >= 30 {
		b^ = max(b^ - 0.25, 0)
		t.roomy = 0
	}
}
