// Pictures of which only the parts that are seen lie in memory. This package knows nothing about the GPU: it cooks pictures
// into files of pages (cook.odin), reads single pages (file.odin), and decides which pages stay (this file).
//
// A page is a square of pixels of one mip. The cache is a fixed number of slots; a table says for every page of every
// picture in which slot it lies, or which coarser page stands in for it. Every picture has one page, its last, that holds
// all of its small mips and never leaves, so there is always something to show.
package texture

import "core:slice"

// What the table holds for a page: the slot, and by how many mips that slot is coarser than what was asked for.
Entry :: bit_field u32 {
	slot:    u32 | 24,
	coarser: u32 | 8,
}

NO_PAGE :: -1

Slot :: struct {
	page:   int, // number in the table, or NO_PAGE
	used:   int, // frame in which it was last asked for
	uses:   int, // how often, halved again and again, so that it forgets
	came:   int, // frame in which it was filled
	free_at: int, // of an empty one: frame from which on nothing on its way to the GPU reads it any more
	pinned: bool,
}

// Where the pages of one picture lie in the table: mip after mip, each row after row, the page with the small mips last.
Space :: struct {
	first:  int,
	count:  int,
	layout: Layout,
	free:   bool,
}

Cache :: struct {
	slots:    []Slot,
	table:    [dynamic]Entry,
	in_slot:  [dynamic]i32, // of every page, or NO_PAGE
	coming:   [dynamic]bool, // was asked for and is on its way
	spaces:   [dynamic]Space,
	owner:    [dynamic]i32, // of every page: number in `spaces`
	dirty:    [dynamic][2]int, // ranges of the table that changed
	frame:    int,
	in_flight: int, // frames the GPU may be behind
	patience: int, // frames for which a page that was seen is safe
	hand:     int,
	evicted, filled, refused: int, // since the start
}

init_cache :: proc(c: ^Cache, slots, in_flight: int) {
	c.slots, c.in_flight = make([]Slot, slots), in_flight
	c.patience = in_flight + 1
	for &s in c.slots do s.page = NO_PAGE
}

destroy_cache :: proc(c: ^Cache) {
	for s in c.spaces do delete_layout(s.layout)
	delete(c.slots); delete(c.table); delete(c.in_slot); delete(c.coming); delete(c.spaces); delete(c.owner); delete(c.dirty)
	c^ = {}
}

// Whether a picture with so many pages still goes into a table of `limit`.
fits :: proc(c: ^Cache, pages, limit: int) -> bool {
	for s in c.spaces do if s.free && s.count == pages do return true
	return len(c.table) + pages <= limit
}

// Room in the table for a picture. Until its last page has come, `ready` says no and nothing may read it.
add_space :: proc(c: ^Cache, width, height, page: int) -> (space: int) {
	l := make_layout(width, height, page)
	for &s, i in c.spaces do if s.free && s.count == l.pages {
		s.layout, s.free = l, false
		return i
	}
	space = len(c.spaces)
	append(&c.spaces, Space{first = len(c.table), count = l.pages, layout = l})
	for _ in 0 ..< l.pages {
		append(&c.table, Entry{})
		append(&c.in_slot, NO_PAGE)
		append(&c.coming, false)
		append(&c.owner, i32(space))
	}
	return
}

// Its slots can be used again once the GPU is done with them.
remove_space :: proc(c: ^Cache, space: int) {
	s := &c.spaces[space]
	for p in s.first ..< s.first + s.count {
		if k := c.in_slot[p]; k != NO_PAGE do c.slots[k] = {page = NO_PAGE, free_at = c.frame + c.in_flight}
		c.in_slot[p], c.coming[p], c.table[p] = NO_PAGE, false, {}
	}
	mark_dirty(c, s.first, s.first + s.count)
	delete_layout(s.layout)
	s.layout, s.free = {}, true
}

ready :: proc(c: ^Cache, space: int) -> bool {
	s := c.spaces[space]
	return !s.free && c.in_slot[s.first + s.count - 1] != NO_PAGE
}

next_frame :: proc(c: ^Cache) {
	c.frame += 1
	if c.frame % 64 == 0 do for &s in c.slots do s.uses /= 2
}

