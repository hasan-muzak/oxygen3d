// Finds where water runs on a height map and cuts its bed.
//
//     rivers LAND RAIN SIZE_M OUT_FOLDER
//
// LAND holds N x N 32-bit floats, metres above the sea; RAIN the same from 0 to 1.
// Rain runs downhill and collects. Hollows that are large enough become lakes,
// brooks that collect enough become rivers. Every river only ever cuts into the
// ground, so no water stands above the land beside it. Writes into OUT_FOLDER:
//
//     ground.f32  the land with beds and banks
//     level.f32   surface of the water, DRY where there is none beside or on it
//     run.f32     four values: flow east, flow south, roughness, kind (0 dry, 1 sea, 2 lake, 3 river)
//     falls.json  waterfalls
package rivers

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

DRY :: -1e6

SPRING      :: 2.5   // km2 of wet land that feed the beginning of a river
LAKE_DEPTH  :: 5.0   // m, shallower hollows are cut through
LAKE_AREA   :: 0.05  // km2
FREE        :: 0.6   // m of bank above the water; more than the roughness the engine adds
FALL_REACH  :: 90.0  // m of river that one waterfall replaces
FALL_LEAST  :: 16.0  // m
FALL_MOST   :: 45.0  // m
FALL_APART  :: 600.0 // m

Kind :: enum u8 {Land, Sea, Lake}

Node :: struct {
	at:    [2]f32, // cells
	cell:  int,
	down:  int,    // the next node, or -1
	up:    int,    // the largest one that flows into it, or -1
	area:  f32,    // km2
	half:  f32,    // half the width, m
	depth: f32,    // m
	level: f32,    // m
	cap:   f32,    // the level may not be higher
	base:  f32,    // nor lower: the lake or sea it runs into
	rough: f32,
	bank:  f32,    // the level without its steps, for the slopes beside it
	fixed: bool,   // in a lake or the sea
	fall:  int,    // 1 + the waterfall it is next to
}

n: int
cell_size: f32
NEIGHBOURS := [8][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {1, 1}, {-1, 1}, {1, -1}, {-1, -1}}

main :: proc() {
	if len(os.args) != 5 {
		fmt.eprintln("rivers LAND RAIN SIZE_M OUT_FOLDER")
		os.exit(1)
	}
	land, rain := read(os.args[1]), read(os.args[2])
	n = int(math.round(math.sqrt(f64(len(land)))))
	size, ok := strconv.parse_f64(os.args[3])
	if !ok || n < 16 || n * n != len(land) || len(rain) != len(land) {
		fmt.eprintln("LAND and RAIN must be squares of the same size, SIZE_M a number")
		os.exit(1)
	}
	cell_size = f32(size) / f32(n)

	ground, level, run, falls, count, lakes := find_water(land, rain)

	out := os.args[4]
	write(out, "ground.f32", slice.to_bytes(ground))
	write(out, "level.f32", slice.to_bytes(level))
	write(out, "run.f32", slice.to_bytes(run))
	text := strings.builder_make()
	strings.write_string(&text, "[")
	for f, i in falls do fmt.sbprintf(&text, "%s\n {{\"x\": %.6f, \"y\": %.6f, \"east\": %.4f, \"south\": %.4f, \"width\": %.1f, \"top\": %.2f, \"bottom\": %.2f}}",
		i > 0 ? "," : "", f.at.x / f32(n), f.at.y / f32(n), f.way.x, f.way.y, f.width, f.top, f.bottom)
	strings.write_string(&text, "\n]\n")
	write(out, "falls.json", transmute([]byte)strings.to_string(text))
	fmt.printfln("%d river nodes, %d lakes, %d waterfalls", count, lakes, len(falls))
}

