// Planet-sized terrain: a cube projected onto a sphere, one quadtree per face.
// Positions are 64-bit and planet-centred; the GPU only ever sees offsets from
// the camera or from a patch centre.
package planet

import "../profile"
import "core:math"
import "core:math/linalg"
import "core:slice"

QUADS          :: 32
MAX_LEVEL      :: 18   // patches about 38 m wide, 1.2 m between vertices
TILE_COUNT     :: 2048 // about 340 MB on the GPU; also the most layers Metal allows
TILES_PER_FRAME :: 16
REFRESH_PER_FRAME :: 48 // tiles made again because somebody shapes the ground and waits for it
REFRESH_CALM :: 10 // because finer samples came, which nobody waits for
SPLIT          :: 2.2  // split when closer than this many patch widths; below 2.02 neighbours crack
MAX_HEIGHT     :: 9000.0

// Must match Patch in shaders/planet.slang.
Patch :: struct {
	center: [4]f32,
	dir:    [4]f32,
	angles: [4]f32,
	snap:   [4]f32,
	origin: [4]i32,
	info:   [4]i32,
}

Node :: struct {
	face, level, x, y: i32,
}

@(private)
Tile :: struct {
	node:         Node,
	used:         u64, // last frame it was needed; 0 is free
	patch:        Patch,
	dir:          [3]f64,
	half_diag:    f64,
	bound_height: f64, // height of the bounding sphere centre
	bound_radius: f64,
	samples:      Samples,
	version:      u32, // how often it was made again
	stale:        bool,
}

@(private)
Request :: struct {
	node:     Node,
	priority: f64,
}

Planet :: struct {
	radius:   f64,
	ground:   Ground,
	tiles:    []Tile,
	lookup:   map[Node]int,
	frame:    u64,
	requests: [dynamic]Request,
	stale:    [dynamic]int, // tiles to make again
	hurry:    bool, // somebody waits for them

	// Results of `select` and `load`.
	draws:    [dynamic]Patch, // patches to draw
	new_tiles: [dynamic]Patch, // tiles the GPU must generate first
	pending:  int,            // tiles still waiting after this frame
	in_use:   int,            // tiles needed by this view
}

View :: struct {
	position:      [3]f64, // planet-centred
	ground_height: f64,    // under the camera, at least 0
	planes:        [5][3]f64, // inward normals through the camera
}

// A box of light: everything that can cast a shadow into a square that faces the sun.
Caster_View :: struct {
	center:              [3]f64, // planet-centred
	right, up, sun:      [3]f64, // orthonormal; `sun` points towards it
	radius:              f64,    // half the width of the square
	towards_sun, behind: f64,    // how far the box reaches along `sun`
	// Or, for a mirror, what lies between planes, up to a distance from the centre.
	planes:              [][4]f64, // inward normals and distances, relative to the centre
	reach:               f64,
}

// Patches to draw into a shadow map.
Casters :: struct {
	whole:     [dynamic]Patch,
	quarters:  [4][dynamic]Patch, // only one quarter, because the others are drawn finer
	signature: u64, // the same as long as the same patches are chosen
}

destroy_casters :: proc(c: ^Casters) {
	delete(c.whole)
	for q in c.quarters do delete(q)
	c^ = {}
}

init :: proc(p: ^Planet, ground: Ground) {
	p.radius = ground.radius
	p.ground = ground
	p.tiles = make([]Tile, TILE_COUNT)
	p.lookup = make(map[Node]int)
}

destroy :: proc(p: ^Planet) {
	delete(p.tiles)
	delete(p.lookup)
	delete(p.requests)
	delete(p.stale)
	delete(p.draws)
	delete(p.new_tiles)
	p^ = {}
}