// Notes that a page was seen. True when it has to be fetched; ask for it with `start_page` then.
use_page :: proc(c: ^Cache, page: int) -> (missing: bool) {
	k := c.in_slot[page]
	if k == NO_PAGE {
		// What stands in for it is needed for as long.
		if up := c.table[page]; c.in_slot[tail_of(c, page)] != NO_PAGE {
			c.slots[up.slot].used = c.frame
		}
		return !c.coming[page]
	}
	s := &c.slots[k]
	if s.used != c.frame do s.uses += 1
	s.used = c.frame
	return false
}

start_page :: proc(c: ^Cache, page: int) { c.coming[page] = true }
stop_page  :: proc(c: ^Cache, page: int) { c.coming[page] = false }

// Throws out pages until `wanted` slots are free or soon will be. A slot can be filled again once no frame on its way
// reads it, so this has to run some frames ahead.
keep_free :: proc(c: ^Cache, wanted: int) {
	free := 0
	for s in c.slots do if s.page == NO_PAGE do free += 1
	for ; free < wanted; free += 1 {
		best, best_score := NO_PAGE, min(int)
		for s, k in c.slots {
			if s.page == NO_PAGE || s.pinned do continue
			// Seen in the last frames, or only just come: throwing it out would mean to fetch it again at once.
			age := c.frame - s.used
			if age <= c.patience || c.frame - s.came <= 2 * c.in_flight do continue
			// Something that is seen again and again may be gone for longer.
			if score := age - min(s.uses, 32) * 8; score > best_score do best, best_score = k, score
		}
		if best == NO_PAGE do return
		throw_out(c, best)
	}
}

@(private)
throw_out :: proc(c: ^Cache, slot: int) {
	old := c.slots[slot].page
	c.slots[slot] = {page = NO_PAGE, free_at = c.frame + c.in_flight}
	c.in_slot[old] = NO_PAGE
	refill(c, old)
	c.evicted += 1
}

// Throws out everything but the pages that never leave.
clear_cache :: proc(c: ^Cache) {
	for s, k in c.slots do if s.page != NO_PAGE && !s.pinned do throw_out(c, k)
}

// A slot for a page that has arrived. The caller copies the page there, then calls `place_page`. When there is none the
// page is not coming any more, and will be asked for again.
take_slot :: proc(c: ^Cache, page: int, pinned := false) -> (slot: int, ok: bool) {
	for i in 0 ..< len(c.slots) {
		k := (c.hand + i) % len(c.slots)
		if s := c.slots[k]; s.page != NO_PAGE || s.free_at > c.frame do continue
		c.hand = k + 1
		c.slots[k] = {page = NO_PAGE, free_at = max(int), pinned = pinned}
		return k, true
	}
	c.refused += 1
	c.coming[page] = false
	return 0, false
}

// The page lies in the slot now, for all frames that are recorded from here on.
place_page :: proc(c: ^Cache, page, slot: int) {
	s := &c.slots[slot]
	s.page, s.used, s.came, s.free_at = page, c.frame, c.frame, 0
	c.in_slot[page], c.coming[page] = i32(slot), false
	c.filled += 1
	refill(c, page)
}

Move :: struct { from, to: int } // slots

// How many slots there must be at least: for the pages that never leave, and a few for all others.
least_slots :: proc(c: ^Cache) -> (n: int) {
	for s in c.slots do if s.pinned do n += 1
	return n + 16
}