// Needs `n` and `cell_size`.
find_water :: proc(land, rain: []f32) -> (ground, level: []f32, run: [][4]f32, falls: []Fall, count, lakes: int) {
	kind := make([]Kind, n * n)
	filled, down, order := drain(land, kind)
	lakes = find_lakes(land, filled, kind)
	area := make([]f32, n * n)
	for i in 0 ..< n * n do area[i] = kind[i] == .Sea ? 0 : (0.3 + 1.0 * rain[i]) * cell_size * cell_size * 1e-6
	#reverse for i in order do if down[i] >= 0 do area[down[i]] += area[i]

	nodes := make_nodes(land, filled, kind, down, order, area)
	place(nodes)
	set_levels(nodes, land)
	falls = cut_falls(nodes)
	ground, level, run = carve(nodes, falls, land, filled, kind)
	return ground, level, run, falls, len(nodes), lakes
}

read :: proc(path: string) -> []f32 {
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s (%v)", path, err)
		os.exit(1)
	}
	return slice.reinterpret([]f32, bytes)
}

write :: proc(folder, name: string, bytes: []byte) {
	path, _ := filepath.join({folder, name}, context.temp_allocator)
	if err := os.write_entire_file(path, bytes); err != nil {
		fmt.eprintfln("cannot write %s (%v)", path, err)
		os.exit(1)
	}
}

// Floods the land from the sea upwards, always at the lowest shore. Gives the
// height water stands at everywhere, the way it leaves, and all cells from the
// lowest to the highest.
drain :: proc(land: []f32, kind: []Kind) -> (filled: []f32, down: []i32, order: []i32) {
	filled, down = make([]f32, n * n), make([]i32, n * n)
	list := make([dynamic]i32, 0, n * n)
	done := make([]bool, n * n)
	heap := make([dynamic]u64, 0, n * 8)
	hollow := make([dynamic]i32, 0, 1 << 16)
	defer {
		delete(done)
		delete(heap)
		delete(hollow)
	}
	// A little chance keeps brooks on even slopes from running dead straight.
	rough :: proc(land: []f32, i: int) -> f32 {
		return land[i] + 0.35 * f32(scramble(u32(i)) & 1023) / 1023
	}
	key :: proc(h: f32, i: int) -> u64 {
		return u64((h + 20_000) * 1000) << 32 | u64(i)
	}
	for i in 0 ..< n do for at in ([4]int{i, (n - 1) * n + i, i * n, i * n + n - 1}) {
		if done[at] do continue
		done[at] = true
		down[at] = -1
		filled[at] = land[at]
		push(&heap, key(rough(land, at), at))
	}
	head := 0
	for len(heap) > 0 || head < len(hollow) {
		c: int
		if head < len(hollow) {
			c = int(hollow[head])
			head += 1
		} else {
			clear(&hollow)
			head = 0
			c = int(take(&heap) & 0xffff_ffff)
		}
		append(&list, i32(c))
		// The open sea reaches the edge of the map below its level.
		if land[c] < 0 && (down[c] < 0 || kind[down[c]] == .Sea) do kind[c] = .Sea
		x, y := c % n, c / n
		for d in NEIGHBOURS {
			u, v := x + d.x, y + d.y
			if u < 0 || v < 0 || u >= n || v >= n do continue
			k := v * n + u
			if done[k] do continue
			done[k] = true
			down[k] = i32(c)
			filled[k] = max(land[k], filled[c])
			if rough(land, k) <= filled[c] && kind[c] != .Sea do append(&hollow, i32(k))
			else do push(&heap, key(max(rough(land, k), filled[c]), k))
		}
	}
	return filled, down, list[:]
}

push :: proc(heap: ^[dynamic]u64, v: u64) {
	append(heap, v)
	i := len(heap) - 1
	for i > 0 {
		p := (i - 1) / 2
		if heap[p] <= v do break
		heap[i] = heap[p]
		i = p
	}
	heap[i] = v
}

take :: proc(heap: ^[dynamic]u64) -> u64 {
	top := heap[0]
	v := pop(heap)
	count := len(heap)
	if count == 0 do return top
	i := 0
	for {
		k := 2 * i + 1
		if k >= count do break
		if k + 1 < count && heap[k + 1] < heap[k] do k += 1
		if heap[k] >= v do break
		heap[i] = heap[k]
		i = k
	}
	heap[i] = v
	return top
}

