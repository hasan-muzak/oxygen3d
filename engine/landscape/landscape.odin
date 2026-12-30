// Ground that people shape. A landscape is a stack of layers over a square of samples. Nothing is changed for good:
// every tool writes into one layer what it adds to the ground below, and layers can be hidden, weakened, moved or deleted.
// Layers hold only the tiles that something was done to, and so does the memory of what can be undone.
package landscape

import "core:math"
import "core:slice"

TILE       :: 64 // samples along a tile
MAX_PAINTS :: 16 // kinds of ground that can be painted, as many as an auto material may have

// Half open: `high` is the first sample outside.
Region :: struct {
	low, high: [2]int,
}

Tile :: struct {
	add:    [TILE * TILE]f32, // metres
	paint:  ^[TILE * TILE]Paint, // nil when nothing is painted here
}

// The kind of ground somebody chose, and how much of it. An erased place has no amount.
Paint :: struct {
	kind, amount: u8,
}

Layer :: struct {
	name:            string,
	opacity:         f32,
	visible, locked: bool,
	tiles:           map[[2]i32]^Tile,
}

@(private)
Change :: struct {
	layer:  ^Layer,
	at:     [2]i32,
	before: ^Tile, // nil when there was none
}

@(private)
Step :: struct {
	changes: [dynamic]Change,
}

Landscape :: struct {
	size:    int, // samples along a side
	spacing: f64, // metres between them
	climate: Climate,
	base:    []f32, // as it was made or read, in metres
	layers:  [dynamic]^Layer, // later ones lie on top
	height:  []f32, // all of it together
	paint:   []Paint,
	bounds:  [][2]f32, // lowest and highest ground of each block
	changed: Region, // since somebody last took it
	undo:    [dynamic]Step,
	redo:    [dynamic]Step,
	open:    bool, // a stroke is being made
	touched: map[^Layer]map[[2]i32]bool, // tiles this stroke has kept already
	most:    int, // bytes that may be kept to undo
	kept:    int,
}

make_landscape :: proc(size: int, spacing: f64, most_undo := 256 << 20) -> ^Landscape {
	l := new(Landscape)
	l.size, l.spacing, l.most, l.climate = size, spacing, most_undo, DEFAULT_CLIMATE
	l.base, l.height, l.paint = make([]f32, size * size), make([]f32, size * size), make([]Paint, size * size)
	blocks := (size + BLOCK - 1) / BLOCK
	l.bounds = make([][2]f32, blocks * blocks)
	l.changed = whole(l)
	return l
}

destroy :: proc(l: ^Landscape) {
	for &s in l.undo do free_step(l, &s)
	for &s in l.redo do free_step(l, &s)
	delete(l.undo)
	delete(l.redo)
	for layer in l.layers do free_layer(layer)
	delete(l.layers)
	forget_touched(l)
	delete(l.touched)
	delete(l.base)
	delete(l.height)
	delete(l.paint)
	delete(l.bounds)
	free(l)
}

@(private)
free_tile :: proc(t: ^Tile) {
	if t == nil do return
	free(t.paint)
	free(t)
}

@(private)
free_layer :: proc(layer: ^Layer) {
	for _, t in layer.tiles do free_tile(t)
	delete(layer.tiles)
	delete(layer.name)
	free(layer)
}

@(private)
free_step :: proc(l: ^Landscape, s: ^Step) {
	for c in s.changes {
		l.kept -= tile_bytes(c.before)
		free_tile(c.before)
	}
	delete(s.changes)
}

@(private)
tile_bytes :: proc(t: ^Tile) -> int {
	return t == nil ? 0 : size_of(Tile) + (t.paint != nil ? size_of(t.paint^) : 0)
}

@(private)
copy_tile :: proc(t: ^Tile) -> ^Tile {
	if t == nil do return nil
	n := new_clone(t^)
	if t.paint != nil do n.paint = new_clone(t.paint^)
	return n
}

whole :: proc(l: ^Landscape) -> Region { return {{0, 0}, {l.size, l.size}} }

is_empty :: proc(r: Region) -> bool { return r.high.x <= r.low.x || r.high.y <= r.low.y }

overlap :: proc(a, b: Region) -> Region {
	return {{max(a.low.x, b.low.x), max(a.low.y, b.low.y)}, {min(a.high.x, b.high.x), min(a.high.y, b.high.y)}}
}

