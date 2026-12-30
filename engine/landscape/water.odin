package landscape

import "core:container/priority_queue"
import "core:math"
import "core:slice"

// What water does to ground. All of it gives the same for the same input, on every run.

@(private)
NEXT :: [8][2]int{{1, 0}, {0, 1}, {-1, 0}, {0, -1}, {1, 1}, {-1, 1}, {-1, -1}, {1, -1}}

// Where the water of every place goes, and how much comes along.
Drainage :: struct {
	to:    []i32, // the neighbour it runs to; itself at the edge
	area:  []f32, // square metres whose water passes here
	lake:  []f32, // metres of water that would stand here
	order: []i32, // from the sea upwards: everybody comes after the place it runs to
}

destroy_drainage :: proc(d: ^Drainage) {
	delete(d.to)
	delete(d.area)
	delete(d.lake)
	delete(d.order)
	d^ = {}
}

// Floods the ground from its edge inwards, lowest first (Barnes and others, 2014). So each place knows a way out, through
// lakes too, and no place is left without one.
drain :: proc(height: []f32, wide, tall: int, spacing: f64, allocator := context.allocator) -> (d: Drainage) {
	Spot :: struct {
		level: f32,
		turn:  u32, // among equal heights by chance, or rivers would cross lakes in straight lines
		at:    i32,
	}
	n := wide * tall
	d.to, d.area = make([]i32, n, allocator), make([]f32, n, allocator)
	d.lake, d.order = make([]f32, n, allocator), make([]i32, n, allocator)
	queue: priority_queue.Priority_Queue(Spot)
	priority_queue.init(&queue, proc(a, b: Spot) -> bool { return a.level != b.level ? a.level < b.level : a.turn != b.turn ? a.turn < b.turn : a.at < b.at }, proc(q: []Spot, i, j: int) { q[i], q[j] = q[j], q[i] }, 1024, allocator)
	defer priority_queue.destroy(&queue)
	done := make([]bool, n, allocator)
	defer delete(done, allocator)
	for y in 0 ..< tall do for x in 0 ..< wide {
		if x > 0 && y > 0 && x < wide - 1 && y < tall - 1 do continue
		i := y * wide + x
		done[i], d.to[i] = true, i32(i)
		priority_queue.push(&queue, Spot{height[i], mix(u32(i), 5), i32(i)})
	}
	count := 0
	for priority_queue.len(queue) > 0 {
		s := priority_queue.pop(&queue)
		d.order[count] = s.at
		count += 1
		d.lake[s.at] = s.level - height[s.at]
		x, y := int(s.at) % wide, int(s.at) / wide
		for o in NEXT {
			i, j := x + o.x, y + o.y
			if i < 0 || j < 0 || i >= wide || j >= tall do continue
			k := j * wide + i
			if done[k] do continue
			done[k], d.to[k] = true, s.at
			priority_queue.push(&queue, Spot{max(height[k], s.level), mix(u32(k), 5), i32(k)})
		}
	}
	// On dry ground water takes the steepest way, not that of the flood.
	for y in 1 ..< tall - 1 do for x in 1 ..< wide - 1 {
		k := y * wide + x
		if d.lake[k] > 0 do continue
		best: f32
		for o, i in NEXT {
			m := (y + o.y) * wide + x + o.x
			if fall := (height[k] - height[m] - d.lake[m]) * (i < 4 ? 1 : 0.70710678); fall > best do best, d.to[k] = fall, i32(m)
		}
	}
	cell := f32(spacing * spacing)
	slice.fill(d.area, cell)
	#reverse for k in d.order do if int(d.to[k]) != int(k) do d.area[d.to[k]] += d.area[k]
	return
}

// Rivers cut valleys over a long time: the more water and the steeper, the deeper (stream power law), solved from the
// sea upwards so that long steps stay stable (Braun and Willett, 2013). `uplift` in metres for each step.
carve :: proc(height: []f32, wide, tall: int, spacing: f64, steps: int, strength: f32, uplift: []f32 = nil) {
	for _ in 0 ..< steps {
		d := drain(height, wide, tall, spacing)
		defer destroy_drainage(&d)
		for k in d.order {
			to := int(d.to[k])
			if to == int(k) {
				if uplift != nil do height[k] += uplift[k] * 0.3 // a river leaves here, too, only lower
				continue
			}
			if uplift != nil do height[k] += uplift[k]
			slanted := (to - int(k)) % wide != 0 && abs(to - int(k)) > 1
			f := strength * math.sqrt(d.area[k]) / f32(spacing) * (slanted ? 0.70710678 : 1)
			below := height[to]
			if height[k] > below do height[k] = (height[k] + f * below) / (1 + f)
		}
		creep(height, wide, tall, 0.06)
	}
}

