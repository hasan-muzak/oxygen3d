// Tools on screen: the profiler with its frame graph, timeline, tables and feature
// switches, and the settings of the outdoors.
package overlay

import "../gpu"
import "../profile"
import "../render"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:strings"
import mu "vendor:microui"

MAX_RECTS :: 16384

@(private)
Rect :: struct {
	area, uv, color, more: [4]f32, // more: x a kind, y its width or layer; see shaders/overlay.slang
}

// A feature the user can switch while the program runs.
Switch :: struct {
	label: string,
	value: ^bool,
}

Overlay :: struct {
	ui:       mu.Context,
	pipeline: gpu.Render_Pipeline,
	atlas:    gpu.Texture,
	blank:    gpu.Texture, // stands for pictures of nodes as long as there are none
	rects:    [dynamic]Rect,
	scale:    f32, // pixels per interface unit
	visible:  bool,
	selected: u64, // frame shown in the timeline; 0 follows the newest
	hitch:    int, // hitch shown instead, plus one; 0 is none
	message:  string,
	outdoors: Outdoors_Panel,
	picture:  Picture_Panel,
	editor:   Material_Editor,
	land:     Landscape_Panel,
	items:    [dynamic]Item, // what the interface has no commands for

	// Tables are refreshed a few times per second so they can be read.
	rows:     []profile.Row,
	totals:   [3][3]f64, // GPU, CPU, frame: median, 95%, max
	refresh:  i64,
	arena:    mem.Dynamic_Arena,
}

Action :: enum {
	None,
	Switches_Changed,
	Save_Trace,
}

@(private)
PALETTE := [?]mu.Color {
	{86, 156, 214, 255}, {78, 201, 176, 255}, {220, 170, 90, 255}, {197, 134, 192, 255},
	{156, 190, 110, 255}, {214, 120, 100, 255}, {110, 140, 230, 255}, {200, 200, 110, 255},
}

init :: proc(o: ^Overlay, scale: f32) -> bool {
	o.scale = scale
	mu.init(&o.ui)
	o.ui.text_width = mu.default_atlas_text_width
	o.ui.text_height = mu.default_atlas_text_height
	o.ui.style.colors[.WINDOW_BG] = {24, 26, 30, 235}
	mem.dynamic_arena_init(&o.arena)
	o.atlas = gpu.create_texture({
		label = "overlay font", width = mu.DEFAULT_ATLAS_WIDTH, height = mu.DEFAULT_ATLAS_HEIGHT,
		format = .R8, usage = {.Sampled}, cpu_read = true,
	})
	o.blank = gpu.create_texture({label = "overlay font", width = 1, height = 1, layers = 1, format = .BGRA8, usage = {.Sampled}})
	gpu.write_texture(o.atlas, mu.default_atlas_alpha[:], 1)
	o.pipeline = gpu.create_render_pipeline({
		shader = "overlay", vertex = "vertex_main", fragment = "fragment_main", color = .BGRA8, blend = .Alpha,
	}) or_return
	return true
}

destroy :: proc(o: ^Overlay) {
	destroy_editor(&o.editor)
	destroy_landscape(&o.land)
	gpu.destroy_texture(&o.atlas)
	gpu.destroy_texture(&o.blank)
	gpu.destroy_render_pipeline(&o.pipeline)
	mem.dynamic_arena_destroy(&o.arena)
}

PROFILER_TITLE :: "Profiler   F1 hide   F2 freeze   F3 save trace"
OUTDOORS_TITLE :: "Outdoors   F5 hide"
PICTURE_TITLE  :: "Picture   F6 hide"
EDITOR_TITLE   :: "Materials   F8 hide"

// Whether any panel is on the screen, so the pointer is needed.
any_panel :: proc(o: ^Overlay) -> bool {
	return o.visible || o.outdoors.visible || o.picture.visible || o.editor.visible || o.land.visible
}