face_axes :: proc "contextless" (face: i32) -> (n, u, v: [3]f64) {
	switch face {
	case 0: return { 1, 0, 0}, {0, 1, 0}, {0, 0, 1}
	case 1: return {-1, 0, 0}, {0, 0, 1}, {0, 1, 0}
	case 2: return {0,  1, 0}, {0, 0, 1}, {1, 0, 0}
	case 3: return {0, -1, 0}, {1, 0, 0}, {0, 0, 1}
	case 4: return {0, 0,  1}, {1, 0, 0}, {0, 1, 0}
	}
	return {0, 0, -1}, {0, 1, 0}, {1, 0, 0}
}

// The node of a level that lies in a direction.
node_at :: proc "contextless" (dir: [3]f64, level: i32) -> Node {
	best, most := i32(0), -1.0
	for face in 0 ..< i32(6) {
		n, _, _ := face_axes(face)
		if d := linalg.dot(n, dir); d > most do best, most = face, d
	}
	_, u, v := face_axes(best)
	count := f64(i64(1) << uint(level))
	along :: proc "contextless" (x, count: f64) -> i32 {
		return i32(clamp((math.atan(x) / (math.PI / 2) + 0.5) * count, 0, count - 1))
	}
	return {face = best, level = level, x = along(linalg.dot(u, dir) / most, count), y = along(linalg.dot(v, dir) / most, count)}
}

// Direction for face angles in [-pi/4, pi/4]; equal angles give even patches.
face_direction :: proc "contextless" (face: i32, a, b: f64) -> [3]f64 {
	n, u, v := face_axes(face)
	return linalg.normalize(n + u * math.tan(a) + v * math.tan(b))
}

@(private)
patch_width :: proc "contextless" (radius: f64, level: i32) -> f64 {
	return radius * (math.PI / 2) / f64(i64(1) << uint(max(level, 0)))
}

// Everything about a node that does not depend on the camera.
make_patch :: proc "contextless" (radius: f64, node: Node, slot: int) -> (patch: Patch, dir: [3]f64, half_diag: f64) {
	half := (math.PI / 4) / f64(i64(1) << uint(node.level))
	a := -math.PI / 4 + f64(2 * node.x + 1) * half
	b := -math.PI / 4 + f64(2 * node.y + 1) * half
	n, u, v := face_axes(node.face)
	tu, tv := math.tan(a), math.tan(b)
	q := n + u * tu + v * tv
	length := linalg.length(q)
	dir = q / length
	for i in 0 ..< 4 {
		sa: f64 = i & 1 == 0 ? -half : half
		sb: f64 = i & 2 == 0 ? -half : half
		half_diag = max(half_diag, linalg.length(face_direction(node.face, a + sa, b + sb) - dir) * radius)
	}
	origin, rest := split_position(dir * radius)
	takeover := node.level == 0 ? 1e30 : SPLIT * patch_width(radius, node.level - 1)
	patch = {
		center = {0, 0, 0, f32(takeover)},
		dir    = {f32(dir.x), f32(dir.y), f32(dir.z), f32(length)},
		angles = {f32(tu), f32(tv), f32(half), f32(radius)},
		snap   = {rest.x, rest.y, rest.z, 0},
		origin = {origin.x, origin.y, origin.z, i32(min(int(node.level) + 3, MAX_OCTAVES))},
		info   = {node.face, i32(slot), node.level, 0},
	}
	return
}

// Ground heights on a tile's corners, edges and centre.
Samples :: struct {
	heights: [9]f64,
	valid:   bool,
}

// Heights that the ground of a tile stays between. Nine samples and a margin:
// even on cliffs, ground leaves the samples by less than 0.3 of the half diagonal.
// A tile has four of its samples in common with its parent, if that is given.
tile_heights :: proc(g: ^Ground, node: Node, half_diag: f64, parent: ^Samples = nil) -> (low, high: f64, samples: Samples) {
	if half_diag > 20_000 do return 0, MAX_HEIGHT, {}
	half := (math.PI / 4) / f64(i64(1) << uint(node.level))
	a := -math.PI / 4 + f64(2 * node.x + 1) * half
	b := -math.PI / 4 + f64(2 * node.y + 1) * half
	// Finer detail than this is lost in the margin.
	octaves := min(int(node.level) + 6, MAX_OCTAVES)
	low, high = MAX_HEIGHT, 0
	for i in 0 ..< 9 {
		x, y := i % 3, i / 3
		px, py := int(node.x & 1) * 2 + x, int(node.y & 1) * 2 + y // in half steps of the parent
		if parent != nil && parent.valid && px % 2 == 0 && py % 2 == 0 {
			samples.heights[i] = parent.heights[py / 2 * 3 + px / 2]
		} else {
			samples.heights[i] = ground_height(g, face_direction(node.face, a + f64(x - 1) * half, b + f64(y - 1) * half), octaves)
		}
		low, high = min(low, samples.heights[i]), max(high, samples.heights[i])
	}
	samples.valid = true
	margin := half_diag * 0.45 + 5
	return max(0, low - margin), max(0, high + margin), samples
}

