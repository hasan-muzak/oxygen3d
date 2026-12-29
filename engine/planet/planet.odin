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
SPLIT          :: 2.2  // split when closer than this many patch widths; below 2.02 neighbours crack
MAX_HEIGHT     :: 9000.0
SUN_SIZE       :: 0.00935 // width of a penumbra per metre between ground and shadow
MAX_VOLUMES    :: 6
DARK_DEPTH     :: 45.0 // metres of water that hide the ground below the sea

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
	bound_height: f64, // height of the bounding sphere centre above sea level
	bound_radius: f64,
	wet:          bool, // has water on it
	drowned:      bool, // so deep that no light comes back from the ground
	samples:      Samples,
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

	// Results of update().
	draws:    [dynamic]Patch, // patches to draw
	waters:   [dynamic]Patch, // the ones with water on them, which is drawn after the ground
	casters:  [MAX_VOLUMES][dynamic]Patch, // patches to draw into each volume
	new_tiles: [dynamic]Patch, // tiles the GPU must generate first
	pending:  int,            // tiles still waiting after this frame
	in_use:   int,            // tiles needed by this view
}

View :: struct {
	position:      [3]f64, // planet-centred
	ground_height: f64,    // under the camera, at least 0
	planes:        [5][3]f64, // inward normals through the camera
	volumes:       []Volume,  // at most MAX_VOLUMES
}

