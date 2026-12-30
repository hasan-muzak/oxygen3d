package render

import "../gpu"
import "../planet"
import "../profile"
import "../texture"
import "base:intrinsics"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"

// The layers of the ground are mixed for every pixel in every frame, although they hardly ever change. Here they are mixed
// once, into pages of the plane that their pictures lie on: 128 x 128 pixels each, in levels that are twice as coarse from
// one to the next. The ground is drawn from above into a page when somebody first looks at it, compressed, and drawn again when
// finer pictures or finer tiles have come, or somebody has changed the land. Steep ground takes finer levels by itself; on
// what is nearly upright, pixels get longer than wide.
//
// Snow, water, light and wind are not in the pages, so weather and the time of the day change nothing in them.

@(private)
GROUND_LEVELS :: 12 // of 4 mm to 8 m for a pixel. Must match shaders/ground_pages.slang
@(private)
GROUND_AROUND :: 64 // pages of each level in both directions, around the camera. Must match there
@(private)
GROUND_ENTRIES :: GROUND_LEVELS * GROUND_AROUND * GROUND_AROUND
@(private)
GROUND_FINEST :: 0.5 // metres of a page of the finest level
@(private)
GROUND_LAYERS :: 10 // of the pool at most, 256 pages and 11.8 MB each
@(private)
BAKES :: 8 // pages drawn in a frame at most
@(private)
CHECKS :: 4 // pages looked at in a frame, whether the tiles below them have changed

// Must match Ground_Numbers in shaders/ground_pages.slang.
@(private)
Ground_Numbers :: struct {
	info:   [4]f32,
	levels: [GROUND_LEVELS][4]f32,
}

// Must match Bake_Numbers in shaders/terrain.slang.
@(private)
Bake_Numbers :: struct {
	middle:   [2]f32,
	wide:     f32,
	distance: f32,
	slot:     [4]u32,
}

@(private = "file")
BLOCKS :: (PAGE + 2 * texture.BORDER) / 4 // along a page
@(private = "file")
PACKED :: BLOCKS * BLOCKS * (8 + 16 + 16) // bytes of a page

@(private)
Ground_Place :: struct {
	there:  bool,
	level:  int,
	cell:   [2]int, // counted from the middle of the plane
	used:   int, // frame in which it was last asked for
	drawn:  int, // frame
	late:   bool, // finer pictures were still to come when it was drawn
	stale:  bool, // the tiles below it have changed
	tiles:  u64, // which they were
	coarse: i32, // level of the coarsest of them
}

@(private)
Bake :: struct {
	slot:    int,
	numbers: Bake_Numbers,
	whole:   []planet.Patch, // in the temporary allocator
	quarters: [4][]planet.Patch,
}

Ground_Page_Numbers :: struct {
	seen, missing: int, // pages in the last notes
	baked:         int, // in this frame
	baked_all:     int,
	again_all:     int, // of those, pages that were there already
	bias:          f32,
	flushed:       int, // times that everything was thrown out
}

Ground_Pages :: struct {
	pools:    [3]gpu.Texture, // colour; bump; roughness and occlusion
	scratch:  [2]gpu.Texture, // BAKES pages side by side: colour; bump, roughness and occlusion
	blocks:   gpu.Buffer, // the same, compressed
	pack:     gpu.Compute_Pipeline,
	table:    gpu.Buffer,
	entries:  []u32, // what the table holds: place + 1, or 0
	wishes:   [SEEN_COPIES]gpu.Buffer,
	middles:  [SEEN_COPIES][GROUND_LEVELS][2]int, // cell of the camera when they were noted
	late:     [SEEN_COPIES]gpu.Buffer, // a number for every place
	places:   [dynamic]Ground_Place,
	layers:   int,
	allowed:  int, // bytes, see memory.odin; 0 before anyone has said
	rest:     int, // frames until the pool may change its size again
	idle:     int, // frames in which a layer less would have done
	crowded, roomy: int,
	now:      int,
	frame:    int,
	next:     int, // place that is checked next
	bakes:    [dynamic; BAKES]Bake,
	casters:  planet.Casters,
	draw, wish, bake: gpu.Render_Pipeline,
	constants: gpu.Buffer_Slice, // of this frame
	plane:    [3][3]f64,
	made_for: [MAX_LAYERS]Layer_Info, // without the place of the camera
	metres:   f64, // across a pixel at 1 m, when it was last emptied
	numbers:  Ground_Page_Numbers,
	frozen:   bool,
}