@(private)
load_tile :: proc(p: ^Planet, node: Node) -> bool {
	slot := -1
	oldest := p.frame // never evict something used this frame
	for t, i in p.tiles {
		if t.used < oldest {
			oldest = t.used
			slot = i
			if t.used == 0 do break
		}
	}
	if slot < 0 do return false
	t := &p.tiles[slot]
	if t.used != 0 do delete_key(&p.lookup, t.node)

	t.node = node
	t.used = p.frame
	t.version, t.stale = 0, false
	t.patch, t.dir, t.half_diag = make_patch(p.radius, node, slot)

	parent: ^Samples
	if up, found := p.lookup[Node{node.face, node.level - 1, node.x >> 1, node.y >> 1}]; found do parent = &p.tiles[up].samples
	low, high: f64
	low, high, t.samples = tile_heights(&p.ground, node, t.half_diag, parent)
	t.bound_height = (low + high) / 2
	t.bound_radius = t.half_diag + (high - low) / 2
	p.lookup[node] = slot
	append(&p.new_tiles, t.patch)
	return true
}

@(private)
visible :: proc(p: ^Planet, view: ^View, dir: [3]f64, half_diag, bound_height, bound_radius: f64) -> bool {
	c := dir * (p.radius + bound_height) - view.position
	for plane in view.planes {
		if linalg.dot(plane, c) < -bound_radius do return false
	}
	// Behind the horizon: neither the camera nor the patch top can see over the sphere.
	r := linalg.length(view.position)
	angle := math.acos(clamp(linalg.dot(view.position / r, dir), -1, 1))
	reach := math.acos(clamp(p.radius / r, 0, 1)) +
	         math.acos(p.radius / (p.radius + bound_height + bound_radius))
	return angle - 2 * math.asin(clamp(half_diag / (2 * p.radius), 0, 1)) < reach
}

// Walks down the tree to the patches that are fine enough. `parent` is the tile
// above and which quarter of it this is.
@(private)
visit :: proc(p: ^Planet, view: ^View, slot: int, parent: i32) {
	t := &p.tiles[slot]
	if !visible(p, view, t.dir, t.half_diag, t.bound_height, t.bound_radius) do return
	t.used = p.frame

	level := t.node.level
	distance := linalg.length(t.dir * (p.radius + view.ground_height) - view.position) - t.half_diag
	width := patch_width(p.radius, level)
	if distance < SPLIT * width && level < MAX_LEVEL {
		slots := [4]int{-1, -1, -1, -1}
		ready := true
		for i in 0 ..< i32(4) {
			child := Node{t.node.face, level + 1, t.node.x * 2 + (i & 1), t.node.y * 2 + (i >> 1)}
			if s, found := p.lookup[child]; found {
				slots[i] = s
				p.tiles[s].used = p.frame
			} else {
				// Children nobody can see are neither loaded nor waited for.
				_, dir, half_diag := make_patch(p.radius, child, 0)
				if !visible(p, view, dir, half_diag, t.bound_height, t.bound_radius - t.half_diag + half_diag) do continue
				ready = false
				append(&p.requests, Request{child, distance / width + f64(level) * 0.01})
			}
		}
		if ready {
			for s, i in slots do if s >= 0 do visit(p, view, s, i32(slot) << 2 | i32(i))
			return
		}
	}

	patch := t.patch
	c := t.dir * p.radius - view.position
	patch.center.xyz = {f32(c.x), f32(c.y), f32(c.z)}
	patch.info.w = parent
	append(&p.draws, patch)
}