// Keeps the large hollows as lakes; the others get a way out later.
find_lakes :: proc(land, filled: []f32, kind: []Kind) -> (count: int) {
	seen := make([]bool, n * n)
	defer delete(seen)
	part: [dynamic]i32
	defer delete(part)
	least := int(LAKE_AREA * 1e6 / (cell_size * cell_size))
	for i in 0 ..< n * n {
		if seen[i] || kind[i] == .Sea || filled[i] - land[i] < 0.05 do continue
		clear(&part)
		append(&part, i32(i))
		seen[i] = true
		deepest: f32 = 0
		for at := 0; at < len(part); at += 1 {
			c := int(part[at])
			deepest = max(deepest, filled[c] - land[c])
			x, y := c % n, c / n
			for d in NEIGHBOURS[:4] {
				u, v := x + d.x, y + d.y
				if u < 0 || v < 0 || u >= n || v >= n do continue
				k := v * n + u
				if seen[k] || kind[k] == .Sea || filled[k] - land[k] < 0.05 || abs(filled[k] - filled[c]) > 0.01 do continue
				seen[k] = true
				append(&part, i32(k))
			}
		}
		if len(part) < least || deepest < LAKE_DEPTH do continue
		count += 1
		for c in part do kind[c] = .Lake
	}
	return
}

make_nodes :: proc(land, filled: []f32, kind: []Kind, down, order: []i32, area: []f32) -> []Node {
	index := make([]i32, n * n)
	defer delete(index)
	slice.fill(index, -1)
	nodes: [dynamic]Node
	// From the springs down, so that every node comes after all that feed it.
	#reverse for c in order {
		if area[c] < SPRING do continue
		// One node in the sea ends the river.
		if kind[c] == .Sea && index[c] != -2 do continue
		a := area[c]
		index[c] = i32(len(nodes))
		append(&nodes, Node {
			at = {f32(int(c) % n) + 0.5, f32(int(c) / n) + 0.5}, cell = int(c), down = -1, up = -1, area = a,
			half = max(4.5 * math.sqrt(a), 1.05 * cell_size), depth = clamp(0.55 * math.pow(a, 0.42), 0.7, 5),
			fixed = kind[c] != .Land, base = kind[c] == .Land ? 0 : filled[c],
		})
		if kind[c] == .Sea do nodes[len(nodes) - 1].base = 0
		else if down[c] >= 0 && kind[down[c]] == .Sea do index[down[c]] = -2
	}
	for &p, i in nodes {
		if kind[p.cell] == .Sea || down[p.cell] < 0 do continue
		p.down = int(index[down[p.cell]])
		if p.down < 0 do continue
		q := &nodes[p.down]
		if q.up < 0 || nodes[q.up].area < p.area do q.up = i
	}
	#reverse for &p in nodes do if p.down >= 0 do p.base = max(p.base, nodes[p.down].base)
	return nodes[:]
}

// The grid only knows eight directions. This bends the rivers smoothly and lets
// them wander where the land is flat.
place :: proc(nodes: []Node) {
	next := make([][2]f32, len(nodes))
	defer delete(next)
	smooth :: proc(nodes: []Node, next: [][2]f32, times: int) {
		for _ in 0 ..< times {
			for p, i in nodes {
				next[i] = p.at
				if p.up >= 0 && p.down >= 0 do next[i] = 0.5 * p.at + 0.25 * (nodes[p.up].at + nodes[p.down].at)
			}
			for &p, i in nodes do p.at = next[i]
		}
	}
	smooth(nodes, next, 24)
}

sample :: proc(field: []f32, at: [2]f32) -> f32 {
	p := linalg.clamp(at - 0.5, [2]f32{0, 0}, [2]f32{f32(n) - 1.001, f32(n) - 1.001})
	x, y := int(p.x), int(p.y)
	f := p - {f32(x), f32(y)}
	i := y * n + x
	return math.lerp(math.lerp(field[i], field[i + 1], f.x), math.lerp(field[i + n], field[i + n + 1], f.x), f.y)
}

