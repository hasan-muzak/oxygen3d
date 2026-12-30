package render

import "../gpu"
import "../profile"
import "../texture"
import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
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
TABLE_PAGES :: [CACHES]int{196_608, 48_896, 16_640} // of folders, of single pictures and of those that hold light
@(private)
TABLE_FIRST :: [CACHES]int{0, 196_608, 245_504}
@(private)
CACHES :: 3
@(private)
ALL_PAGES :: 262_144
@(private)
MAX_SHEETS :: 2048 // pictures
@(private)
SEEN_COPIES :: gpu.FRAMES_IN_FLIGHT + 1
@(private)
WISH_EVERY :: 2 // frames
@(private)
GUESS_EVERY :: 4 // frames, while the camera moves. Not a multiple of WISH_EVERY away from it
@(private)
LATE :: SEEN_COPIES + WISH_EVERY // frames until a wish is heard
@(private)
WISH_SCALE :: 8 // pixels of the picture for one that asks. Must match shaders/pages.slang

Texture_Settings :: struct {
	folder_layers: int, // at most; 256 pages each, 20.6 MB with all three planes. They come and go as they are needed
	single_layers: int, // at most; 256 pages each, 6.9 MB
	light_layers:  int, // at most; the same size
	limit:         int, // pages that may be used of each of the three; 0 for all
	cells:         int, // pages that can be on their way at once, 70 KB each
	per_frame:     int, // pages copied to the GPU in one frame at most
	readers:       int,
	ahead:         f64, // seconds: pages are fetched for where the camera will be then, too; 0 to leave that out
	cache:         string, // folder for cooked files
}

DEFAULT_TEXTURES :: Texture_Settings{folder_layers = 8, single_layers = 4, light_layers = 4, cells = 192, per_frame = 48, readers = 2, ahead = 0.12, cache = "build/textures"}

// Must match Sheet in shaders/pages.slang. The first two stand for what is not there, and the first also says what holds
// for the whole frame.
@(private)
Sheet :: struct {
	shape: u32, // binary logarithms of width and height, 5 bits each, then the number of grids; the highest bit: is there; the one below: holds light
	mean:  [3]u32, // 4 bytes for each plane, or the three floats of light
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
	light:   bool,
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
	caches:   [CACHES]texture.Cache, // folders, single pictures, and those that hold light
	owners:   [CACHES][dynamic]int, // of each space: the picture
	layers:   [CACHES]int, // there are now, for each cache; those for folders come first in the pools, light has its own
	allowed:  int, // bytes for the pools, see memory.odin; 0 before anyone has said
	rest:     int, // frames until the pools may change their size again
	idle:     [CACHES]int, // frames in which a layer less would have done
	resized:  int, // times
	asked_for: [CACHES]int, // layers, by grow_pools
	short:    [CACHES]bool, // a page found no place
	filled:   [CACHES]f32, // share of the places that hold something seen just now
	pools:    [4]gpu.Texture, // colour with height, slope, roughness with occlusion; light
	table:    gpu.Buffer,
	seen:     [SEEN_COPIES]gpu.Buffer,
	noted:    [SEEN_COPIES]bool, // by things, not only by glass and decals
	guessed:  [SEEN_COPIES]bool, // from where the camera is going to be
	wishes:   gpu.Texture, // only depth
	now:      int,
	frame:    int,
	pictures: [dynamic]^Paged_Picture, // number + 2 is the sheet
	cells:    []Page_Cell,
	staging:  []gpu.Buffer, // for so many cells each; only as many as are needed
	calm:     int, // frames in which the last of them was not used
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
	extra_bias: f32, // set by the app and the panel
}

open_textures :: proc(t: ^Textures, settings := DEFAULT_TEXTURES) {
	t.allocator = context.allocator
	t.settings = settings
	for l in ([]^int{&t.settings.folder_layers, &t.settings.single_layers, &t.settings.light_layers}) do l^ = max(l^, 1)
	t.settings.cells = clamp(settings.cells, 8, 1024)
	t.layers = {1, 0, 0}
	texture.init_cache(&t.caches[0], places_in(t, 1), gpu.FRAMES_IN_FLIGHT)
	for &c in t.caches[1:] do texture.init_cache(&c, 0, gpu.FRAMES_IN_FLIGHT)
	for &c in t.caches do c.patience = LATE + WISH_EVERY
	for &p, i in t.pools do p = make_pool(t, i)
	t.table = gpu.create_buffer("texture table", ALL_PAGES * size_of(texture.Entry), false)
	for &b in t.seen {
		b = gpu.create_buffer("texture wishes", ALL_PAGES / 8, true, unordered = true)
		mem.zero(b.mapped, b.size)
	}
	t.cell_bytes = mem.align_forward_int(texture.plane_bytes(.BC7, PAGE) + 2 * texture.plane_bytes(.BC5, PAGE), 256)
	t.cells = make([]Page_Cell, t.settings.cells)
	t.staging = make([]gpu.Buffer, (len(t.cells) + CELLS_TOGETHER - 1) / CELLS_TOGETHER)
	t.sampler = gpu.create_page_sampler()
	for _ in 0 ..< max(settings.readers, 1) do append(&t.threads, thread.create_and_start_with_data(t, read_cells, context))
	append(&t.threads, thread.create_and_start_with_data(t, open_pictures, context))
}