@(private)
in_light :: proc "contextless" (c: ^Caster_View, radius: f64, dir: [3]f64, bound_height, bound_radius: f64) -> bool {
	d := dir * (radius + bound_height) - c.center
	if len(c.planes) > 0 {
		for p in c.planes do if p.x * d.x + p.y * d.y + p.z * d.z + p.w < -bound_radius do return false
		return linalg.length(d) < c.reach + bound_radius
	}
	along := linalg.dot(d, c.sun)
	return abs(linalg.dot(d, c.right)) < c.radius + bound_radius && abs(linalg.dot(d, c.up)) < c.radius + bound_radius &&
	       along < c.towards_sun + bound_radius && along > -c.behind - bound_radius
}

// Changes whenever a tile is made anew.
tile_version :: proc(p: ^Planet, slot: int) -> int { return int(p.tiles[slot].version) }

// Finds the patches that can cast shadows into a box of light, at the level of detail the camera
// would see them in. Call between `select` and `load`: ground outside the view is not
// there yet and is asked for, half as fine as if it were in view.
collect_casters :: proc(p: ^Planet, view: ^View, c: ^Caster_View, out: ^Casters) {
	clear(&out.whole)
	for &q in out.quarters do clear(&q)
	out.signature = 14695981039346656037

	add :: proc(p: ^Planet, view: ^View, out: ^Casters, t: ^Tile, quarter: int, parent: i32) {
		patch := t.patch
		patch.info.w = parent
		d := t.dir * p.radius - view.position
		patch.center.xyz = {f32(d.x), f32(d.y), f32(d.z)}
		append(quarter < 0 ? &out.whole : &out.quarters[quarter], patch)
		n := t.node
		for v in ([6]i32{n.face, n.level, n.x, n.y, i32(quarter), i32(t.version)}) do out.signature = (out.signature ~ u64(u32(v))) * 1099511628211
	}
	walk :: proc(p: ^Planet, view: ^View, c: ^Caster_View, out: ^Casters, slot: int, parent: i32) {
		t := &p.tiles[slot]
		if !in_light(c, p.radius, t.dir, t.bound_height, t.bound_radius) do return
		t.used = p.frame
		level := t.node.level
		width := patch_width(p.radius, level)
		distance := linalg.length(t.dir * (p.radius + view.ground_height) - view.position) - t.half_diag
		if distance >= SPLIT * width || level >= MAX_LEVEL {
			add(p, view, out, t, -1, parent)
			return
		}
		missing: [4]bool
		slots: [4]int
		count := 0
		for i in 0 ..< i32(4) {
			child := Node{t.node.face, level + 1, t.node.x * 2 + (i & 1), t.node.y * 2 + (i >> 1)}
			if s, found := p.lookup[child]; found {
				slots[i] = s
				continue
			}
			missing[i] = true
			count += 1
			if distance > SPLIT * 0.5 * width do continue
			_, dir, half_diag := make_patch(p.radius, child, 0)
			if !in_light(c, p.radius, dir, t.bound_height, t.bound_radius - t.half_diag + half_diag) do continue
			append(&p.requests, Request{child, 8 + distance / width + f64(level) * 0.01})
		}
		if count == 4 {
			add(p, view, out, t, -1, parent)
			return
		}
		for i in 0 ..< 4 {
			if missing[i] do add(p, view, out, t, i, parent)
			else do walk(p, view, c, out, slots[i], i32(slot) << 2 | i32(i))
		}
	}
	for face in i32(0) ..< 6 {
		if root, found := p.lookup[Node{face = face}]; found do walk(p, view, c, out, root, -1)
	}
}