// Whether a panel lies under a place, which then gets the mouse instead of the game. Asks for the areas themselves:
// what the interface remembers about the pointer is one frame old, and nothing before the pointer has moved.
wants_mouse :: proc(o: ^Overlay, x, y: i32) -> bool {
	if o.ui.frame == 0 do return false // nothing has been drawn, and the interface cannot be asked yet
	if o.ui.focus_id != 0 && any_panel(o) do return true
	panels := [?]struct {
		visible: bool,
		title:   string,
	}{{o.visible, PROFILER_TITLE}, {o.outdoors.visible, OUTDOORS_TITLE}, {o.picture.visible, PICTURE_TITLE}, {o.editor.visible, EDITOR_TITLE}, {o.land.visible, LANDSCAPE_TITLE}}
	for p in panels {
		if !p.visible do continue
		c := mu.get_container(&o.ui, p.title)
		if c != nil && c.open && x >= c.rect.x && y >= c.rect.y && x < c.rect.x + c.rect.w && y < c.rect.y + c.rect.h do return true
	}
	return false
}

// A press of the left button. False when it belongs to the game.
mouse_down :: proc(o: ^Overlay, x, y: i32) -> bool {
	if !wants_mouse(o, x, y) do return false
	mu.input_mouse_move(&o.ui, x, y)
	mu.input_mouse_down(&o.ui, x, y, .LEFT)
	return true
}

@(private)
color_of :: proc(name: string) -> mu.Color {
	h: u32 = 2166136261
	for c in transmute([]u8)name do h = (h ~ u32(c)) * 16777619
	return PALETTE[(h >> 8) % len(PALETTE)]
}

@(private)
RED :: mu.Color{235, 80, 70, 255}
@(private)
DIM :: mu.Color{150, 150, 155, 255}
@(private)
WHITE :: mu.Color{230, 230, 230, 255}

@(private)
ready :: proc(f: ^profile.Frame) -> bool {
	return f.index != 0 && f.end != 0 && f.gpu_ready
}

@(private)
newest :: proc() -> ^profile.Frame {
	best: ^profile.Frame
	for &f in profile.state.frames {
		if ready(&f) && (best == nil || f.index > best.index) do best = &f
	}
	return best
}

@(private)
shown_frame :: proc(o: ^Overlay) -> ^profile.Frame {
	if o.hitch > 0 && o.hitch <= min(profile.state.hitch_count, profile.MAX_HITCHES) {
		return &profile.state.hitches[o.hitch - 1].frame
	}
	if o.selected != 0 && len(profile.state.frames) > 0 {
		f := &profile.state.frames[o.selected % profile.HISTORY]
		if f.index == o.selected && ready(f) do return f
	}
	return newest()
}

@(private)
refresh_tables :: proc(o: ^Overlay) {
	t := profile.now()
	if t - o.refresh < 250_000_000 && len(o.rows) > 0 do return
	o.refresh = t
	mem.dynamic_arena_free_all(&o.arena)
	o.rows = profile.summarize(mem.dynamic_arena_allocator(&o.arena))
	o.totals[0].x, o.totals[0].y, o.totals[0].z = profile.frame_percentiles(profile.gpu_ms)
	o.totals[1].x, o.totals[1].y, o.totals[1].z = profile.frame_percentiles(profile.cpu_ms)
	o.totals[2].x, o.totals[2].y, o.totals[2].z = profile.frame_percentiles(profile.wall_ms)
}

@(private)
bytes_text :: proc(bytes: f64) -> string {
	if bytes >= 1e6 do return fmt.tprintf("%.1f MB", bytes / 1e6)
	return fmt.tprintf("%.1f KB", bytes / 1e3)
}

@(private)
line :: proc(ui: ^mu.Context, color: mu.Color, cells: ..string) {
	old := ui.style.colors[.TEXT]
	ui.style.colors[.TEXT] = color
	for cell in cells do mu.label(ui, cell)
	ui.style.colors[.TEXT] = old
}