@(private)
CELLS_TOGETHER :: 32

@(private = "file")
places_in :: proc(t: ^Textures, layers: int) -> int {
	return min(layers * SHEET_SLOTS, t.settings.limit > 0 ? max(t.settings.limit, 16) : max(int))
}

@(private = "file")
pool_layers :: proc(layers: [CACHES]int, pool: int) -> int {
	switch pool {
	case 0: return layers[0] + layers[1]
	case 3: return layers[2]
	}
	return layers[0]
}

// Layers in the pools before those of a cache.
@(private = "file")
layers_before :: proc(layers: [CACHES]int, cache: int) -> int { return cache == 1 ? layers[0] : 0 }

@(private = "file")
most_layers :: proc(t: ^Textures, cache: int) -> int {
	return [CACHES]int{t.settings.folder_layers, t.settings.single_layers, t.settings.light_layers}[cache]
}

@(private = "file")
all_bytes :: proc(layers: [CACHES]int) -> (n: int) {
	for l, k in layers do n += l * layer_bytes(k)
	return
}

@(private = "file")
make_pool :: proc(t: ^Textures, pool: int) -> gpu.Texture {
	layers := pool_layers(t.layers, pool)
	// Shaders have something bound even when no picture holds light.
	side := layers > 0 ? SHEET_PAGES * texture.page_side(PAGE) : 8
	return gpu.create_texture({
		label = "texture pages", width = side, height = side, format = pool == 0 ? .BC7 : pool == 3 ? .BC6H : .BC5, usage = {.Sampled}, levels = texture.LEVELS,
		layers = max(layers, 1),
	})
}

// Bytes of one more layer.
@(private)
layer_bytes :: proc(cache: int) -> int {
	pixels := SHEET_PAGES * texture.page_side(PAGE)
	return (pixels * pixels * 5 / 4) * (cache == 0 ? 3 : 1)
}

@(private)
textures_want :: proc(t: ^Textures) -> (w: Memory_Want) {
	for p in t.pools do w.now += gpu.texture_bytes(p)
	for &c, k in t.caches do if k == 0 || len(c.spaces) > 0 {
		w.least += layer_bytes(k)
		w.wanted += layer_bytes(k) * most_layers(t, k)
	}
	return
}

// Other pools take the place of the old ones, which stay until no frame on its way reads them any more. Between
// begin_copies and end_copies.
@(private = "file")
set_layers :: proc(t: ^Textures, cache, layers: int) {
	profile.zone("texture pools")
	c := &t.caches[cache]
	was := t.layers
	moves := texture.resize_cache(c, places_in(t, layers))
	t.layers[cache] = max(layers, (len(c.slots) + SHEET_SLOTS - 1) / SHEET_SLOTS)
	if t.layers == was do return
	for &p, i in t.pools {
		if pool_layers(was, i) == pool_layers(t.layers, i) do continue
		old := p
		p = make_pool(t, i)
		if n := i == 3 ? min(was[2], t.layers[2]) : min(was[0], t.layers[0]); n > 0 do gpu.copy_some_layers(old, p, 0, 0, n)
		if n := min(was[1], t.layers[1]); i == 0 && n > 0 do gpu.copy_some_layers(old, p, was[0], t.layers[0], n)
		for m in moves {
			from, to := m.from + layers_before(was, cache) * SHEET_SLOTS, m.to + layers_before(t.layers, cache) * SHEET_SLOTS
			a, b := slot_place(from), slot_place(to)
			side := texture.page_side(PAGE)
			for level in 0 ..< uint(texture.LEVELS) do gpu.copy_square(old, p, {a.x >> level, a.y >> level}, {b.x >> level, b.y >> level}, side >> level, from / SHEET_SLOTS, to / SHEET_SLOTS, int(level))
		}
		gpu.destroy_texture(&old)
	}
	if cache == 0 do texture.mark_all(&t.caches[1]) // they lie behind the folders
	t.rest, t.resized, t.idle = 8, t.resized + 1, {}
}

