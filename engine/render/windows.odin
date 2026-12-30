package render

import "../gpu"
import "../landscape"
import "../planet"
import "../profile"
import "core:math"
import "core:math/linalg"
import "core:sync"
import "core:thread"
import "core:time"

// Fine samples around the eye for landscapes that are too large for memory. Each level is a height map like all others, a square
// that lies on the coarser ones and fades into them. Another thread fills a second square before the first gets too far from the
// eye, so nothing waits: where fine samples are missing, coarser ones are seen. Memory is the same however large the land is.

WINDOW_LEVELS :: 6
@(private)
WINDOW_SIZE :: 1024 // samples along a square
@(private)
WINDOW_STEP :: 64 // squares begin at multiples of this
@(private)
WINDOW_FADE :: 0.2 // of the half width

@(private)
Window :: struct {
	low:     [2]int, // its first sample, in those of its level
	known:   bool, // it is on the ground
	slot:    int, // which of the two squares is shown
	free_at: u64, // the other one is still read by the GPU until this frame
	stale:   bool, // the land has changed since
}

@(private)
Window_Job :: struct {
	worker:       ^thread.Thread,
	source:       ^landscape.Source,
	level:        int, // 1 is the first one finer than the coarse samples
	low:          [2]int,
	heights:      []f32,
	cover, marks: [][4]u8,
	values:       []u32,
	at:           [3]int, // of heights, cover and marks among the values
	started:      time.Tick,
	ok, done:     bool,
}

Windows :: struct {
	source:  ^landscape.Source, // owned by the caller
	levels:  [WINDOW_LEVELS]Window,
	first:   int, // word at which the squares begin
	words:   int, // of one
	frame:   u64,
	job:     ^Window_Job,
	last:    [2]f64, // where the eye was
	when_:   time.Tick,
	speed:   [2]f64, // metres per second
	filled:  int, // squares so far
	longest: f64, // milliseconds one took
	failed:  bool, // the file cannot be read
}

@(private)
window_words :: proc() -> (heights, half, all: int) {
	heights, _ = planet.map_words(WINDOW_SIZE, WINDOW_SIZE, 32)
	half, _ = planet.map_words(WINDOW_SIZE / 2, WINDOW_SIZE / 2, 8)
	return heights, half, heights + 2 * half
}

// How many levels are of use: a square must be smaller than the land.
@(private)
window_levels :: proc(source: ^landscape.Source) -> int {
	return min(source.levels, WINDOW_LEVELS)
}

// The map of a square. All lie in the plane of the coarse map, or samples would not lie over each other.
@(private)
window_map :: proc(s: ^Shown_Landscape, level: int, low: [2]int, offset: int) -> (m: planet.Height_Map) {
	w := s.windows
	coarse := s.maps.list[s.number]
	spacing := landscape.level_spacing(w.source, level)
	half := spacing * WINDOW_SIZE / 2
	middle := (linalg.to_f64(low) + WINDOW_SIZE / 2 - 0.5) * spacing + s.ground.spacing / 2 - f64(coarse.east.w)
	center := linalg.to_f64(coarse.origin.xyz) + (linalg.to_f64(coarse.east.xyz) * middle.x + linalg.to_f64(coarse.south.xyz) * middle.y) * planet.UNITS
	heights, words, _ := window_words()
	_, mips := planet.map_words(WINDOW_SIZE, WINDOW_SIZE, 32)
	m = coarse
	for k in 0 ..< 3 do m.origin[k] = i32(math.round(center[k]))
	m.origin.w = i32(offset)
	m.east.w, m.south.w = f32(half), f32(half)
	m.scale = {0, 1, f32(1 / spacing), f32(half * WINDOW_FADE)}
	m.pixels = {WINDOW_SIZE, WINDOW_SIZE, i32(mips), 32}
	m.detail.y = f32(math.round(22 - math.log2(spacing)))
	m.cover = {i32(offset + heights), i32(offset + heights + words), 0, 0}
	return
}