// One bar per frame: GPU in blue, CPU work in orange, over budget in red.
@(private)
graph :: proc(o: ^Overlay) {
	ui := &o.ui
	mu.layout_row(ui, {-1}, 64)
	r := mu.layout_next(ui)
	mu.draw_rect(ui, r, {14, 15, 18, 255})
	budget := profile.state.budget_ms
	top := max(budget * 1.25, min(o.totals[0].z, budget * 4), min(o.totals[1].z, budget * 4))
	width := f32(r.w) / profile.HISTORY
	first := profile.state.index >= profile.HISTORY ? profile.state.index - profile.HISTORY + 1 : 1
	for k in 0 ..< u64(profile.HISTORY) {
		f := &profile.state.frames[(first + k) % profile.HISTORY]
		if f.index != first + k || !ready(f) do continue
		x := r.x + i32(f32(k) * width)
		w := max(1, r.x + i32(f32(k + 1) * width) - x)
		bar :: proc(ms, top: f64, r: mu.Rect) -> i32 {
			return clamp(i32(ms / top * f64(r.h)), 1, r.h)
		}
		g, c := bar(profile.gpu_ms(f), top, r), bar(profile.cpu_ms(f), top, r)
		over := max(profile.gpu_ms(f), profile.cpu_ms(f)) > budget
		mu.draw_rect(ui, {x, r.y + r.h - g, w, g}, over ? RED : mu.Color{70, 120, 190, 255})
		mu.draw_rect(ui, {x, r.y + r.h - c, w, c}, {225, 160, 70, 255})
		cell := mu.Rect{x, r.y, w, r.h}
		if f.index == o.selected do mu.draw_rect(ui, cell, {255, 255, 255, 90})
		if mu.mouse_over(ui, cell) {
			mu.draw_rect(ui, cell, {255, 255, 255, 60})
			if .LEFT in ui.mouse_pressed_bits {
				o.selected, o.hitch = f.index, 0
				if !profile.state.paused do profile.toggle_pause()
			}
		}
	}
	y := r.y + r.h - i32(budget / top * f64(r.h))
	mu.draw_rect(ui, {r.x, y, r.w, 1}, {255, 255, 255, 110})
	mu.draw_text(ui, ui.style.font, fmt.tprintf("budget %.1f ms", budget), {r.x + 4, y + 1}, DIM)
}

// What ran when, on the CPU and on each GPU stage. Hover for exact times.
@(private)
timeline :: proc(o: ^Overlay, f: ^profile.Frame) {
	ui := &o.ui
	LANE :: 15
	depth: i32
	for z in f.zones[:f.zone_count] do depth = max(depth, z.depth)
	lanes := depth + 1 + 3
	mu.layout_row(ui, {-1}, lanes * LANE + 14)
	r := mu.layout_next(ui)
	mu.draw_rect(ui, r, {14, 15, 18, 255})
	names := [3]string{"GPU compute", "GPU vertex", "GPU fragment"}

	begin, end := f.begin, max(f.gpu_end, f.end)
	range := f64(max(1, end - begin))
	hover_name: string
	hover_ms: f64

	for i in 0 ..< i32(3) {
		y := r.y + (depth + 1 + i) * LANE + 4
		mu.draw_rect(ui, {r.x, y - 1, r.w, 1}, {45, 48, 54, 255})
		mu.draw_text(ui, ui.style.font, names[i], {r.x + r.w - 76, y}, {80, 84, 92, 255})
	}
	block :: proc(o: ^Overlay, r: mu.Rect, y: i32, name: string, a, b, begin: i64, range: f64, hover_name: ^string, hover_ms: ^f64) {
		ui := &o.ui
		x0 := r.x + i32(f64(a - begin) / range * f64(r.w))
		x1 := r.x + i32(f64(b - begin) / range * f64(r.w))
		box := mu.Rect{x0, y, max(1, x1 - x0), LANE - 2}
		mu.draw_rect(ui, box, color_of(name))
		if box.w > ui.text_width(ui.style.font, name) + 4 {
			mu.draw_text(ui, ui.style.font, name, {x0 + 2, y - 2}, {15, 15, 18, 255})
		}
		if mu.mouse_over(ui, box) do hover_name^, hover_ms^ = name, f64(b - a) / 1e6
	}
	for z in f.zones[:f.zone_count] {
		if z.end == 0 do continue
		block(o, r, r.y + z.depth * LANE + 2, z.name, z.begin, z.end, begin, range, &hover_name, &hover_ms)
	}
	for s in f.spans[:f.span_count] {
		block(o, r, r.y + (depth + 1 + i32(s.stage)) * LANE + 5, s.name, s.begin, s.end, begin, range, &hover_name, &hover_ms)
	}
	text := hover_name != "" ? fmt.tprintf("%s: %.3f ms", hover_name, hover_ms) :
	        fmt.tprintf("frame %d, %.2f ms shown", f.index, range / 1e6)
	mu.draw_text(ui, ui.style.font, text, {r.x + 4, r.y + r.h - 14}, hover_name != "" ? WHITE : DIM)
}