@(private)
ground_pages_open :: proc(g: ^Ground_Pages) -> bool {
	g.layers = 1
	for &p, i in g.pools do p = ground_pool(1, i)
	for &s in g.scratch do s = gpu.create_texture({label = "ground pages", width = BAKES * texture.page_side(PAGE), height = texture.page_side(PAGE), format = .RGBA8, usage = {.Target, .Sampled}})
	g.blocks = gpu.create_buffer("ground pages", BAKES * PACKED, false)
	g.pack = gpu.create_compute_pipeline("ground_pack", "pack", {8, 8, 1}) or_return
	g.table = gpu.create_buffer("ground page table", GROUND_ENTRIES * size_of(u32), false)
	for &b in g.wishes {
		b = gpu.create_buffer("ground wishes", GROUND_ENTRIES / 8, true, unordered = true)
		mem.zero(b.mapped, b.size)
	}
	for &b in g.late {
		b = gpu.create_buffer("ground wishes", GROUND_LAYERS * SHEET_SLOTS * size_of(u32), true, unordered = true)
		mem.zero(b.mapped, b.size)
	}
	g.entries = make([]u32, GROUND_ENTRIES)
	resize(&g.places, SHEET_SLOTS)
	g.wish = gpu.create_render_pipeline({shader = "terrain_ground_wish", vertex = "vertex_main", fragment = "fragment_main", depth = .D32F, depth_write = true, cull = .Back}) or_return
	g.bake = gpu.create_render_pipeline({shader = "terrain_bake", vertex = "vertex_main", fragment = "fragment_main", color = .RGBA8, more_colors = {.RGBA8}}) or_return
	return true
}

@(private)
ground_pages_close :: proc(g: ^Ground_Pages) {
	for &p in g.pools do gpu.destroy_texture(&p)
	for &s in g.scratch do gpu.destroy_texture(&s)
	gpu.destroy_buffer(&g.table)
	gpu.destroy_buffer(&g.blocks)
	gpu.destroy_compute_pipeline(&g.pack)
	for &b in g.wishes do gpu.destroy_buffer(&b)
	for &b in g.late do gpu.destroy_buffer(&b)
	gpu.destroy_render_pipeline(&g.draw)
	gpu.destroy_render_pipeline(&g.wish)
	gpu.destroy_render_pipeline(&g.bake)
	planet.destroy_casters(&g.casters)
	delete(g.entries)
	delete(g.places)
	g^ = {}
}

@(private = "file")
ground_pool :: proc(layers, which: int) -> gpu.Texture {
	side := SHEET_PAGES * texture.page_side(PAGE)
	return gpu.create_texture({label = "ground pages", width = side, height = side, layers = layers, format = which == 0 ? .BC1 : .BC5, usage = {.Sampled}})
}

// Whether the ground is drawn from pages of its own.
@(private)
with_ground_pages :: proc(r: ^Renderer) -> bool {
	return r.settings.ground_pages && r.settings.terrain && r.terrain.material != nil && r.terrain.material.pages != nil
}

@(private)
ground_pages_want :: proc(g: ^Ground_Pages) -> (w: Memory_Want) {
	for p in g.pools do w.now += gpu.texture_bytes(p)
	w.least = w.now / max(g.layers, 1)
	w.wanted = w.least * GROUND_LAYERS
	return
}

@(private = "file")
entry_of :: proc(level: int, cell: [2]int) -> int {
	return (level * GROUND_AROUND + (cell.y & (GROUND_AROUND - 1))) * GROUND_AROUND + (cell.x & (GROUND_AROUND - 1))
}

@(private)
page_metres :: proc(level: int) -> f64 { return GROUND_FINEST * f64(int(1) << uint(level)) }

// Throws everything out, such as when the pictures have changed.
@(private)
forget_ground :: proc(g: ^Ground_Pages) {
	for &p in g.places do p = {}
	slice.zero(g.entries)
	g.numbers.flushed += 1
}