@(private)
fill_window :: proc(j: ^Window_Job) {
	j.ok = landscape.fill_square(j.source, j.level, j.low, WINDOW_SIZE, j.heights, j.cover, j.marks)
	planet.build_mips(j.values, j.at.x, WINDOW_SIZE, WINDOW_SIZE, 32)
	planet.build_mips(j.values, j.at.y, WINDOW_SIZE / 2, WINDOW_SIZE / 2, 8)
	planet.build_mips(j.values, j.at.z, WINDOW_SIZE / 2, WINDOW_SIZE / 2, planet.MARKS)
	sync.atomic_store(&j.done, true)
}

// Where the square of a level should begin, and whether it can be anywhere at all.
@(private)
window_place :: proc(s: ^Shown_Landscape, level: int, eye: [2]f64) -> (low: [2]int, there: bool) {
	w := s.windows
	n := landscape.level_size(w.source, level)
	// Near its borders the land fades into what is around it, and there squares would cover that.
	margin := int(math.ceil(f64(s.maps.list[s.number].scale.w) / landscape.level_spacing(w.source, level)))
	margin = (margin + WINDOW_STEP - 1) / WINDOW_STEP * WINDOW_STEP
	if n - 2 * margin < WINDOW_SIZE do return
	at := eye / landscape.level_spacing(w.source, level) - WINDOW_SIZE / 2
	for k in 0 ..< 2 do low[k] = clamp(int(math.round(at[k] / WINDOW_STEP)) * WINDOW_STEP, margin, (n - margin - WINDOW_SIZE) / WINDOW_STEP * WINDOW_STEP)
	// Far away from the square, there is nothing to see of it.
	span := landscape.level_spacing(w.source, level) * WINDOW_SIZE
	middle := (linalg.to_f64(low) + WINDOW_SIZE / 2) * landscape.level_spacing(w.source, level)
	return low, max(abs(eye.x - middle.x), abs(eye.y - middle.y)) < span
}

// Call once per frame, before `render`.
@(private)
update_windows :: proc(r: ^Renderer, s: ^Shown_Landscape, position: [3]f64) {
	w := s.windows
	if w == nil do return
	profile.zone("landscape windows")
	w.frame += 1
	eye := landscape_place(s, position)
	dt := time.duration_seconds(time.tick_lap_time(&w.when_))
	moved := eye - w.last
	w.last = eye
	// More than that is a jump, which nobody can foresee.
	if dt > 0 && linalg.length(moved) < 2000 do w.speed = math.lerp(w.speed, moved / max(dt, 1e-3), clamp(dt * 4, 0, 1))
	else do w.speed = {}
	if j := w.job; j != nil && sync.atomic_load(&j.done) do show_window(r, s)
	if w.job != nil || w.failed do return
	// The coarsest one that is missing comes first, as it helps the most; then the one that is farthest from its place.
	best, urgent := 0, 0.0
	for level in 1 ..= window_levels(w.source) {
		v := &w.levels[level - 1]
		if v.free_at > w.frame do continue
		low, there := window_place(s, level, eye)
		if !there do continue
		need: f64
		if !v.known do need = 100 - f64(level)
		else {
			off := linalg.length(linalg.to_f64(low - v.low)) / WINDOW_SIZE
			if off > 0.75 do need = 50 - f64(level) // the eye has jumped
			else if v.stale do need = 10 - f64(level)
			// Filled for where the eye will be when it is ready.
			else if off > 0.1 do need = off
		}
		if need > urgent do best, urgent = level, need
	}
	if best == 0 do return
	ahead := linalg.clamp(w.speed * 0.5, [2]f64{-1, -1} * landscape.level_spacing(w.source, best) * 128, [2]f64{1, 1} * landscape.level_spacing(w.source, best) * 128)
	low, there := window_place(s, best, eye + ahead)
	if !there do return
	v := &w.levels[best - 1]
	v.stale = false
	values := map_values(s.maps)
	heights, half, _ := window_words()
	at := w.first + ((best - 1) * 2 + 1 - v.slot) * w.words
	j := new(Window_Job)
	j.source, j.level, j.low, j.values, j.started = w.source, best, low, values, time.tick_now()
	j.at = {at, at + heights, at + heights + half}
	j.heights = ([^]f32)(&values[j.at.x])[:WINDOW_SIZE * WINDOW_SIZE]
	j.cover = ([^][4]u8)(&values[j.at.y])[:WINDOW_SIZE * WINDOW_SIZE / 4]
	j.marks = ([^][4]u8)(&values[j.at.z])[:WINDOW_SIZE * WINDOW_SIZE / 4]
	w.job = j
	j.worker = thread.create_and_start_with_poly_data(j, fill_window, context)
}