@(private)
panel :: proc(o: ^Overlay, switches: []Switch) -> (action: Action) {
	ui := &o.ui
	if !mu.begin_window(ui, PROFILER_TITLE, {10, 10, 600, 640}, {.NO_CLOSE}) do return
	defer mu.end_window(ui)
	refresh_tables(o)
	f := shown_frame(o)
	if f == nil {
		mu.layout_row(ui, {-1})
		mu.label(ui, "waiting for the first frames")
		return
	}

	wall := o.totals[2].x
	mu.layout_row(ui, {150, 140, 140, -1})
	line(ui, WHITE, fmt.tprintf("%.0f FPS (%.2f ms)", wall > 0 ? 1000 / wall : 0, wall),
		fmt.tprintf("GPU %.2f ms", o.totals[0].x), fmt.tprintf("CPU %.2f ms", o.totals[1].x),
		o.totals[0].x > o.totals[1].x ? "limited by the GPU" : "limited by the CPU")
	graph(o)
	timeline(o, f)

	mu.layout_row(ui, {90, 90, 90, -1})
	if .SUBMIT in mu.button(ui, profile.state.paused ? "Resume" : "Freeze") {
		profile.toggle_pause()
		o.selected, o.hitch = 0, 0
	}
	if .SUBMIT in mu.button(ui, "Save trace") do action = .Save_Trace
	if .SUBMIT in mu.button(ui, "Reset") do profile.reset()
	mu.label(ui, o.message)

	if len(switches) > 0 {
		widths := [8]i32{0 ..< 8 = 110}
		mu.layout_row(ui, widths[:min(len(switches), 8)])
		for s in switches {
			if .CHANGE in mu.checkbox(ui, s.label, s.value) do action = .Switches_Changed
		}
	}

	if .ACTIVE in mu.header(ui, "Time per pass and zone (ms)", {.EXPANDED}) {
		mu.layout_row(ui, {210, 80, 80, 80, -1})
		line(ui, DIM, "", "this frame", "median", "95%", "max")
		times := profile.frame_times(f)
		gap := profile.gpu_gap_ms(f)
		for row in o.rows {
			if row.p95 < 0.005 && row.max < 0.05 do continue
			budget, limited := profile.state.budgets[row.key.name]
			over := limited && row.key.source == .GPU && row.median > budget
			line(ui, over ? RED : WHITE,
				fmt.tprintf("%v  %s", row.key.source, row.key.name),
				fmt.tprintf("%.2f", times[row.key]), fmt.tprintf("%.2f", row.median),
				fmt.tprintf("%.2f", row.p95),
				over ? fmt.tprintf("%.2f  budget %.1f", row.max, budget) : fmt.tprintf("%.2f", row.max))
		}
		line(ui, DIM, "GPU  not covered by a pass", fmt.tprintf("%.2f", gap), "", "", "")
	}
	hitches := min(profile.state.hitch_count, profile.MAX_HITCHES)
	if .ACTIVE in mu.header(ui, fmt.tprintf("Hitches: %d", profile.state.hitch_count), hitches > 0 ? {.EXPANDED} : {}) {
		mu.layout_row(ui, {60, -1})
		for i in 0 ..< hitches {
			h := &profile.state.hitches[i]
			if .SUBMIT in mu.button(ui, fmt.tprintf("%d", h.frame.index)) {
				o.hitch = i + 1
				if !profile.state.paused do profile.toggle_pause()
			}
			line(ui, RED, h.cause)
		}
	}
	if .ACTIVE in mu.header(ui, "Counters", {.EXPANDED}) {
		mu.layout_row(ui, {210, -1})
		for c in f.counters[:f.counter_count] {
			line(ui, WHITE, c.name, c.unit == .Bytes ? bytes_text(c.value) : fmt.tprintf("%.0f", c.value))
		}
	}
	total := 0
	for m in gpu.memory() do total += m.bytes
	if .ACTIVE in mu.header(ui, fmt.tprintf("GPU memory: %s", bytes_text(f64(total)))) {
		mu.layout_row(ui, {210, 90, -1})
		for m in gpu.memory() {
			if m.count > 0 do line(ui, WHITE, m.label, bytes_text(f64(m.bytes)), fmt.tprintf("%d", m.count))
		}
	}
	return
}