way :: proc(nodes: []Node, i: int) -> [2]f32 {
	a, b := i, i
	for _ in 0 ..< 3 {
		if nodes[a].up >= 0 do a = nodes[a].up
		if nodes[b].down >= 0 do b = nodes[b].down
	}
	d := nodes[b].at - nodes[a].at
	l := linalg.length(d)
	return l > 1e-4 ? d / l : {1, 0}
}

// Rivers never climb and lie below the lowest ground across their width.
set_levels :: proc(nodes: []Node, land: []f32) {
	settle :: proc(nodes: []Node) {
		for &p in nodes {
			p.level = max(min(p.level, p.cap), p.base)
			if p.down >= 0 do nodes[p.down].level = min(nodes[p.down].level, p.level)
		}
	}
	for &p, i in nodes {
		p.cap = 1e6
		if p.fixed {
			p.cap = p.base
		} else {
			d := way(nodes, i)
			side := [2]f32{-d.y, d.x}
			reach := p.half / cell_size + 0.7
			for k in -4 ..= 4 do p.cap = min(p.cap, sample(land, p.at + side * reach * f32(k) / 4))
			p.cap = max(p.cap - 0.5 - 0.2 * p.depth, p.base)
		}
		p.level = p.cap
	}
	settle(nodes)
	next := make([]f32, len(nodes))
	defer delete(next)
	for _ in 0 ..< 60 {
		for p, i in nodes {
			next[i] = p.level
			if p.up >= 0 && p.down >= 0 && !p.fixed do next[i] = 0.5 * p.level + 0.25 * (nodes[p.up].level + nodes[p.down].level)
		}
		for &p, i in nodes do p.level = max(min(next[i], p.cap), p.base)
	}
	settle(nodes)
}

Fall :: struct {
	at, way:            [2]f32,
	width, top, bottom: f32,
}

// Where a river runs down steeply it cuts back into the rock: level up to the
// edge, then one drop into a gorge. Only ever lowers the river.
cut_falls :: proc(nodes: []Node) -> []Fall {
	Try :: struct {
		at:   int,
		drop: f32,
	}
	tries: [dynamic]Try
	lower :: proc(nodes: []Node, i: int, reach: f32) -> (end: int) {
		end = i
		gone: f32 = 0
		for nodes[end].down >= 0 && gone < reach && !nodes[end].fixed {
			gone += linalg.distance(nodes[end].at, nodes[nodes[end].down].at) * cell_size
			end = nodes[end].down
		}
		return
	}
	for p, i in nodes {
		if p.fixed || p.down < 0 || nodes[p.down].fixed do continue
		if drop := p.level - nodes[lower(nodes, i, FALL_REACH)].level; drop > FALL_LEAST do append(&tries, Try{i, drop * math.pow(p.half, 0.5)})
	}
	slice.sort_by(tries[:], proc(a, b: Try) -> bool {return a.drop > b.drop})
	falls: [dynamic]Fall
	for t in tries {
		p := &nodes[t.at]
		free := true
		for f in falls do free &&= linalg.distance(f.at, p.at) * cell_size > FALL_APART
		if !free do continue
		end := lower(nodes, t.at, FALL_REACH)
		bottom := max(nodes[end].level, p.level - FALL_MOST)
		if p.level - bottom < FALL_LEAST do continue
		k := p.down
		pool := 0
		for k >= 0 && nodes[k].level > bottom {
			q := &nodes[k]
			q.level = bottom
			q.rough = max(q.rough, 1 - f32(pool) * 0.07)
			if pool < 8 {
				// The falling water digs a pool.
				// It opens up a little after the edge, or the upper reach would, too.
				q.half = max(q.half, p.half * (pool < 3 ? 1 + 0.2 * f32(pool) : 1.8 - 0.1 * f32(pool)))
				q.depth = max(q.depth, 5 - 0.5 * f32(pool))
			}
			pool += 1
			k = q.down
		}
		q := nodes[p.down]
		above, below := t.at, p.down
		for _ in 0 ..< 5 {
			nodes[above].fall, nodes[below].fall = len(falls) + 1, len(falls) + 1
			if nodes[above].up >= 0 do above = nodes[above].up
			if nodes[below].down >= 0 do below = nodes[below].down
		}
		append(&falls, Fall{at = (p.at + q.at) / 2, way = way(nodes, t.at), width = 2 * p.half, top = p.level, bottom = bottom})
	}
	for &p in nodes do if p.down >= 0 do nodes[p.down].level = min(nodes[p.down].level, p.level)
	return falls[:]
}