@(private)
free_window_job :: proc(w: ^Windows) {
	if w.job == nil do return
	thread.join(w.job.worker)
	thread.destroy(w.job.worker)
	free(w.job)
	w.job = nil
}

// Puts a square that is ready in the place of the old one, and has the ground made again where that makes a difference.
@(private)
show_window :: proc(r: ^Renderer, s: ^Shown_Landscape) {
	w := s.windows
	j := w.job
	defer free_window_job(w)
	if !j.ok {
		w.failed = true // the coarse land stays
		return
	}
	v := &w.levels[j.level - 1]
	entry := &s.maps.list[s.number + j.level]
	before, known, again := entry^, v.known, v.low == j.low
	entry^ = window_map(s, j.level, j.low, j.at.x)
	v.low, v.known, v.slot = j.low, true, 1 - v.slot
	v.free_at = w.frame + gpu.FRAMES_IN_FLIGHT + 1
	w.filled += 1
	w.longest = max(w.longest, time.duration_milliseconds(time.tick_since(j.started)))
	// Tiles so coarse that they never look at these samples stay, and so do those that lie in both squares, where nothing fades.
	Change :: struct {
		s:             ^Shown_Landscape,
		before, after: planet.Height_Map,
		both:          bool,
	}
	c := Change{s, before, entry^, known && !again}
	reach := f64(entry.east.w) * 1.4143
	at := proc(m: ^planet.Height_Map) -> [3]f64 { return linalg.normalize(linalg.to_f64(m.origin.xyz)) }
	finest := landscape.level_spacing(w.source, j.level)
	differs :: proc(data: rawptr, dir: [3]f64, half_diag: f64) -> bool {
		c := (^Change)(data)
		inside :: proc(m: ^planet.Height_Map, dir: [3]f64, half_diag: f64) -> (all, some: bool) {
			d := dir * EARTH_RADIUS - linalg.to_f64(m.origin.xyz) / planet.UNITS
			far := max(abs(linalg.dot(d, linalg.to_f64(m.east.xyz))), abs(linalg.dot(d, linalg.to_f64(m.south.xyz))))
			return far + half_diag < f64(m.east.w - m.scale.w), far - half_diag < f64(m.east.w)
		}
		all_after, some_after := inside(&c.after, dir, half_diag)
		if !c.both do return some_after
		all_before, some_before := inside(&c.before, dir, half_diag)
		return (some_before || some_after) && !(all_before && all_after)
	}
	planet.refresh(&r.terrain.planet, at(&c.after), reach, &c, differs, finest * 2, calm = true)
	if c.both do planet.refresh(&r.terrain.planet, at(&c.before), reach, &c, differs, finest * 2, calm = true)
	if r.settings.scatter {
		scatter_refresh(&r.scatter, &r.terrain, at(&c.after), reach, &c, differs)
		if c.both do scatter_refresh(&r.scatter, &r.terrain, at(&c.before), reach, &c, differs)
	}
}

// Waits until all squares around a place are there, such as before a picture.
finish_windows :: proc(r: ^Renderer, s: ^Shown_Landscape, position: [3]f64) {
	w := s.windows
	if w == nil do return
	for _ in 0 ..< 64 {
		w.frame += gpu.FRAMES_IN_FLIGHT + 1
		update_windows(r, s, position)
		if w.job == nil do return
		thread.join(w.job.worker)
	}
}