// Chooses which pages to draw. `metres`: across a pixel at 1 m. Between planet.select and planet.load, because it may ask for tiles.
@(private)
ground_pages_plan :: proc(r: ^Renderer, view: ^planet.View, camera: [3]f64, metres: f64) {
	profile.zone("ground pages")
	t := &r.terrain
	g := &t.pages
	g.frame += 1
	g.now = (g.now + 1) % SEEN_COPIES
	clear(&g.bakes)
	g.numbers.baked = 0

	// What everything in the pages rests on.
	layers := t.material.layers
	if g.plane != t.plane || g.made_for != layers || abs(math.log2(metres / max(g.metres, 1e-12))) > 0.5 {
		g.plane, g.made_for, g.metres = t.plane, layers, metres
		forget_ground(g)
	}
	here := [2]f64{linalg.dot(camera, g.plane[0]), linalg.dot(camera, g.plane[1])}
	middle: [GROUND_LEVELS][2]int
	for &m, l in middle do m = {int(math.floor(here.x / page_metres(l))), int(math.floor(here.y / page_metres(l)))}

	// Pages that the camera has left behind: their entries belong to others now.
	for &p in g.places do if p.there {
		d := p.cell - middle[p.level]
		if max(abs(d.x), abs(d.y)) >= GROUND_AROUND / 2 do drop(g, &p)
	}
	late := ([^]u32)(g.late[g.now].mapped)
	for &p, i in g.places {
		if late[i] != 0 && p.there do p.late = true
		late[i] = 0
	}

	Wish :: struct { level: int, cell: [2]int }
	wishes := make([dynamic]Wish, context.temp_allocator)
	b := &g.wishes[g.now]
	words := slice.reinterpret([]u64, b.mapped[:b.size])
	n := &g.numbers
	seen := 0
	for &word, w in words {
		for word != 0 {
			bit := w * 64 + int(intrinsics.count_trailing_zeros(word))
			word &= word - 1
			level := bit / (GROUND_AROUND * GROUND_AROUND)
			// The one with this place in the table that was nearest to the camera then.
			m := g.middles[g.now][level]
			nearest :: proc(at, m: int) -> int { return m + ((at - m + GROUND_AROUND / 2) & (GROUND_AROUND - 1)) - GROUND_AROUND / 2 }
			cell := [2]int{nearest(bit % GROUND_AROUND, m.x), nearest(bit / GROUND_AROUND % GROUND_AROUND, m.y)}
			if d := cell - middle[level]; max(abs(d.x), abs(d.y)) >= GROUND_AROUND / 2 do continue
			if seen == 0 do n.missing = 0
			seen += 1
			if slot := int(g.entries[entry_of(level, cell)]) - 1; slot >= 0 do g.places[slot].used = g.frame
			else {
				append(&wishes, Wish{level, cell})
				n.missing += 1
			}
		}
	}
	if seen > 0 do n.seen = seen
	if g.frozen do return

	settle_ground(g, seen)

	// The coarsest first, so that something is there soon.
	slice.sort_by(wishes[:], proc(a, b: Wish) -> bool { return a.level > b.level })
	for w in wishes {
		if len(g.bakes) == cap(g.bakes) do break
		slot := -1
		oldest := g.frame - (LATE + WISH_EVERY)
		for p, i in g.places {
			if !p.there {
				slot = i
				break
			}
			if p.used < oldest do slot, oldest = i, p.used
		}
		if slot < 0 do break
		// Frames on their way do not mind: the page is copied after them, and the table changes with it.
		if g.places[slot].there do drop(g, &g.places[slot])
		g.places[slot] = {there = true, level = w.level, cell = w.cell, used = g.frame, drawn = -1000}
		plan_page(r, view, slot, here, true)
	}
	// Some of the others: are the tiles below them still the same?
	for _ in 0 ..< min(CHECKS, len(g.places)) {
		g.next = (g.next + 1) % len(g.places)
		if p := &g.places[g.next]; p.there && !p.stale && g.frame - p.used < 60 && p.drawn != -1000 do plan_page(r, view, g.next, here, false)
	}
	// What is left of the frame goes to pages that can be better now.
	for &p, i in g.places {
		if len(g.bakes) == cap(g.bakes) do break
		if !p.there || g.frame - p.used > 60 || p.drawn < 0 do continue
		if !(p.stale && g.frame - p.drawn > 4 || p.late && g.frame - p.drawn > 2 * LATE) do continue
		n.again_all += 1
		plan_page(r, view, i, here, true)
	}
}