// Another number of slots. With fewer of them the pages that were seen last stay. The caller has to copy the pages in
// `moves` (in the temporary allocator) to other memory than where they lie now, together with all that did not move, before
// the table is used again: until frames on their way are done, they read the old one.
resize_cache :: proc(c: ^Cache, slots: int) -> (moves: []Move) {
	out := make([dynamic]Move, context.temp_allocator)
	old := c.slots
	count := max(slots, least_slots(c))
	c.slots, c.hand = make([]Slot, count), 0
	for &s in c.slots do s.page = NO_PAGE // nothing reads the new memory yet, so all of it is free
	copy(c.slots, old)
	for &s in c.slots do if s.page == NO_PAGE do s = {page = NO_PAGE}
	if count < len(old) {
		// From what lies beyond, the best go where there is room, or something worse.
		value :: proc(c: ^Cache, s: Slot) -> int { return s.page == NO_PAGE ? min(int) : s.pinned ? max(int) : min(s.uses, 32) * 8 - (c.frame - s.used) }
		order := make([]int, count, context.temp_allocator)
		for &o, i in order do o = i
		beyond := make([dynamic]int, context.temp_allocator)
		for i in count ..< len(old) do if old[i].page != NO_PAGE do append(&beyond, i)
		context.user_ptr = c
		slice.sort_by(order, proc(a, b: int) -> bool {
			c := (^Cache)(context.user_ptr)
			return value(c, c.slots[a]) < value(c, c.slots[b])
		})
		Seen :: struct { cache: ^Cache, old: []Slot }
		seen := Seen{c, old}
		context.user_ptr = &seen
		slice.sort_by(beyond[:], proc(a, b: int) -> bool {
			s := (^Seen)(context.user_ptr)
			return value(s.cache, s.old[a]) > value(s.cache, s.old[b])
		})
		for from, i in beyond {
			to := i < count ? order[i] : -1
			gone := old[from].page
			if to >= 0 && value(c, old[from]) > value(c, c.slots[to]) {
				gone = c.slots[to].page
				c.slots[to] = old[from]
				c.in_slot[old[from].page] = i32(to)
				append(&out, Move{from, to})
			}
			if gone != NO_PAGE {
				c.in_slot[gone] = NO_PAGE
				c.evicted += 1
			}
		}
	}
	delete(old)
	// All of the table again, the coarsest first.
	for space in c.spaces do if !space.free do refill(c, space.first + space.count - 1)
	for space in c.spaces do if !space.free do #reverse for grid, mip in space.layout.grids {
		first := space.first + space.layout.first[mip]
		for p in first ..< first + grid.x * grid.y do if c.in_slot[p] != NO_PAGE do refill(c, p)
	}
	clear(&c.dirty)
	mark_all(c)
	return out[:]
}

mark_all :: proc(c: ^Cache) { if len(c.table) > 0 do mark_dirty(c, 0, len(c.table)) }

tail_of :: proc(c: ^Cache, page: int) -> int {
	s := c.spaces[c.owner[page]]
	return s.first + s.count - 1
}

// Writes the entries of a page and of all finer ones that it stands in for.
@(private)
refill :: proc(c: ^Cache, page: int) {
	s := &c.spaces[c.owner[page]]
	at := page - s.first
	mip, x, y := page_place(s.layout, at)
	entry: Entry
	if k := c.in_slot[page]; k != NO_PAGE do entry = {slot = u32(k)}
	else if at < s.count - 1 {
		up := c.table[s.first + parent_page(s.layout, mip, x, y)]
		entry = {slot = up.slot, coarser = up.coarser + 1}
	}
	fill(c, s, mip, x, y, entry)
}

@(private)
fill :: proc(c: ^Cache, s: ^Space, mip, x, y: int, entry: Entry) {
	at := s.first + page_number(s.layout, mip, x, y)
	c.table[at] = entry
	mark_dirty(c, at, at + 1)
	if mip == 0 do return
	below := entry
	below.coarser += 1
	size := mip == len(s.layout.grids) ? [2]int{1, 1} : s.layout.grids[mip]
	finer := s.layout.grids[mip - 1]
	// A grid that is one page wide stays so, and the page with the small mips stands for a whole grid.
	for cy in y * finer.y / size.y ..< (y + 1) * finer.y / size.y do for cx in x * finer.x / size.x ..< (x + 1) * finer.x / size.x {
		if c.in_slot[s.first + page_number(s.layout, mip - 1, cx, cy)] == NO_PAGE do fill(c, s, mip - 1, cx, cy, below)
	}
}

@(private)
mark_dirty :: proc(c: ^Cache, from, to: int) {
	if n := len(c.dirty); n > 0 && from <= c.dirty[n - 1][1] && to >= c.dirty[n - 1][0] {
		c.dirty[n - 1] = {min(c.dirty[n - 1][0], from), max(c.dirty[n - 1][1], to)}
		return
	}
	append(&c.dirty, [2]int{from, to})
}

occupied :: proc(c: ^Cache) -> (used, pinned: int) {
	for s in c.slots {
		if s.page != NO_PAGE do used += 1
		if s.pinned do pinned += 1
	}
	return
}