join :: proc(a, b: Region) -> Region {
	if is_empty(a) do return b
	if is_empty(b) do return a
	return {{min(a.low.x, b.low.x), min(a.low.y, b.low.y)}, {max(a.high.x, b.high.x), max(a.high.y, b.high.y)}}
}

grow :: proc(l: ^Landscape, r: Region, by: int) -> Region {
	return overlap({r.low - by, r.high + by}, whole(l))
}

// What has changed since the last call.
take_changed :: proc(l: ^Landscape) -> Region {
	defer l.changed = {}
	return l.changed
}

add_layer :: proc(l: ^Landscape, name: string) -> ^Layer {
	layer := new(Layer)
	layer.name = clone_name(name)
	layer.opacity, layer.visible = 1, true
	append(&l.layers, layer)
	return layer
}

@(private)
clone_name :: proc(s: string) -> string {
	return string(slice.clone(transmute([]byte)s))
}

// Its strokes cannot be brought back, so steps that touched it are forgotten.
remove_layer :: proc(l: ^Landscape, layer: ^Layer) {
	i, found := slice.linear_search(l.layers[:], layer)
	if !found do return
	area := layer_region(l, layer)
	forget :: proc(l: ^Landscape, steps: ^[dynamic]Step, layer: ^Layer) {
		for &s in steps do #reverse for c, k in s.changes do if c.layer == layer {
			l.kept -= tile_bytes(c.before)
			free_tile(c.before)
			unordered_remove(&s.changes, k)
		}
		#reverse for s, k in steps do if len(s.changes) == 0 {
			delete(s.changes)
			ordered_remove(steps, k)
		}
	}
	forget(l, &l.undo, layer)
	forget(l, &l.redo, layer)
	ordered_remove(&l.layers, i)
	free_layer(layer)
	compose(l, area)
}

move_layer :: proc(l: ^Landscape, from, to: int) {
	if from == to || min(from, to) < 0 || max(from, to) >= len(l.layers) do return
	layer := l.layers[from]
	ordered_remove(&l.layers, from)
	inject_at(&l.layers, to, layer)
	compose(l, layer_region(l, layer))
}

set_layer :: proc(l: ^Landscape, layer: ^Layer, opacity: f32, visible: bool) {
	if layer.opacity == opacity && layer.visible == visible do return
	layer.opacity, layer.visible = opacity, visible
	compose(l, layer_region(l, layer))
}

layer_region :: proc(l: ^Landscape, layer: ^Layer) -> (r: Region) {
	for at in layer.tiles do r = join(r, tile_region(l, at))
	return
}

@(private)
tile_region :: proc(l: ^Landscape, at: [2]i32) -> Region {
	low := [2]int{int(at.x), int(at.y)} * TILE
	return overlap({low, low + TILE}, whole(l))
}

// Puts the layers together again in a region.
compose :: proc(l: ^Landscape, area: Region) {
	r := overlap(area, whole(l))
	if is_empty(r) do return
	for y in r.low.y ..< r.high.y {
		copy(l.height[y * l.size + r.low.x:][:r.high.x - r.low.x], l.base[y * l.size + r.low.x:])
		slice.zero(l.paint[y * l.size + r.low.x:][:r.high.x - r.low.x])
	}
	for layer in l.layers {
		if !layer.visible || layer.opacity <= 0 do continue
		for ty in r.low.y / TILE ..= (r.high.y - 1) / TILE do for tx in r.low.x / TILE ..= (r.high.x - 1) / TILE {
			t := layer.tiles[{i32(tx), i32(ty)}] or_else nil
			if t == nil do continue
			part := overlap(r, tile_region(l, {i32(tx), i32(ty)}))
			for y in part.low.y ..< part.high.y {
				from := (y - ty * TILE) * TILE - tx * TILE
				for x in part.low.x ..< part.high.x {
					i := y * l.size + x
					l.height[i] += t.add[from + x] * layer.opacity
					if t.paint == nil do continue
					p := t.paint[from + x]
					if p.amount == 0 do continue
					amount := u8(f32(p.amount) * layer.opacity + 0.5)
					// The stronger of two kinds wins; the same kind adds up.
					q := &l.paint[i]
					if q.kind == p.kind do q.amount = max(q.amount, amount)
					else if amount >= q.amount do q^ = {p.kind, amount}
				}
			}
		}
	}
	find_bounds(l, r)
	l.changed = join(l.changed, r)
}