@(private = "file")
drop :: proc(g: ^Ground_Pages, p: ^Ground_Place) {
	g.entries[entry_of(p.level, p.cell)] = 0
	p^ = {}
}

// Finds the tiles below a page. Draws it in this frame, or only notes whether they have changed.
@(private = "file")
plan_page :: proc(r: ^Renderer, view: ^planet.View, slot: int, here: [2]f64, draw: bool) {
	t := &r.terrain
	g := &t.pages
	p := &g.places[slot]
	size := page_metres(p.level)
	middle := ([2]f64{f64(p.cell.x), f64(p.cell.y)} + 0.5) * size
	wide := size / 2 * f64(texture.page_side(PAGE)) / PAGE
	// Above the page on the sphere.
	up := math.sqrt(max(planet_radius(t) * planet_radius(t) - linalg.dot(middle, middle), 0))
	box := planet.Caster_View {
		center = g.plane[0] * middle.x + g.plane[1] * middle.y + g.plane[2] * up,
		right = g.plane[0], up = g.plane[1], sun = g.plane[2],
		radius = wide, towards_sun = planet.MAX_HEIGHT + size, behind = planet.MAX_HEIGHT + size,
	}
	planet.collect_casters(&t.planet, view, &box, &g.casters)
	c := &g.casters
	tiles := u64(14695981039346656037)
	coarse := max(i32)
	note :: proc(t: ^Terrain, patches: []planet.Patch, tiles: ^u64, coarse: ^i32) {
		for q in patches {
			coarse^ = min(coarse^, q.info.z)
			for v in ([2]u64{u64(q.info.y), u64(planet.tile_version(&t.planet, int(q.info.y)))}) do tiles^ = (tiles^ ~ v) * 1099511628211
		}
	}
	note(t, c.whole[:], &tiles, &coarse)
	for q in c.quarters do note(t, q[:], &tiles, &coarse)
	if !draw {
		// Coarser tiles than before are no reason: the page already has something better.
		p.stale = coarse > p.coarse || coarse == p.coarse && tiles != p.tiles
		return
	}
	p.tiles, p.coarse, p.stale, p.late, p.drawn = tiles, coarse, false, false, g.frame
	bake := Bake{slot = slot, whole = slice.clone(c.whole[:], context.temp_allocator)}
	for q, i in c.quarters do bake.quarters[i] = slice.clone(q[:], context.temp_allocator)
	off := middle - here
	bake.numbers = {{f32(off.x), f32(off.y)}, f32(wide), f32(size / PAGE / g.metres), {u32(slot), 0, 0, 0}}
	append(&g.bakes, bake)
}

@(private = "file")
planet_radius :: proc(t: ^Terrain) -> f64 { return t.planet.radius }

// The pool grows while much of it is seen and there is memory, and shrinks when that gets short or a long time less would
// have done. When it cannot grow, everything gets coarser.
@(private = "file")
settle_ground :: proc(g: ^Ground_Pages, seen: int) {
	layer := ground_pages_want(g).least
	most := g.allowed > 0 ? clamp(g.allowed / max(layer, 1), 1, GROUND_LAYERS) : 1
	used := 0
	for p in g.places do if p.there && g.frame - p.used < 2 * LATE do used += 1
	full := f32(used) / f32(len(g.places))
	g.idle = g.layers > 1 && used * 2 < (g.layers - 1) * SHEET_SLOTS ? g.idle + 1 : 0
	g.rest -= 1
	wanted := g.layers
	if g.layers > most do wanted = most
	else if g.rest <= 0 && full > 0.75 && g.layers < most do wanted += 1
	else if g.rest <= 0 && g.idle > 300 do wanted -= 1
	if wanted != g.layers {
		resize_ground(g, wanted)
		g.rest, g.idle = 30, 0
	}
	if seen == 0 do return
	g.crowded = full > 0.9 && g.layers >= most ? g.crowded + 1 : 0
	g.roomy = full < 0.5 ? g.roomy + 1 : 0
	if g.crowded > 20 do g.numbers.bias, g.crowded = min(g.numbers.bias + 0.25, 4), 0
	if g.roomy > 60 do g.numbers.bias, g.roomy = max(g.numbers.bias - 0.25, 0), 0
}