// Chooses what to draw. Follow with `load`, after any calls of `collect_casters`.
select :: proc(p: ^Planet, view: ^View) {
	profile.zone("terrain selection")
	p.frame += 1
	clear(&p.draws)
	clear(&p.new_tiles)
	clear(&p.requests)

	for face in i32(0) ..< 6 {
		root := Node{face = face}
		if root not_in p.lookup do load_tile(p, root)
		visit(p, view, p.lookup[root], -1)
	}
}

// Chooses which tiles to generate. They are generated on the GPU before drawing, but
// only used from the next `select` on.
load :: proc(p: ^Planet) {
	profile.zone("terrain loading")
	slice.sort_by(p.requests[:], proc(a, b: Request) -> bool { return a.priority < b.priority })
	count := 0
	for r in p.requests {
		if len(p.new_tiles) >= TILES_PER_FRAME do break
		// The view and several shadow maps may have asked for the same tile.
		if r.node not_in p.lookup && !load_tile(p, r.node) do break
		count += 1
	}
	again := remake(p)
	p.pending = len(p.requests) - count + again
	p.in_use = 0
	for t in p.tiles do p.in_use += int(t.used == p.frame)
	profile.counter("terrain patches", f64(len(p.draws)))
	profile.counter("terrain tiles in use", f64(p.in_use))
	profile.counter("terrain tiles waiting", f64(p.pending))
	profile.counter("terrain tiles generated", f64(len(p.new_tiles)))
}

// Where the tile in a slot lies in the quadtree.
tile_node :: proc(p: ^Planet, slot: int) -> Node { return p.tiles[slot].node }

// Metres that the middle of its ground lies above the sphere.
tile_middle :: proc(p: ^Planet, slot: int) -> f64 { return p.tiles[slot].bound_height }

// The ground has changed around a place: tiles that touch it are made again, those that are in use first.
// `differs` may leave out some of them, and so does `finest`: samples that are not finer than those of a tile change nothing in it.
refresh :: proc(p: ^Planet, dir: [3]f64, radius: f64, data: rawptr = nil, differs: proc(data: rawptr, dir: [3]f64, half_diag: f64) -> bool = nil, finest := math.INF_F64, calm := false) {
	if !calm do p.hurry = true
	for &t, i in p.tiles {
		if t.used == 0 || t.stale || linalg.length(t.dir - dir) * p.radius > t.half_diag + radius do continue
		if t.half_diag * 1.4143 / 126 > finest do continue
		if differs != nil && !differs(data, t.dir, t.half_diag) do continue
		t.stale = true
		append(&p.stale, i)
	}
}

// Returns how many are left. Tiles of this frame come before older ones, and fine ones before coarse ones, as they are nearer.
@(private)
remake :: proc(p: ^Planet) -> int {
	if len(p.stale) == 0 {
		p.hurry = false
		return 0
	}
	#reverse for i, k in p.stale {
		t := &p.tiles[i]
		// Nobody has looked at it for a while: it is made anew if somebody ever does.
		if t.stale && t.used + 30 < p.frame {
			delete_key(&p.lookup, t.node)
			t.used, t.stale = 0, false
		}
		if !t.stale do unordered_remove(&p.stale, k) // its place is free, or was given away
	}
	context.user_ptr = p
	slice.sort_by(p.stale[:], proc(a, b: int) -> bool {
		p := (^Planet)(context.user_ptr)
		x, y := &p.tiles[a], &p.tiles[b]
		return x.used != y.used ? x.used > y.used : x.node.level != y.node.level ? x.node.level > y.node.level : a < b
	})
	count := min(len(p.stale), p.hurry ? REFRESH_PER_FRAME : REFRESH_CALM)
	for i in p.stale[:count] {
		t := &p.tiles[i]
		low, high: f64
		low, high, t.samples = tile_heights(&p.ground, t.node, t.half_diag)
		t.bound_height = (low + high) / 2
		t.bound_radius = t.half_diag + (high - low) / 2
		t.version += 1
		t.stale = false
		append(&p.new_tiles, t.patch)
	}
	remove_range(&p.stale, 0, count)
	profile.counter("terrain tiles made again", f64(count))
	return len(p.stale)
}
