package profile

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// Writes every recorded frame, then the kept hitches, as a Chrome trace. Open it
// at ui.perfetto.dev or chrome://tracing.
write_trace :: proc(path: string) -> bool {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	base := max(i64)
	for &f in state.frames do if f.index != 0 do base = min(base, f.begin)
	for &h in state.hitches[:min(state.hitch_count, MAX_HITCHES)] do base = min(base, h.frame.begin)

	fmt.sbprint(&b, `{"displayTimeUnit":"ms","traceEvents":[`)
	lanes := [?]string{"CPU", "GPU compute", "GPU vertex", "GPU fragment", "GPU frame"}
	for lane, i in lanes {
		fmt.sbprintf(&b, `{{"ph":"M","pid":1,"tid":%d,"name":"thread_name","args":{{"name":"%s"}}}},`, i, lane)
		fmt.sbprintf(&b, `{{"ph":"M","pid":2,"tid":%d,"name":"thread_name","args":{{"name":"%s"}}}},`, i, lane)
	}
	fmt.sbprint(&b, `{"ph":"M","pid":1,"name":"process_name","args":{"name":"Frames"}},`)
	fmt.sbprint(&b, `{"ph":"M","pid":2,"name":"process_name","args":{"name":"Hitches"}}`)

	event :: proc(b: ^strings.Builder, pid, lane: int, name: string, begin, end, base: i64, frame: u64) {
		if end <= begin do return
		fmt.sbprintf(b, `,{{"ph":"X","pid":%d,"tid":%d,"name":"%s","ts":%.3f,"dur":%.3f,"args":{{"frame":%d}}}}`,
			pid, lane, name, f64(begin - base) / 1e3, f64(end - begin) / 1e3, frame)
	}
	frame :: proc(b: ^strings.Builder, f: ^Frame, pid: int, base: i64) {
		if f.index == 0 || f.end == 0 do return
		event(b, pid, 0, "frame", f.begin, f.end, base, f.index)
		for z in f.zones[:f.zone_count] do event(b, pid, 0, z.name, z.begin, z.end, base, f.index)
		if f.gpu_ready do event(b, pid, 4, "GPU frame", f.gpu_begin, f.gpu_end, base, f.index)
		for s in f.spans[:f.span_count] do event(b, pid, 1 + int(s.stage), s.name, s.begin, s.end, base, f.index)
		for c in f.counters[:f.counter_count] {
			fmt.sbprintf(b, `,{{"ph":"C","pid":%d,"name":"%s","ts":%.3f,"args":{{"value":%f}}}}`, pid, c.name, f64(f.begin - base) / 1e3, c.value)
		}
	}
	first := state.index >= u64(len(state.frames)) ? state.index - u64(len(state.frames)) + 1 : 1
	for i in first ..= state.index {
		if len(state.frames) > 0 && state.frames[i % u64(len(state.frames))].index == i do frame(&b, &state.frames[i % u64(len(state.frames))], 1, base)
	}
	for &h in state.hitches[:min(state.hitch_count, MAX_HITCHES)] do frame(&b, &h.frame, 2, base)
	fmt.sbprint(&b, `]}`)
	return os.write_entire_file(path, b.buf[:]) == nil
}

// A summary small enough to keep in the repository and compare against later.
Report_Row :: struct {
	name:        string,
	median, p95: f64,
	worst:       f64,
}

Report :: struct {
	frames:  int,
	rows:    []Report_Row, // milliseconds
	counts:  []Report_Row, // counters
}

make_report :: proc(allocator := context.temp_allocator) -> (r: Report) {
	for &f in state.frames do r.frames += int(f.index != 0 && f.gpu_ready)
	rows := make([dynamic]Report_Row, allocator)
	total :: proc(rows: ^[dynamic]Report_Row, name: string, measure: proc(f: ^Frame) -> f64) {
		median, p95, worst := frame_percentiles(measure)
		append(rows, Report_Row{name, median, p95, worst})
	}
	total(&rows, "GPU frame", gpu_ms)
	total(&rows, "GPU gaps", gpu_gap_ms)
	total(&rows, "CPU frame", cpu_ms)
	for row in summarize() {
		append(&rows, Report_Row{fmt.aprintf("%v %s", row.key.source, row.key.name, allocator = allocator), row.median, row.p95, row.max})
	}
	r.rows = rows[:]

	counts := make([dynamic]Report_Row, allocator)
	values := make(map[string][dynamic]f64, context.temp_allocator)
	for &f in state.frames {
		if f.index == 0 || !f.gpu_ready do continue
		for c in f.counters[:f.counter_count] {
			if c.name not_in values do values[c.name] = make([dynamic]f64, context.temp_allocator)
			append(&values[c.name], c.value)
		}
	}
	for name, &v in values {
		median, p95, worst := percentiles(v[:])
		append(&counts, Report_Row{name, median, p95, worst})
	}
	r.counts = counts[:]
	return
}

print_report :: proc(r: Report) {
	fmt.printfln("%-34s %9s %9s %9s", "", "median", "95%", "worst")
	for row in r.rows do fmt.printfln("%-34s %6.2f ms %6.2f ms %6.2f ms", row.name, row.median, row.p95, row.worst)
	for row in r.counts do fmt.printfln("%-34s %9.0f %9.0f %9.0f", row.name, row.median, row.p95, row.worst)
	for i in 0 ..< min(state.hitch_count, MAX_HITCHES) {
		h := &state.hitches[i]
		fmt.printfln("hitch in frame %d: %s", h.frame.index, h.cause)
	}
}

write_report :: proc(path: string, r: Report) -> bool {
	data, err := json.marshal(r, {pretty = true}, context.temp_allocator)
	return err == nil && os.write_entire_file(path, data) == nil
}

// Prints how `r` differs from an earlier report. Returns false when the frame
// got slower by more than 10% and 0.2 ms, or the file cannot be read.
compare_report :: proc(path: string, r: Report) -> bool {
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	old: Report
	if read_err != nil || json.unmarshal(data, &old, allocator = context.temp_allocator) != nil {
		fmt.eprintln("cannot read report", path)
		return false
	}
	before := make(map[string]f64, context.temp_allocator)
	for row in old.rows do before[row.name] = row.median
	ok := true
	fmt.printfln("%-34s %9s %9s %9s", "median", "before", "now", "change")
	for row in r.rows {
		was, found := before[row.name]
		change := row.median - was
		slower := change > 0.2 && change > was * 0.1
		if slower && (row.name == "GPU frame" || row.name == "CPU frame") do ok = false
		note := !found ? "  new" : slower ? "  SLOWER" : change < -0.2 && -change > was * 0.1 ? "  faster" : ""
		fmt.printfln("%-34s %6.2f ms %6.2f ms %+6.2f ms%s", row.name, was, row.median, change, note)
		delete_key(&before, row.name)
	}
	for name, was in before do fmt.printfln("%-34s %6.2f ms %9s", name, was, "gone")
	return ok
}