// Everything between these two is undone at once.
begin_stroke :: proc(l: ^Landscape) {
	if l.open do end_stroke(l)
	l.open = true
	append(&l.undo, Step{})
}

end_stroke :: proc(l: ^Landscape) {
	if !l.open do return
	l.open = false
	forget_touched(l)
	if len(l.undo[len(l.undo) - 1].changes) == 0 {
		pop(&l.undo)
		return
	}
	for &s in l.redo do free_step(l, &s)
	clear(&l.redo)
	for l.kept > l.most && len(l.undo) > 1 {
		free_step(l, &l.undo[0])
		ordered_remove(&l.undo, 0)
	}
}

@(private)
forget_touched :: proc(l: ^Landscape) {
	for _, m in l.touched do delete(m)
	clear(&l.touched)
}

// A tile that is about to change. How it was is kept the first time in each stroke.
@(private)
edit_tile :: proc(l: ^Landscape, layer: ^Layer, at: [2]i32) -> ^Tile {
	assert(l.open, "tools work between begin_stroke and end_stroke")
	t := layer.tiles[at] or_else nil
	if layer not_in l.touched do l.touched[layer] = {}
	seen := &l.touched[layer]
	if at not_in seen^ {
		seen[at] = true
		before := copy_tile(t)
		l.kept += tile_bytes(before)
		append(&l.undo[len(l.undo) - 1].changes, Change{layer, at, before})
	}
	if t == nil {
		t = new(Tile)
		layer.tiles[at] = t
	}
	return t
}

// Exchanges the tiles of a step with those that are there now.
@(private)
swap_step :: proc(l: ^Landscape, s: ^Step) {
	for &c in s.changes {
		now := c.layer.tiles[c.at] or_else nil
		l.kept += tile_bytes(now) - tile_bytes(c.before)
		if c.before == nil do delete_key(&c.layer.tiles, c.at)
		else do c.layer.tiles[c.at] = c.before
		c.before = now
		compose(l, tile_region(l, c.at))
	}
}

undo :: proc(l: ^Landscape) -> bool {
	end_stroke(l)
	if len(l.undo) == 0 do return false
	s := pop(&l.undo)
	swap_step(l, &s)
	append(&l.redo, s)
	return true
}

redo :: proc(l: ^Landscape) -> bool {
	end_stroke(l)
	if len(l.redo) == 0 do return false
	s := pop(&l.redo)
	swap_step(l, &s)
	append(&l.undo, s)
	return true
}

// Makes the ground in a region what `wanted` says, by changing one layer. `wanted` holds one row after the other.
write_heights :: proc(l: ^Landscape, layer: ^Layer, area: Region, wanted: []f32) {
	if layer.locked || !layer.visible || layer.opacity <= 0 || is_empty(area) do return
	wide := area.high.x - area.low.x
	for ty in area.low.y / TILE ..= (area.high.y - 1) / TILE do for tx in area.low.x / TILE ..= (area.high.x - 1) / TILE {
		part := overlap(area, tile_region(l, {i32(tx), i32(ty)}))
		t: ^Tile
		for y in part.low.y ..< part.high.y do for x in part.low.x ..< part.high.x {
			d := wanted[(y - area.low.y) * wide + x - area.low.x] - l.height[y * l.size + x]
			if d == 0 do continue
			if t == nil do t = edit_tile(l, layer, {i32(tx), i32(ty)})
			t.add[(y - ty * TILE) * TILE + x - tx * TILE] += d / layer.opacity
		}
		if t != nil do compose(l, part)
	}
}

// Bytes of all that people did, without the ground itself.
layer_bytes :: proc(l: ^Landscape) -> (n: int) {
	for layer in l.layers do for _, t in layer.tiles do n += tile_bytes(t)
	return
}

// Between samples on straight lines. Places are in samples, and those outside count as the edge.
sample :: proc(values: []f32, size: int, p: [2]f64) -> f32 {
	x, y := clamp(p.x, 0, f64(size - 1)), clamp(p.y, 0, f64(size - 1))
	i, j := min(int(x), size - 2), min(int(y), size - 2)
	u, v := f32(x - f64(i)), f32(y - f64(j))
	k := j * size + i
	return math.lerp(math.lerp(values[k], values[k + 1], u), math.lerp(values[k + size], values[k + size + 1], u), v)
}