// A box along the light that holds everything able to shadow one cascade.
Volume :: struct {
	center: [3]f64, // relative to the camera
	x, y:   [3]f64, // unit axes across the light
	light:  [3]f64, // unit axis towards the light
	half:   f64,    // half width
	reach:  f64,    // extra length towards the light
	texel:  f64,    // smallest detail its shadow map can hold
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
	delete(p.draws)
	delete(p.waters)
	for c in p.casters do delete(c)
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
	t.patch, t.dir, t.half_diag = make_patch(p.radius, node, slot)

	parent: ^Samples
	if up, found := p.lookup[Node{node.face, node.level - 1, node.x >> 1, node.y >> 1}]; found do parent = &p.tiles[up].samples
	low, high: f64
	low, high, t.samples = tile_heights(&p.ground, node, t.half_diag, parent)
	t.wet, t.drowned = false, false
	if p.ground.water {
		lowest := t.samples.valid ? slice.min(t.samples.heights[:]) - t.half_diag * 0.45 - 5 : -1
		t.wet = lowest < 0 || maps_wet(&p.ground, t.dir, t.half_diag, int(t.patch.origin.w))
		t.drowned = t.samples.valid && slice.max(t.samples.heights[:]) + t.half_diag * 0.45 + 5 < -DARK_DEPTH
		if t.wet {
			// The floor of shallow water, and the surface of lakes.
			low = min(low, max(lowest, -80))
			high = max(high, water_level(&p.ground, t.dir) + 5)
		}
	}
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

@(private)
Volume_Set :: bit_set[0 ..< MAX_VOLUMES]

// Which of the volumes in `candidates` a bounding sphere touches.
@(private)
touched :: proc(p: ^Planet, view: ^View, candidates: Volume_Set, dir: [3]f64, bound_height, bound_radius: f64) -> (set: Volume_Set) {
	c := dir * (p.radius + bound_height) - view.position
	for v, i in view.volumes {
		if i not_in candidates do continue
		d := c - v.center
		along := linalg.dot(d, v.light)
		if abs(linalg.dot(d, v.x)) < v.half + bound_radius &&
		   abs(linalg.dot(d, v.y)) < v.half + bound_radius &&
		   along > -v.half - bound_radius && along < v.half + v.reach + bound_radius {
			set += {i}
		}
	}
	return
}

// How finely ground has to be drawn into the volumes. Ground that also receives
// shadows there must have the shape it has on screen, whether it is in view or
// not: otherwise it shadows itself, and shadows change when the camera turns.
// Ground farther up the light only casts, and the sun's penumbra hides anything
// much smaller than itself.
@(private)
split_volumes :: proc(view: ^View, t: ^Tile, volumes, refined: Volume_Set, center: [3]f64, width: f64, near: bool) -> (split, refine: Volume_Set) {
	quad := width / QUADS
	for v, i in view.volumes {
		if i not_in volumes || quad <= v.texel do continue // finer than the map
		if near && i not_in refined {
			split += {i}
			continue
		}
		gap := linalg.dot(center - v.center, v.light) - t.bound_radius - v.half
		if gap > 0 && quad > 1.5 * SUN_SIZE * max(gap, v.half) {
			split += {i}
			refine += {i}
		}
	}
	return
}

// Walks down the tree for the screen (`on_screen`) and for the shadow volumes at once.
// They can stop at different levels. `refined` volumes went deeper than the
// screen would; `parent` is the tile above and which quarter of it this is.
@(private)
visit :: proc(p: ^Planet, view: ^View, slot: int, on_screen: bool, candidates, refined: Volume_Set, parent: i32) {
	t := &p.tiles[slot]
	seen := on_screen && visible(p, view, t.dir, t.half_diag, t.bound_height, t.bound_radius)
	volumes := touched(p, view, candidates, t.dir, t.bound_height, t.bound_radius)
	if !seen && volumes == {} do return
	t.used = p.frame

	level := t.node.level
	distance := linalg.length(t.dir * (p.radius + view.ground_height) - view.position) - t.half_diag
	width := patch_width(p.radius, level)
	near := distance < SPLIT * width
	screen := seen && near && level < MAX_LEVEL
	split, refine: Volume_Set
	if level < MAX_LEVEL {
		center := t.dir * (p.radius + t.bound_height) - view.position
		split, refine = split_volumes(view, t, volumes, refined, center, width, near)
	}

	if screen || split != {} {
		slots := [4]int{-1, -1, -1, -1}
		screen_ready, ready := true, split
		for i in 0 ..< i32(4) {
			child := Node{t.node.face, level + 1, t.node.x * 2 + (i & 1), t.node.y * 2 + (i >> 1)}
			s, found := p.lookup[child]
			if found {
				slots[i] = s
				p.tiles[s].used = p.frame
			} else {
				// Children nobody can see are neither loaded nor waited for.
				_, dir, half_diag := make_patch(p.radius, child, 0)
				radius := t.bound_radius - t.half_diag + half_diag
				child_seen := screen && visible(p, view, dir, half_diag, t.bound_height, radius)
				needed := touched(p, view, split, dir, t.bound_height, radius)
				if !child_seen && needed == {} do continue
				if child_seen do screen_ready = false
				ready -= needed
				// Visible ground first, ground that only casts shadows after it.
				append(&p.requests, Request{child, distance / width + f64(level) * 0.01 + (child_seen ? 0 : 100)})
			}
		}
		// While the screen waits, shadows on it have to match the coarser ground.
		if screen && !screen_ready do ready &= refine
		screen &&= screen_ready
		split = ready
		if screen || split != {} {
			for s, i in slots {
				if s >= 0 do visit(p, view, s, screen, split, refined + (refine & split), i32(slot) << 2 | i32(i))
			}
		}
	}

	patch := t.patch
	c := t.dir * p.radius - view.position
	patch.center.xyz = {f32(c.x), f32(c.y), f32(c.z)}
	patch.info.w = parent
	if seen && !screen {
		if !t.drowned do append(&p.draws, patch)
		if t.wet do append(&p.waters, patch)
	}
	if t.drowned do return
	for i in volumes - split {
		q := patch
		if i in refined do q.center.w = 1e30 // its parent is not drawn, so no blending
		append(&p.casters[i], q)
	}
}

// Chooses what to draw and which tiles to generate. New tiles are generated on
// the GPU before drawing, but only used from the next update on.
update :: proc(p: ^Planet, view: ^View) {
	profile.zone("terrain selection")
	p.frame += 1
	assert(len(view.volumes) <= MAX_VOLUMES)
	clear(&p.draws)
	clear(&p.waters)
	for &c in p.casters do clear(&c)
	clear(&p.new_tiles)
	clear(&p.requests)

	for face in i32(0) ..< 6 {
		root := Node{face = face}
		if root not_in p.lookup do load_tile(p, root)
		visit(p, view, p.lookup[root], true, ~Volume_Set{}, {}, -1)
	}

	slice.sort_by(p.requests[:], proc(a, b: Request) -> bool { return a.priority < b.priority })
	count := 0
	for r in p.requests {
		if len(p.new_tiles) >= TILES_PER_FRAME || !load_tile(p, r.node) do break
		count += 1
	}
	p.pending = len(p.requests) - count
	p.in_use = 0
	for t in p.tiles do p.in_use += int(t.used == p.frame)
	profile.counter("terrain patches", f64(len(p.draws)))
	profile.counter("terrain tiles in use", f64(p.in_use))
	profile.counter("terrain tiles waiting", f64(p.pending))
	profile.counter("terrain tiles generated", f64(len(p.new_tiles)))
}