Rain :: struct {
	drops: int,
	seed:  u32,
}

// Single drops run downhill, take earth where they are fast and leave it where they slow down. Makes gullies and the
// flat fans below them. Nothing is lost: what a drop still carries at its end stays there.
rain :: proc(height: []f32, wide, tall: int, spacing: f64, r: Rain) {
	if wide < 4 || tall < 4 do return
	// Drops run at most RAIN_STEPS samples far, so those of every second block never meet and fall at the same time.
	Shower :: struct {
		using r:    Rain,
		height:     []f32,
		wide, tall: int,
		spacing:    f64,
		blocks:     [2]int,
		turn:       int,
	}
	s := Shower{r, height, wide, tall, spacing, {(wide + RAIN_BLOCK - 1) / RAIN_BLOCK, (tall + RAIN_BLOCK - 1) / RAIN_BLOCK}, 0}
	for turn in 0 ..< 4 {
		s.turn = turn
		across, down := (s.blocks.x + 1 - turn & 1) / 2, (s.blocks.y + 1 - turn >> 1) / 2
		if across * down == 0 do continue
		share_work(across * down, &s, proc(s: ^Shower, i: int) {
			across := (s.blocks.x + 1 - s.turn & 1) / 2
			at := [2]int{i % across * 2 + s.turn & 1, i / across * 2 + s.turn >> 1}
			low := at * RAIN_BLOCK
			size := [2]int{min(RAIN_BLOCK, s.wide - low.x), min(RAIN_BLOCK, s.tall - low.y)}
			fall(s.height, s.wide, s.tall, s.spacing, low, size, int(f64(s.drops) * f64(size.x * size.y) / f64(s.wide * s.tall) + 0.5), mix(u32(at.y * s.blocks.x + at.x), s.seed)) // chances of its own
		})
	}
}

@(private)
RAIN_STEPS :: 96
// Two ways and the width of what drops change have to fit between blocks that are rained on together.
@(private)
RAIN_BLOCK :: 256
#assert(RAIN_BLOCK > 2 * (RAIN_STEPS + 6))

// The drops that start in one block.
@(private)
fall :: proc(height: []f32, wide, tall: int, spacing: f64, low, size: [2]int, drops: int, seed: u32) {
	KEEP, HOLD, TAKE, LEAVE, DRY :: f32(0.2), f32(4), f32(0.12), f32(0.08), f32(0.05)
	unit := f32(1 / spacing) // heights in samples, so slopes are what they look like
	for n in 0 ..< drops {
		a, b := mix(u32(n), seed), mix(u32(n), seed + 0x9e3779b9)
		p := [2]f32{f32(low.x) + f32(a) / 4294967296 * f32(size.x), f32(low.y) + f32(b) / 4294967296 * f32(size.y)}
		dir: [2]f32
		speed, water, load: f32 = 1, 1, 0
		steep: f32 = -1 // of the last steps together: following every bump, drops would build ripples
		for _ in 0 ..< RAIN_STEPS { // by then it is dry, and has left its earth on the way and not in a heap
			i, j := int(p.x), int(p.y)
			if i < 1 || j < 1 || i >= wide - 2 || j >= tall - 2 do break
			u, v := p.x - f32(i), p.y - f32(j)
			k := j * wide + i
			h00, h10, h01, h11 := height[k], height[k + 1], height[k + wide], height[k + wide + 1]
			slope := [2]f32{math.lerp(h10 - h00, h11 - h01, v), math.lerp(h01 - h00, h11 - h10, u)} * unit
			dir = dir * KEEP - slope * (1 - KEEP)
			length := math.sqrt(dir.x * dir.x + dir.y * dir.y)
			if length < 1e-6 do break
			dir /= length
			q := p + dir
			x, y := int(q.x), int(q.y)
			if x < 0 || y < 0 || x >= wide - 1 || y >= tall - 1 do break
			m := y * wide + x
			s, t := q.x - f32(x), q.y - f32(y)
			here := math.lerp(math.lerp(h00, h10, u), math.lerp(h01, h11, u), v)
			there := math.lerp(math.lerp(height[m], height[m + 1], s), math.lerp(height[m + wide], height[m + wide + 1], s), t)
			fall := (here - there) * unit
			steep = steep < 0 ? max(fall, 0) : math.lerp(steep, max(fall, 0), f32(0.15))
			room := max(steep, 0.01) * speed * water * HOLD
			change: f32 // in samples, what the ground gains
			if fall < 0 do change = min(-fall, load) // fills the hole behind it
			else if load > room do change = (load - room) * LEAVE
			else do change = -min((room - load) * TAKE, fall * 0.5)
			load -= change
			spread(height, wide, tall, p, change * f32(spacing))
			speed = math.sqrt(max(speed * speed + fall * 4, 0))
			water *= 1 - DRY
			p = q
		}
		// The rest settles where the drop ends.
		spread(height, wide, tall, p, load * f32(spacing))
	}
}