// Draws over `target`. Mouse and keys go to `o.ui` through microui's input calls.
// The outdoors panel changes the renderer directly, except for the quality.
draw :: proc(o: ^Overlay, r: ^render.Renderer, target: gpu.Texture, switches: []Switch) -> (action: Action) {
	profiler := o.visible && profile.ENABLED
	settings := o.outdoors.visible && r.settings.outdoors
	if !profiler && !settings && !o.picture.visible && !o.editor.visible && !o.land.visible do return
	profile.zone("overlay")
	clear(&o.items)
	mu.begin(&o.ui)
	if profiler do action = panel(o, switches)
	if settings do outdoors_panel(o, &o.outdoors, r)
	if o.picture.visible do picture_panel(o, &o.picture, r)
	if o.editor.visible do material_editor(o, &o.editor, r)
	if o.land.visible do landscape_panel(o, &o.land, r)
	mu.end(&o.ui)

	clear(&o.rects)
	push_ring(o)
	clip := [4]f32{0, 0, 1e6, 1e6}
	command: ^mu.Command
	for variant in mu.next_command_iterator(&o.ui, &command) {
		#partial switch c in variant {
		case ^mu.Command_Clip:
			clip = {f32(c.rect.x), f32(c.rect.y), f32(c.rect.x + c.rect.w), f32(c.rect.y + c.rect.h)}
		case ^mu.Command_Rect:
			push(o, clip, c.rect, mu.default_atlas[mu.DEFAULT_ATLAS_WHITE], c.color, true)
		case ^mu.Command_Icon:
			if int(c.id) >= FIRST_ITEM {
				push_item(o, clip, &o.items[int(c.id) - FIRST_ITEM])
				continue
			}
			src := mu.default_atlas[int(c.id)]
			push(o, clip, {c.rect.x + (c.rect.w - src.w) / 2, c.rect.y + (c.rect.h - src.h) / 2, src.w, src.h}, src, c.color, false)
		case ^mu.Command_Text:
			x := c.pos.x
			for ch in c.str {
				if ch & 0xc0 == 0x80 do continue
				src := mu.default_atlas[mu.DEFAULT_ATLAS_FONT + min(int(ch), 127)]
				push(o, clip, {x, c.pos.y, src.w, src.h}, src, c.color, false)
				x += src.w
			}
		}
	}
	if len(o.rects) == 0 do return
	size := [4]f32{f32(target.desc.width), f32(target.desc.height), 0, 0}
	gpu.begin_render("overlay", target, load = .Keep)
	gpu.draw(o.pipeline, {
		buffers  = {gpu.upload(&size), gpu.upload_slice(o.rects[:])},
		textures = {o.atlas, o.editor.large.native != nil ? o.editor.large : o.atlas, o.editor.small.native != nil ? o.editor.small : o.blank, o.land.picture.native != nil ? o.land.picture : o.atlas},
	}, 6, len(o.rects))
	gpu.end_render()
	return
}

@(private)
push :: proc(o: ^Overlay, clip: [4]f32, r, src: mu.Rect, color: mu.Color, solid: bool) {
	if len(o.rects) >= MAX_RECTS || r.w <= 0 || r.h <= 0 do return
	x0, y0 := max(f32(r.x), clip.x), max(f32(r.y), clip.y)
	x1, y1 := min(f32(r.x + r.w), clip.z), min(f32(r.y + r.h), clip.w)
	if x1 <= x0 || y1 <= y0 do return
	uv: [4]f32
	if solid {
		uv = {f32(src.x) + 1, f32(src.y) + 1, 0, 0}
	} else {
		uv = {f32(src.x) + x0 - f32(r.x), f32(src.y) + y0 - f32(r.y), x1 - x0, y1 - y0}
	}
	s := o.scale
	append(&o.rects, Rect {
		area  = {x0 * s, y0 * s, (x1 - x0) * s, (y1 - y0) * s},
		uv    = uv,
		color = {f32(color.r), f32(color.g), f32(color.b), f32(color.a)} / 255,
	})
}

// Something that the interface has no command for. It goes through it as an icon with a number above all real ones, so it
// is cut off and covered like everything else.
@(private)
Item :: struct {
	kind:  enum u8 { Wire, Text, Large, Small, Map },
	a, b:  [2]f32, // both ends of a wire, or two corners
	width: f32, // of a wire, or the size of a text
	layer: int,
	text:  string,
	color: mu.Color,
}