// Pixels from the corner of its layer.
@(private)
slot_place :: proc(slot: int) -> [2]int { return [2]int{slot % SHEET_PAGES, slot / SHEET_PAGES % SHEET_PAGES} * texture.page_side(PAGE) }

// Grows while more is seen than there is comfortable room for and there is memory for it, and shrinks when memory gets
// short, or when for a long time less would have done.
@(private = "file")
settle_layers :: proc(t: ^Textures) {
	for &c, k in t.caches do if len(c.spaces) > 0 && t.layers[k] == 0 {
		set_layers(t, k, 1)
		return
	}
	for l, k in t.asked_for do if l > t.layers[k] {
		set_layers(t, k, l)
		t.asked_for[k] = 0
		return
	}
	t.rest -= 1
	if t.rest > 0 || t.frozen do return
	now := all_bytes(t.layers)
	if t.allowed > 0 && now > t.allowed {
		// From the one that needs it least.
		best := -1
		for l, k in t.layers do if l > 1 && (best < 0 || t.filled[k] < t.filled[best]) do best = k
		if best >= 0 do set_layers(t, best, max(1, t.layers[best] - (now - t.allowed + layer_bytes(best) - 1) / layer_bytes(best)))
		return
	}
	for l, k in t.layers {
		if l == 0 || t.settings.limit > 0 do continue
		if (t.filled[k] > 0.55 || t.short[k]) && can_grow(t, k) {
			set_layers(t, k, l + 1)
			return
		}
		t.idle[k] = l > 1 && t.filled[k] * f32(l) / f32(l - 1) < 0.35 ? t.idle[k] + 1 : 0
		if t.idle[k] > 900 {
			set_layers(t, k, l - 1)
			return
		}
	}
}

@(private = "file")
can_grow :: proc(t: ^Textures, k: int) -> bool {
	return t.settings.limit == 0 && t.layers[k] < most_layers(t, k) && (t.allowed == 0 || all_bytes(t.layers) + layer_bytes(k) <= t.allowed)
}

