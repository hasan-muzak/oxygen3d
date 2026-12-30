// Records what every frame did: CPU zones, GPU work, counters and hitches.
//
// Depends on nothing else in the engine, so every package can report to it.
// Build with -define:PROFILE=false to compile it out.
package profile

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"

ENABLED :: #config(PROFILE, true)

HISTORY      :: 240 // frames kept
MAX_ZONES    :: 96
MAX_SPANS    :: 96
MAX_COUNTERS :: 32
MAX_HITCHES  :: 8

// Times are nanoseconds on the CPU's monotonic clock, GPU work included.
Zone :: struct {
	name:       string,
	begin, end: i64,
	depth:      i32,
}

Stage :: enum {
	Compute,
	Vertex,
	Fragment,
}

Span :: struct {
	name:       string,
	stage:      Stage,
	begin, end: i64,
}

Unit :: enum {
	Count,
	Bytes,
}

Counter :: struct {
	name:  string,
	value: f64,
	unit:  Unit,
}

Frame :: struct {
	index:              u64, // 0 is an unused slot
	begin, end:         i64, // end is 0 while the frame is being recorded
	gpu_begin, gpu_end: i64,
	gpu_start:          i64,  // when the GPU was done with the frame before
	gpu_ready:          bool, // GPU results arrive a few frames later
	waited:             i64,  // CPU time spent waiting for the GPU or display
	zones:              [MAX_ZONES]Zone,
	zone_count:         int,
	spans:              [MAX_SPANS]Span,
	span_count:         int,
	counters:           [MAX_COUNTERS]Counter,
	counter_count:      int,
}

Hitch :: struct {
	frame: Frame,
	cause: string,
}

state: struct {
	frames:      []Frame,
	index:       u64, // of the frame being recorded
	depth:       i32,
	paused:      bool,
	resume_next: bool,
	budget_ms:   f64,
	budgets:     map[string]f64,
	hitches:     [MAX_HITCHES]Hitch,
	hitch_count: int, // total seen; the array keeps the latest
	warmup:      int, // frames to skip hitch checks for
	last_gpu_end: i64,
}

// `history` is the number of frames kept; the overlay shows the last HISTORY.
init :: proc(budget_ms: f64 = 1000.0 / 60.0, history := HISTORY) {
	when ENABLED {
		state.frames = make([]Frame, history)
		state.budget_ms = budget_ms
		state.warmup = 60
	}
}

now :: #force_inline proc() -> i64 {
	return time.tick_now()._nsec
}

// The most time a zone or pass should take; the overlay marks it when it takes more.
set_budget :: proc(name: string, ms: f64) {
	when ENABLED do state.budgets[name] = ms
}

@(private)
recording :: #force_inline proc "contextless" () -> ^Frame {
	if state.paused || state.index == 0 || len(state.frames) == 0 do return nil
	return &state.frames[state.index % u64(len(state.frames))]
}

// Call once per frame, first thing. Closes the previous frame.
begin_frame :: proc() {
	when ENABLED {
		if len(state.frames) == 0 do return
		t := now()
		if f := recording(); f != nil do f.end = t
		if state.resume_next {
			state.paused = false
			state.resume_next = false
		}
		if state.paused do return
		state.index += 1
		f := &state.frames[state.index % u64(len(state.frames))]
		f.index, f.begin, f.end = state.index, t, 0
		f.gpu_begin, f.gpu_end, f.gpu_ready, f.waited = 0, 0, false, 0
		f.zone_count, f.span_count, f.counter_count = 0, 0, 0
		state.depth = 0
	}
}

// Freezes the history so one frame can be studied while the program runs on.
toggle_pause :: proc() {
	if state.paused {
		state.resume_next = true
	} else {
		if f := recording(); f != nil do f.end = now()
		state.paused = true
	}
}

Zone_Handle :: struct {
	frame: ^Frame,
	index: int,
	wait:  bool,
}

// Times the enclosing scope, or up to end_zone. Set `wait` for time spent blocked, not working.
// Main thread only for now.
@(deferred_out = zone_end)
zone :: proc(name: string, wait := false) -> Zone_Handle {
	when ENABLED {
		f := recording()
		if f == nil || f.zone_count >= MAX_ZONES do return {}
		i := f.zone_count
		f.zone_count += 1
		f.zones[i] = {name = name, begin = now(), depth = state.depth}
		state.depth += 1
		return {f, i, wait}
	} else {
		return {}
	}
}

@(private)
zone_end :: proc(h: Zone_Handle) {
	end_zone(h)
}

// Ends a zone before its scope does; ending it twice is harmless.
end_zone :: proc(h: Zone_Handle) {
	when ENABLED {
		if h.frame == nil do return
		z := &h.frame.zones[h.index]
		if z.end != 0 do return
		z.end = now()
		if h.wait do h.frame.waited += z.end - z.begin
		state.depth -= 1
	}
}

counter :: proc(name: string, value: f64, unit := Unit.Count) {
	when ENABLED {
		f := recording()
		if f == nil do return
		for &c in f.counters[:f.counter_count] {
			if c.name == name {
				c.value += value
				return
			}
		}
		if f.counter_count >= MAX_COUNTERS do return
		f.counters[f.counter_count] = {name, value, unit}
		f.counter_count += 1
	}
}

current_index :: proc() -> u64 {
	return state.paused ? 0 : state.index
}