@(private)
FIRST_ITEM :: 1000

@(private)
add_item :: proc(o: ^Overlay, item: Item) {
	low, high := linalg.min(item.a, item.b), linalg.max(item.a, item.b)
	if item.kind == .Wire {
		// It leaves and arrives level, so it may reach beyond its ends.
		low -= {wire_bow(item.a, item.b), 4}
		high += {wire_bow(item.a, item.b), 4}
	}
	append(&o.items, item)
	mu.draw_icon(&o.ui, mu.Icon(FIRST_ITEM + len(o.items) - 1), {i32(low.x), i32(low.y), i32(high.x - low.x) + 1, i32(high.y - low.y) + 1}, item.color)
}

@(private)
wire_bow :: proc(a, b: [2]f32) -> f32 { return clamp(abs(b.x - a.x) * 0.5, 20, 120) }

@(private)
push_item :: proc(o: ^Overlay, clip: [4]f32, item: ^Item) {
	color := [4]f32{f32(item.color.r), f32(item.color.g), f32(item.color.b), f32(item.color.a)} / 255
	// `uv` belongs to the whole area and is cut like it.
	part :: proc(o: ^Overlay, clip, area, uv, color, more: [4]f32) {
		low, high := linalg.max(area.xy, clip.xy), linalg.min(area.xy + area.zw, clip.zw)
		if len(o.rects) >= MAX_RECTS || high.x <= low.x || high.y <= low.y do return
		step := uv.zw / area.zw
		from, wide := low * o.scale, (high - low) * o.scale
		at, room := uv.xy + (low - area.xy) * step, (high - low) * step
		append(&o.rects, Rect{area = {from.x, from.y, wide.x, wide.y}, uv = {at.x, at.y, room.x, room.y}, color = color, more = more})
	}
	switch item.kind {
	case .Wire:
		STEPS :: 14
		bow := [2]f32{wire_bow(item.a, item.b), 0}
		before := item.a
		for i in 1 ..= STEPS {
			t := f32(i) / STEPS
			u := 1 - t
			p := u * u * u * item.a + 3 * u * u * t * (item.a + bow) + 3 * u * t * t * (item.b - bow) + t * t * t * item.b
			low := linalg.max(linalg.min(before, p) - item.width - 1, clip.xy)
			high := linalg.min(linalg.max(before, p) + item.width + 1, clip.zw)
			if len(o.rects) < MAX_RECTS && high.x > low.x && high.y > low.y {
				s := o.scale
				append(&o.rects, Rect{area = {low.x, low.y, high.x - low.x, high.y - low.y} * s, uv = {before.x, before.y, p.x, p.y} * s, color = color, more = {1, item.width * s, 0, 0}})
			}
			before = p
		}
	case .Text:
		// On whole pixels, or letters in their own size would be blurred.
		x, y := math.round(item.a.x * o.scale) / o.scale, math.round(item.a.y * o.scale) / o.scale
		for ch in transmute([]u8)item.text {
			if ch & 0xc0 == 0x80 do continue
			src := mu.default_atlas[mu.DEFAULT_ATLAS_FONT + min(int(ch), 127)]
			w, h := f32(src.w), f32(src.h)
			part(o, clip, {x, y, w * item.width, h * item.width}, {f32(src.x), f32(src.y), w, h}, color, {2, 0, 0, 0})
			x += w * item.width
		}
	case .Large: part(o, clip, {item.a.x, item.a.y, item.b.x - item.a.x, item.b.y - item.a.y}, {0, 0, 1, 1}, color, {3, 0, 0, 0})
	case .Small: part(o, clip, {item.a.x, item.a.y, item.b.x - item.a.x, item.b.y - item.a.y}, {0, 0, 1, 1}, color, {4, f32(item.layer), 0, 0})
	case .Map:   part(o, clip, {item.a.x, item.a.y, item.b.x - item.a.x, item.b.y - item.a.y}, {0, 0, 1, 1}, color, {5, 0, 0, 0})
	}
}

set_message :: proc(o: ^Overlay, text: string) {
	delete(o.message)
	o.message = strings.clone(text)
}