@(private = "file")
resize_ground :: proc(g: ^Ground_Pages, layers: int) {
	for &p, i in g.places do if p.there && i >= layers * SHEET_SLOTS do drop(g, &p)
	resize(&g.places, layers * SHEET_SLOTS)
	g.next = 0
	gpu.begin_copies()
	for &p, i in g.pools {
		bigger := ground_pool(layers, i)
		gpu.copy_some_layers(p, bigger, 0, 0, min(layers, g.layers))
		gpu.destroy_texture(&p)
		p = bigger
	}
	gpu.end_copies()
	g.layers = layers
}

// Draws the pages that were chosen, after textures_frame: they read pages of pictures, and ask for those they miss.
@(private)
ground_pages_draw :: proc(r: ^Renderer, frame: gpu.Buffer_Slice, camera: [3]f64) {
	t := &r.terrain
	g := &t.pages
	side := texture.page_side(PAGE)
	if len(g.bakes) > 0 {
		gpu.begin_render("ground pages", g.scratch[0], more_colors = {g.scratch[1]})
		for &b, i in g.bakes {
			gpu.set_area(i * side, 0, side, side)
			numbers := gpu.upload(&b.numbers)
			quarter := t.index_count / 4
			terrain_draw_patches(r, g.bake, frame, b.whole, 0, t.index_count, .Bake, numbers)
			for q, k in b.quarters do terrain_draw_patches(r, g.bake, frame, q, k * quarter, quarter, .Bake, numbers)
		}
		gpu.end_render()
		size := [4]u32{BLOCKS, PACKED / 4, BLOCKS * BLOCKS * 2, BLOCKS * BLOCKS * 4}
		gpu.begin_compute("ground pages packed")
		gpu.dispatch(g.pack, {{gpu.upload(&size), {buffer = g.blocks}}, {g.scratch[0], g.scratch[1]}, {}}, {(len(g.bakes) * BLOCKS + 7) / 8, (BLOCKS + 7) / 8, 1})
		gpu.end_compute()
	}
	gpu.begin_copies()
	for b, i in g.bakes {
		p := &g.places[b.slot]
		at := i * PACKED
		for pool, k in g.pools {
			gpu.copy_blocks({buffer = g.blocks, offset = at}, pool, slot_place(b.slot), side, b.slot / SHEET_SLOTS, 0)
			at += BLOCKS * BLOCKS * (k == 0 ? 8 : 16)
		}
		g.entries[entry_of(p.level, p.cell)] = u32(b.slot + 1)
	}
	// All of it, 196 KB: finding out what has changed would cost more than it saves.
	gpu.copy_range(gpu.upload_slice(g.entries), g.table, 0, GROUND_ENTRIES * size_of(u32))
	gpu.end_copies()
	g.numbers.baked = len(g.bakes)
	g.numbers.baked_all += len(g.bakes)

	k: Ground_Numbers
	k.info = {g.numbers.bias, f32(g.metres), 0, SHEET_PAGES}
	for &l, i in k.levels {
		size := page_metres(i)
		for a in 0 ..< 2 do l[a] = f32(wrap(linalg.dot(camera, g.plane[a]) / size, GROUND_AROUND))
		l.z = f32(1 / size)
		g.middles[g.now][i] = {int(math.floor(linalg.dot(camera, g.plane[0]) / size)), int(math.floor(linalg.dot(camera, g.plane[1]) / size))}
	}
	g.constants = gpu.upload(&k)
}

// Pages that are seen and not drawn, or could be better.
@(private)
ground_pages_pending :: proc(g: ^Ground_Pages) -> (n: int) {
	if g.frozen do return
	n = g.numbers.missing
	for p in g.places do if p.there && g.frame - p.used < 30 && (p.stale || p.late || p.drawn > g.frame - 2 * LATE) do n += 1
	return
}