// Delivered by the GPU layer once a frame has finished on the GPU.
gpu_results :: proc(index: u64, begin, end: i64, spans: []Span) {
	when ENABLED {
		previous := state.last_gpu_end
		state.last_gpu_end = end
		if index == 0 || len(state.frames) == 0 do return
		f := &state.frames[index % u64(len(state.frames))]
		if f.index != index do return
		f.gpu_start = clamp(previous, begin, end)
		f.gpu_begin, f.gpu_end, f.gpu_ready = begin, end, true
		f.span_count = min(len(spans), MAX_SPANS)
		copy(f.spans[:], spans[:f.span_count])
		check_hitch(f)
	}
}

// Work done on the CPU, without waiting.
cpu_ms :: proc(f: ^Frame) -> f64 {
	return f.end == 0 ? 0 : f64(max(0, f.end - f.begin - f.waited)) / 1e6
}

// Time the frame added to the GPU's work. The GPU starts on a frame's vertices
// while it still shades the frame before, so begin to end would count that twice.
gpu_ms :: proc(f: ^Frame) -> f64 {
	return f64(f.gpu_end - f.gpu_start) / 1e6
}

// Time from the start of this frame to the start of the next.
wall_ms :: proc(f: ^Frame) -> f64 {
	return f.end == 0 ? 0 : f64(f.end - f.begin) / 1e6
}

// GPU time not covered by any span: a sign of stalls between passes.
gpu_gap_ms :: proc(f: ^Frame) -> f64 {
	spans := slice.clone(f.spans[:f.span_count], context.temp_allocator)
	slice.sort_by(spans, proc(a, b: Span) -> bool { return a.begin < b.begin })
	covered, reached := i64(0), f.gpu_start
	for s in spans {
		if s.end > reached {
			covered += s.end - max(s.begin, reached)
			reached = s.end
		}
	}
	return max(0, f64(f.gpu_end - f.gpu_start - covered) / 1e6)
}

// ---------------------------------------------------------------- statistics

Source :: enum {
	CPU,
	GPU,
}

Key :: struct {
	source: Source,
	name:   string,
}

Row :: struct {
	key:                      Key,
	latest, median, p95, max: f64, // ms
	frames:                   int, // frames it appeared in
}

// Time per name in one frame. A CPU zone counts only its own time, not its children's.
frame_times :: proc(f: ^Frame, allocator := context.temp_allocator) -> map[Key]f64 {
	times := make(map[Key]f64, allocator)
	for z, i in f.zones[:f.zone_count] {
		if z.end == 0 do continue
		own := z.end - z.begin
		for child in f.zones[i + 1:f.zone_count] {
			if child.depth <= z.depth do break
			if child.depth == z.depth + 1 do own -= child.end - child.begin
		}
		times[{.CPU, z.name}] += f64(own) / 1e6
	}
	for s in f.spans[:f.span_count] do times[{.GPU, s.name}] += f64(s.end - s.begin) / 1e6
	return times
}

// Statistics over the recorded frames, slowest first. Work that does not run
// every frame counts as 0 in the frames without it.
summarize :: proc(allocator := context.temp_allocator) -> []Row {
	samples := make(map[Key][dynamic]f64, context.temp_allocator)
	total := 0
	latest: u64
	latest_times: map[Key]f64
	for &f in state.frames {
		if f.index == 0 || f.end == 0 || !f.gpu_ready do continue
		total += 1
		times := frame_times(&f)
		for key, ms in times {
			if key not_in samples do samples[key] = make([dynamic]f64, context.temp_allocator)
			append(&samples[key], ms)
		}
		if f.index > latest do latest, latest_times = f.index, times
	}
	rows := make([dynamic]Row, allocator)
	for key, &values in samples {
		row := Row{key = key, frames = len(values), latest = latest_times[key]}
		for len(values) < total do append(&values, 0)
		row.median, row.p95, row.max = percentiles(values[:])
		append(&rows, row)
	}
	slice.sort_by(rows[:], proc(a, b: Row) -> bool {
		return a.p95 != b.p95 ? a.p95 > b.p95 : a.key.name < b.key.name
	})
	return rows[:]
}

// Sorts `values`.
percentiles :: proc(values: []f64) -> (median, p95, highest: f64) {
	if len(values) == 0 do return
	slice.sort(values)
	return values[len(values) / 2], values[len(values) * 95 / 100], values[len(values) - 1]
}

frame_percentiles :: proc(measure: proc(f: ^Frame) -> f64) -> (median, p95, highest: f64) {
	values := make([dynamic]f64, context.temp_allocator)
	for &f in state.frames {
		if f.index != 0 && f.end != 0 && f.gpu_ready do append(&values, measure(&f))
	}
	return percentiles(values[:])
}

// ---------------------------------------------------------------- hitches

// Keeps a copy of a frame that cost far more than usual, and names what grew most.
@(private)
check_hitch :: proc(f: ^Frame) {
	if state.warmup > 0 {
		state.warmup -= 1
		return
	}
	cost := max(cpu_ms(f), gpu_ms(f))
	if cost < state.budget_ms do return
	median, _, _ := frame_percentiles(proc(f: ^Frame) -> f64 { return max(cpu_ms(f), gpu_ms(f)) })
	if cost < median * 1.5 do return

	times := frame_times(f)
	worst: Key
	growth := 0.0
	for row in summarize() {
		if g := times[row.key] - row.median; g > growth do worst, growth = row.key, g
	}
	h := &state.hitches[state.hitch_count % MAX_HITCHES]
	delete(h.cause)
	h.frame = f^
	h.cause = growth > 0 ? fmt.aprintf("%.1f ms, mostly %v '%s' +%.1f ms", cost, worst.source, worst.name, growth) : strings.clone("unknown")
	state.hitch_count += 1
}

// Forget what happened so far, for example after loading or changing settings.
reset :: proc(warmup := 10) {
	for &f in state.frames do f.index = 0
	state.warmup = warmup
}