// Over a round place three samples wide each way: drops that change single samples leave holes like needles.
@(private)
spread :: proc(height: []f32, wide, tall: int, p: [2]f32, much: f32) {
	x0, y0 := max(int(p.x) - 2, 0), max(int(p.y) - 2, 0)
	x1, y1 := min(int(p.x) + 3, wide - 1), min(int(p.y) + 3, tall - 1)
	share: [6][6]f32
	sum: f32
	for y in y0 ..= y1 do for x in x0 ..= x1 {
		dx, dy := f32(x) - p.x, f32(y) - p.y
		w := max(1 - (dx * dx + dy * dy) / 9, 0)
		share[y - y0][x - x0] = w
		sum += w
	}
	if sum <= 0 do return
	for y in y0 ..= y1 do for x in x0 ..= x1 do height[y * wide + x] += much * share[y - y0][x - x0] / sum
}

// Ground steeper than loose stones can lie slides down until it does. `steepest` is the tangent of that angle.
slide :: proc(height: []f32, wide, tall: int, spacing: f64, steepest: f32, steps: int) {
	Land :: struct {
		height, moved: []f32,
		wide, tall:    int,
		spacing:       f64,
		steepest:      f32,
		odd:           int,
	}
	s := Land{height, make([]f32, wide * tall), wide, tall, spacing, steepest, 0}
	defer delete(s.moved)
	// Earth moves one row at most, so every second band can slide at the same time.
	BAND :: 32
	bands := (tall + BAND - 1) / BAND
	for _ in 0 ..< steps {
		slice.zero(s.moved)
		for odd in 0 ..< 2 {
			s.odd = odd
			share_work((bands + 1 - odd) / 2, &s, proc(s: ^Land, i: int) {
				first := (i * 2 + s.odd) * BAND
				slide_rows(s.height, s.moved, s.wide, s.tall, s.spacing, s.steepest, first, min(first + BAND, s.tall))
			})
		}
		for &h, i in height do h += s.moved[i]
	}
}

@(private)
slide_rows :: proc(height, moved: []f32, wide, tall: int, spacing: f64, steepest: f32, first, last: int) {
	for y in first ..< last do for x in 0 ..< wide {
		k := y * wide + x
		over: [8]f32
		sum, most: f32
		for o, i in NEXT {
			a, b := x + o.x, y + o.y
			if a < 0 || b < 0 || a >= wide || b >= tall do continue
			d := height[k] - height[b * wide + a] - steepest * f32(spacing) * (i < 4 ? 1 : 1.41421356)
			if d <= 0 do continue
			over[i] = d
			sum += d
			most = max(most, d)
		}
		if sum <= 0 do continue
		goes := most * 0.25
		moved[k] -= goes
		for o, i in NEXT do if over[i] > 0 do moved[(y + o.y) * wide + x + o.x] += goes * over[i] / sum
	}
}

@(private)
mix :: proc "contextless" (a, seed: u32) -> u32 {
	h := a * 0x9e3779b1 ~ seed * 0x85ebca77
	h ~= h >> 15; h *= 0x2c1b3c6d
	h ~= h >> 12; h *= 0x297a2d39
	return h ~ h >> 15
}

// Soil creeps downhill and rounds everything off a little.
@(private)
creep :: proc(height: []f32, wide, tall: int, share: f32) {
	above, here := make([]f32, wide), make([]f32, wide)
	defer delete(above)
	defer delete(here)
	copy(above, height[:wide])
	for y in 1 ..< tall - 1 {
		row := height[y * wide:][:wide]
		copy(here, row)
		for x in 1 ..< wide - 1 {
			mean := (here[x - 1] + here[x + 1] + above[x] + height[(y + 1) * wide + x]) * 0.25
			row[x] = math.lerp(here[x], mean, share)
		}
		above, here = here, above
	}
}