scramble :: proc(v: u32) -> u32 {
	h := v * 0x9e3779b9
	h ~= h >> 15
	h *= 0x2c1b3c6d
	h ~= h >> 12
	h *= 0x297a2d39
	return h ~ h >> 15
}

// Smooth chance from -1 to 1; `at` in units of its size.
noise :: proc(at: [2]f32, seed: u32) -> f32 {
	fl := linalg.floor(at)
	f := at - fl
	w := f * f * (3 - 2 * f)
	value :: proc(x, y: i32, seed: u32) -> f32 {
		return f32(scramble(u32(x) ~ scramble(u32(y) ~ seed)) & 0xffff) / 32767.5 - 1
	}
	x, y := i32(fl.x), i32(fl.y)
	return math.lerp(math.lerp(value(x, y, seed), value(x + 1, y, seed), w.x), math.lerp(value(x, y + 1, seed), value(x + 1, y + 1, seed), w.x), w.y)
}

// Presses beds and banks into the land.
carve :: proc(nodes: []Node, falls: []Fall, land, filled: []f32, kind: []Kind) -> (ground, level: []f32, run: [][4]f32) {
	Near :: struct {
		out:   f32, // metres outside of the edge of the water, negative inside
		node:  i32,
		along: f32,
	}
	near := make([]Near, n * n)
	slice.fill(near, Near{1e9, -1, 0})
	next := make([]f32, len(nodes))
	for &p in nodes do p.bank = p.level
	for _ in 0 ..< 40 {
		for p, i in nodes do next[i] = p.up >= 0 && p.down >= 0 ? 0.5 * p.bank + 0.25 * (nodes[p.up].bank + nodes[p.down].bank) : p.bank
		for &p, i in nodes do p.bank = next[i]
	}
	REACH :: 110.0 // m beside a river that it may shape
	for p, i in nodes {
		if p.down < 0 do continue
		q := nodes[p.down]
		reach := (max(p.half, q.half) * 1.3 + REACH) / cell_size
		low := linalg.min(p.at, q.at) - reach
		high := linalg.max(p.at, q.at) + reach
		d := q.at - p.at
		l2 := max(linalg.dot(d, d), 1e-6)
		for y in max(int(low.y), 0) ..= min(int(high.y), n - 1) do for x in max(int(low.x), 0) ..= min(int(high.x), n - 1) {
			at := [2]f32{f32(x) + 0.5, f32(y) + 0.5}
			t := clamp(linalg.dot(at - p.at, d) / l2, 0, 1)
			out := linalg.distance(at, p.at + d * t) * cell_size - math.lerp(p.half, q.half, t)
			if c := &near[y * n + x]; out < c.out do c^ = {out, i32(i), t}
		}
	}

	ground, level, run = make([]f32, n * n), make([]f32, n * n), make([][4]f32, n * n)
	for c in 0 ..< n * n {
		ground[c], level[c] = land[c], DRY
		at := [2]f32{f32(c % n) + 0.5, f32(c / n) + 0.5}
		if kind[c] == .Sea do level[c], run[c] = 0, {0, 0, 0, 1}
		if kind[c] == .Lake do level[c], run[c] = filled[c], {0, 0, 0, 2}
		if near[c].node < 0 do continue
		p := nodes[near[c].node]
		q := nodes[p.down]
		t := near[c].along
		half, depth := math.lerp(p.half, q.half, t), math.lerp(p.depth, q.depth, t)
		// An uneven edge.
		out := near[c].out + half * 0.22 * noise(at * cell_size / 38, 7)
		drop := p.level - q.level
		surface := drop > 6 ? (t < 0.5 ? p.level : q.level) : math.lerp(p.level, q.level, t)
		bed := surface
		beside_fall, wall := false, f32(DRY)
		if p.fall > 0 {
			// The edge is a straight line across the river. The rock drops a little
			// before the water does, and leaves room for how curves between the
			// samples swing past a step.
			f := falls[p.fall - 1]
			s := linalg.dot(at - f.at, f.way) * cell_size
			surface = s < 0 ? max(surface, f.top) : f.bottom
			if abs(s) < cell_size / 2 do surface = math.lerp(f.top, f.bottom, s / cell_size + 0.5)
			bed = s < -1.5 * cell_size ? surface : math.lerp(f.top, f.bottom, clamp(s / cell_size + 1.5, 0, 1))
			if s < 0 && s > -4 * cell_size do bed -= 0.09 * (f.top - f.bottom)
			bed = min(bed, surface)
			beside_fall = s > -1.5 * cell_size && s < 1.5 * cell_size
			// The rock on both sides stands as high as the upper bank.
			if s > -3 * cell_size && s < 1.2 * cell_size do wall = f.top + 1.5
		}
		steep := drop / max(linalg.distance(p.at, q.at) * cell_size, 1)
		if kind[c] != .Land {
			// Where a river ends in still water it keeps its bed for a while.
			if out < 0 do ground[c] = min(ground[c], level[c] - depth * (1 - math.pow(1 + out / half, 2)))
			continue
		}
		if out < 0 {
			middle := 1 + out / half
			ground[c] = min(land[c], bed - depth * (1 - middle * middle) - 0.15)
			level[c] = surface
			d := way(nodes, int(near[c].node))
			speed := clamp(0.25 + 1.5 * math.sqrt(min(steep, 0.6)), 0, 1) * (1 - 0.5 * middle * middle)
			rapid := linalg.smoothstep(f32(0.03), 0.30, steep) * 0.6
			run[c] = {d.x * speed, d.y * speed, max(math.lerp(p.rough, q.rough, t), rapid), 3}
			continue
		}
		// Banks: no steeper than the rock holds, and never below the water.
		hold := math.lerp(f32(0.30), 1.5, linalg.smoothstep(f32(0.02), 0.25, max(steep, p.rough * 0.3))) * (1 + 0.35 * noise(at * cell_size / 70, 11))
		most := math.lerp(surface, max(surface, math.lerp(p.bank, q.bank, t)), linalg.smoothstep(f32(0), 30, out)) + FREE + out * hold + out * out * 0.004
		weight := linalg.smoothstep(f32(REACH), REACH * 0.6, out)
		ground[c] = math.lerp(land[c], min(land[c], most), weight)
		ground[c] = max(ground[c], surface + FREE * min(out / 3, 1) - max(out - 2 * cell_size, 0) * 0.6)
		if out < 30 do ground[c] = max(ground[c], min(land[c], wall))
		if out < 1.6 * cell_size && ground[c] > surface && !beside_fall do level[c] = surface
	}
	// Beside a waterfall the upper reach needs its bank as well.
	for c in 0 ..< n * n {
		if run[c].w != 0 do continue
		x, y := c % n, c / n
		for d in NEIGHBOURS {
			u, v := x + d.x, y + d.y
			if u < 0 || v < 0 || u >= n || v >= n || run[v * n + u].w != 3 do continue
			ground[c] = max(ground[c], level[v * n + u] + FREE)
		}
	}
	// Still water needs a rim, too, except where a river leaves it.
	for c in 0 ..< n * n {
		if run[c].w != 0 do continue
		x, y := c % n, c / n
		for d in NEIGHBOURS {
			u, v := x + d.x, y + d.y
			if u < 0 || v < 0 || u >= n || v >= n do continue
			k := v * n + u
			if run[k].w != 1 && run[k].w != 2 do continue
			if run[k].w == 2 do ground[c] = max(ground[c], level[k] + 0.3)
			if level[c] == DRY && ground[c] >= level[k] do level[c] = level[k]
		}
	}
	return
}