// Makes room ahead of time, for instance before a place with many pictures comes. It goes again when it is not used.
grow_pools :: proc(t: ^Textures, layers: [CACHES]int) {
	for l, k in layers do t.asked_for[k] = min(l, most_layers(t, k))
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
	for &b in t.staging do gpu.destroy_buffer(&b)
	delete(t.staging)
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

// Throws out all pages, to see how they come back. The coarsest of every picture stay.
forget_pages :: proc(t: ^Textures) {
	sync.guard(&t.guard)
	for &c in t.caches do texture.clear_cache(&c)
}

// Milliseconds from the wish for a page to its place in memory, of the last ones: the middle one, and what 95 of 100 stay below.
page_latency :: proc(t: ^Textures) -> (middle, slow: f32) {
	n := min(t.numbers.latencies, len(t.numbers.latency))
	if n == 0 do return
	sorted := slice.clone(t.numbers.latency[:n], context.temp_allocator)
	slice.sort(sorted)
	return sorted[n / 2], sorted[n * 95 / 100]
}

// Pages of everything that is drawn; see textures_pending.
pictures_pending :: proc(r: ^Renderer) -> (n: int) {
	for t in textures_in_use(r) do n += textures_pending(t)
	if with_ground_pages(r) do n += ground_pages_pending(&r.terrain.pages)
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
	p := new_clone(Paged_Picture{path = strings.clone(path), kind = kind, light = kind == .Picture && texture.is_light(path), space = -1})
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

// Whether files are still being made, which may take many seconds for each.
textures_cooking :: proc(r: ^Renderer) -> bool {
	for t in textures_in_use(r) {
		sync.guard(&t.guard)
		for p in t.pictures do if p.state == .Waiting || p.state == .Opening do return true
	}
	return false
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
		problem := texture.read_page(cell.file, cell.local, t.staging[at / CELLS_TOGETHER].mapped[at % CELLS_TOGETHER * t.cell_bytes:][:t.cell_bytes])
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
		sync.guard(&t.guard)
		settle_layers(t)
		spare_cells(t)
	}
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
		firsts := TABLE_FIRST
		base, offset := firsts[i], u32(layers_before(t.layers, i) * SHEET_SLOTS)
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
		if p.light {
			s.mean = transmute([3]u32)h.mean[0].rgb
			s.shape = 1 << 30
		} else do for k in 0 ..< int(h.planes) do s.mean[k] = pack(h.mean[k])
		k := cache_of(p)
		c := &t.caches[k]
		if !texture.ready(c, p.space) do continue
		at := c.spaces[p.space]
		firsts := TABLE_FIRST
		base := firsts[k] + at.first
		grids := len(at.layout.grids)
		for f, m in at.layout.first do s.first[m] = u32(base + f)
		s.first[grids] = u32(base + at.count - 1)
		s.shape |= 1 << 31 | u32(math.ilogb(f64(h.width))) | u32(math.ilogb(f64(h.height))) << 5 | u32(grids) << 10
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
cache_of :: proc(p: ^Paged_Picture) -> int { return p.kind == .Folder ? 0 : p.light ? 2 : 1 }

// Those that a thread has opened get their part of the table, and their last page is fetched.
@(private = "file")
take_pictures :: proc(t: ^Textures) {
	for p, i in t.pictures {
		k := cache_of(p)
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
	k := cache_of(p)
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
			texture.stop_page(&t.caches[cache_of(p)], c.page)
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
		k := cache_of(p)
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
	number := slot + layers_before(t.layers, cache) * SHEET_SLOTS
	side := texture.page_side(PAGE)
	place := slot_place(number)
	at := cell % CELLS_TOGETHER * t.cell_bytes
	for format, plane in h.formats[:h.planes] do for level in 0 ..< texture.LEVELS {
		gpu.copy_blocks({t.staging[cell / CELLS_TOGETHER], at}, t.pools[cache == 2 ? 3 : plane], {place.x >> uint(level), place.y >> uint(level)}, side >> uint(level), number / SHEET_SLOTS, level)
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
	guess := t.guessed[t.now]
	t.heard = t.noted[t.now] && !guess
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
			firsts := TABLE_FIRST
			k := CACHES - 1
			for page < firsts[k] do k -= 1
			page -= firsts[k]
			c := &t.caches[k]
			if page >= len(c.table) || c.spaces[c.owner[page]].free do continue // its picture has gone meanwhile
			if !guess {
				n.seen += 1
				if c.in_slot[page] == texture.NO_PAGE do n.missing += 1
				behind += int(c.table[page].coarser)
			}
			s := &c.spaces[c.owner[page]]
			// All that lie between it and what is there.
			for at := page; true; {
				there := c.in_slot[at] != texture.NO_PAGE
				mip, x, y := texture.page_place(s.layout, at - s.first)
				if texture.use_page(c, at) do append(&wishes, Wish{k, at, mip})
				else if c.coming[at] do for &cell in t.cells do if cell.page == at && cell.state == .Asked && cache_of(t.pictures[cell.picture]) == k do cell.wanted = t.frame
				if there || at == s.first + s.count - 1 do break
				at = s.first + texture.parent_page(s.layout, mip, x, y)
			}
		}
	}
	if t.frozen do return
	slice.sort_by(wishes[:], proc(a, b: Wish) -> bool { return a.mip > b.mip })
	// No more than there are places for, now or in some frames: they would be read for nothing.
	places: [CACHES]int
	for &c, k in t.caches {
		for s in c.slots do if s.page == texture.NO_PAGE do places[k] += 1
	}
	for c in t.cells do if c.state != .Free && c.state != .Copied do places[cache_of(t.pictures[c.picture])] -= 1
	// What may be seen soon must not take the last places from what is seen now.
	if guess do for &p, k in places do p -= len(t.caches[k].slots) / 8
	short := false
	if t.heard do t.short = {}
	for w in wishes {
		if t.caches[w.cache].coming[w.page] do continue // several pages have the same one above them
		if places[w.cache] <= 0 {
			if !guess do short, t.short[w.cache] = true, true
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
textures_draw_wishes :: proc(r: ^Renderer, t: ^Textures, now: Frame_Constants, camera: Camera, cut: bool) {
	// In between, now and then, a look at what comes next.
	guess := t.frame % WISH_EVERY != 0
	if len(t.pictures) == 0 || guess && (t.settings.ahead <= 0 || t.frame % GUESS_EVERY != 1 || cut || t.frozen) do return
	fit(&t.wishes, "texture wishes", (r.scene.desc.width + WISH_SCALE - 1) / WISH_SCALE, (r.scene.desc.height + WISH_SCALE - 1) / WISH_SCALE, .D32F, {.Target})
	k := now
	if guess && !look_ahead(r, &k, camera, t.settings.ahead) do return
	t.guessed[t.now] = guess
	frame := gpu.upload(&k)
	gpu.begin_render("texture wishes", {}, t.wishes)
	materials := r.settings.materials != nil && r.settings.materials.pages == t
	if materials && with_things(r.settings) do things_draw(r, &r.things.view, .Wish, {}, frame, {})
	if materials && with_crowd(r.settings) && crowd_has_materials(r) {
		crowd_draw(r, r.crowd.picture, .Crowd_Wish, {}, {}, frame)
		if crowd_asks_depth(r) do crowd_draw(r, r.crowd.late, .Crowd_Wish, {}, {}, frame)
	}
	// Last, as in the picture: what stands before it hides most of it.
	if r.settings.terrain && r.terrain.material != nil && r.terrain.material.pages == t {
		way := with_ground_pages(r) ? Ground_Way.Wish : .Layers
		terrain_draw_patches(r, way == .Wish ? r.terrain.pages.wish : r.terrain.wishes, frame, r.terrain.planet.draws[:], 0, r.terrain.index_count, way)
	}
	gpu.end_render()
	t.noted[t.now] = true
}

// Gives back memory that pages came through, when much less of it is needed.
@(private = "file")
spare_cells :: proc(t: ^Textures) {
	last := len(t.staging) - 1
	for last > 0 && t.staging[last].native == nil do last -= 1
	if last <= 0 do return
	t.calm += 1
	for i in last * CELLS_TOGETHER ..< min((last + 1) * CELLS_TOGETHER, len(t.cells)) do if t.cells[i].state != .Free do t.calm = 0
	if t.calm < 300 do return
	gpu.destroy_buffer(&t.staging[last])
	t.calm = 0
}

// Puts the camera where it will be in some time if it goes on as in the last frame. No when that is hardly anywhere else.
// Bodies and tiles are still those that are seen now: what only then comes into view from the side is not among them.
look_ahead :: proc(r: ^Renderer, k: ^Frame_Constants, now: Camera, seconds: f64) -> bool {
	was := r.camera
	if was.fov_y == 0 || r.step <= 0 do return false
	times := seconds / r.step
	step := (now.position - was.position) * times
	// How the camera turned, applied once more to what it sees.
	basis :: proc(c: Camera) -> matrix[3, 3]f64 {
		return {c.right.x, c.up.x, c.forward.x, c.right.y, c.up.y, c.forward.y, c.right.z, c.up.z, c.forward.z}
	}
	angle, axis := linalg.angle_axis_from_quaternion(linalg.quaternion_from_matrix3(basis(now) * linalg.transpose(basis(was))))
	if angle > math.PI do angle -= 2 * math.PI
	angle = clamp(angle * times, -0.5, 0.5)
	if linalg.length(step) < 0.05 && abs(angle) < 0.01 do return false
	back := abs(angle) < 1e-6 ? linalg.identity(matrix[3, 3]f64) : linalg.matrix3_from_quaternion(linalg.quaternion_angle_axis(-angle, axis))
	move := -(back * step)
	m := matrix[4, 4]f32 {
		f32(back[0, 0]), f32(back[0, 1]), f32(back[0, 2]), f32(move.x),
		f32(back[1, 0]), f32(back[1, 1]), f32(back[1, 2]), f32(move.y),
		f32(back[2, 0]), f32(back[2, 1]), f32(back[2, 2]), f32(move.z),
		0, 0, 0, 1,
	}
	k.view_proj = k.view_proj * m
	k.eye.xyz = {f32(step.x), f32(step.y), f32(step.z)}
	return true
}

@(private = "file")
ask :: proc(t: ^Textures, cache, page, mip: int) -> bool {
	c := &t.caches[cache]
	owner := t.owners[cache][c.owner[page]]
	p := t.pictures[owner]
	if p.next != nil do return true // will be asked for again when the new one is there
	for &cell, i in t.cells do if cell.state == .Free {
		if b := &t.staging[i / CELLS_TOGETHER]; b.native == nil do b^ = gpu.create_buffer("texture pages on their way", t.cell_bytes * CELLS_TOGETHER, true)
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
	grows := false
	for &c, k in t.caches {
		if len(c.slots) == 0 do continue
		used := 0
		for s in c.slots do if s.page != texture.NO_PAGE && (s.pinned || c.frame - s.used < 2 * WISH_EVERY) do used += 1
		t.filled[k] = f32(used) / f32(len(c.slots))
		full = max(full, t.filled[k])
		grows |= t.filled[k] > 0.55 && can_grow(t, k)
	}
	t.numbers.full = full
	// Some places are always empty, so that pages can come.
	t.crowded = full > 0.7 && !grows ? t.crowded + 1 : 0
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
