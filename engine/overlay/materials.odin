package overlay

import "../gpu"
import "../material"
import "../profile"
import "../render"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import mu "vendor:microui"

// The editor of materials: a list and all kinds of nodes on the left, the graph in the middle, and on the right what the
// material looks like, its numbers, and what became of it. A change of the graph makes a new shader once the button is
// let go; a change of a parameter, or of where a node lies, never does.

@(private)
SLOTS :: 12 // nodes that show their own picture at once

@(private)
Text_Box :: struct {
	bytes:  [256]u8,
	count:  int,
	inside: bool, // was typed in during the last frame
}

@(private)
Step :: struct {
	number: int, // of the material
	text:   string,
}

Material_Editor :: struct {
	visible:  bool,
	number:   int, // of the material in its set
	opened:   bool, // `number` counts
	pan:      [2]f32, // where the canvas has its corner
	zoom:     f32,
	chosen:   map[int]bool, // nodes
	drag:     enum u8 { None, Canvas, Nodes, Wire, Frame, Corner },
	wire:     [2]int, // node and output that a new wire starts from
	from:     [2]f32, // where the pull began, on the canvas
	at:       [2]f32, // the pointer in the last frame
	changed:  bit_set[Editor_Change], // since the button went down
	last:     [2]Step, // the texts of the material and of its master as they were after the last change
	past, future: [dynamic]Step,
	message:  string, // owned
	names:    [dynamic]string, // of the files
	looked:   f64,
	boxes:    [24]Text_Box,
	numbers:  [160][4]f32, // under the sliders, which need places that stay
	used:     int, // of `numbers`, in this frame
	typing:   bool, // keys belong to a box
	keys:     bit_set[Editor_Key], // since the last frame
	shift:    bool,
	shows:    [SLOTS]struct { owner, node, hidden: int, bump, drawn: bool, name: string }, // what the small pictures are of
	stale:    bool, // the small pictures belong to an older graph
	next_slot: int,
	preview, node_preview: render.Material_Preview,
	made:     bool,
	drawn:    bool, // there is something in `large`
	large, small: gpu.Texture,
	level:    material.Level, // that the text is shown of
	pass:     material.Pass,
	canvas:   mu.Rect,
}

Editor_Change :: enum {
	Graph,   // of the shader, perhaps
	Numbers,
	Places,
}

Editor_Key :: enum {
	Undo,
	Redo,
	Delete,
	Double,
	Frame,
}

// Whether what is typed belongs to a box in a panel.
wants_keys :: proc(o: ^Overlay) -> bool { return o.editor.visible && o.editor.typing }

// A key for the editor, while nothing is typed.
editor_key :: proc(o: ^Overlay, key: Editor_Key) { if o.editor.visible do o.editor.keys += {key} }

destroy_editor :: proc(e: ^Material_Editor) {
	for s in e.past do delete(s.text)
	for s in e.future do delete(s.text)
	for s in e.last do delete(s.text)
	for n in e.names do delete(n)
	for s in e.shows do delete(s.name)
	delete(e.past); delete(e.future); delete(e.names); delete(e.chosen); delete(e.message)
	if e.made {
		render.destroy_material_preview(&e.preview)
		render.destroy_material_preview(&e.node_preview)
	}
	gpu.destroy_texture(&e.large)
	gpu.destroy_texture(&e.small)
	e^ = {}
}

@(private)
say :: proc(e: ^Material_Editor, text: string) {
	delete(e.message)
	e.message = strings.clone(text)
}

// Another material on the canvas.
open_material :: proc(e: ^Material_Editor, m: ^render.Materials, number: int) {
	e.number, e.opened = number, true
	clear(&e.chosen)
	for &s in e.shows do s.owner = -1
	remember(e, &m.set)
	frame_graph(e, m.set.materials[material.master_of(&m.set, number)].graph)
}

// Notes how the material and its master are now.
@(private)
remember :: proc(e: ^Material_Editor, s: ^material.Set) {
	for number, i in ([2]int{e.number, material.master_of(s, e.number)}) {
		delete(e.last[i].text)
		e.last[i] = {number, material.write_material(s, number)}
	}
}

// Ends a change: notes what it was before, and asks for the shader.
@(private)
finish_editing :: proc(e: ^Material_Editor, m: ^render.Materials) {
	noted := false
	for &l, i in e.last {
		if i == 1 && l.number == e.last[0].number do break
		text := material.write_material(&m.set, l.number)
		if text == l.text {
			delete(text)
			continue
		}
		append(&e.past, l)
		l.text = text
		noted = true
	}
	if noted {
		for s in e.future do delete(s.text)
		clear(&e.future)
		if len(e.past) > 200 {
			delete(e.past[0].text)
			ordered_remove(&e.past, 0)
		}
	}
	// `last` of the material itself has to follow when it is its own master.
	remember(e, &m.set)
	if .Graph in e.changed do render.graph_changed(m, e.number)
	if e.changed & {.Graph, .Numbers} != {} do e.stale = true
	e.changed = {}
}

@(private)
go_back :: proc(e: ^Material_Editor, m: ^render.Materials, from, to: ^[dynamic]Step) {
	if len(from) == 0 do return
	s := pop(from)
	defer delete(s.text)
	append(to, Step{s.number, material.write_material(&m.set, s.number)})
	if problem := material.replace_material(&m.set, s.number, s.text); problem != "" {
		say(e, problem)
		return
	}
	if material.master_of(&m.set, e.number) != material.master_of(&m.set, s.number) do open_material(e, m, s.number)
	// Everything below it gets its numbers again.
	for &k, i in m.set.materials do if material.inherits(&m.set, i, s.number) do k.version += 1
	render.graph_changed(m, s.number)
	clear(&e.chosen)
	e.stale = true
	remember(e, &m.set)
}

// ---------------------------------------------------------------- the canvas

@(private)
NODE_WIDE :: 150
@(private)
HEAD :: 18
@(private)
ROW :: 15
@(private)
PICTURE :: 96

@(private)
node_rows :: proc(n: ^material.Node) -> int { return max(len(n.inputs), len(material.outputs_of(n))) }

@(private)
node_size :: proc(e: ^Material_Editor, n: ^material.Node, node: int) -> [2]f32 {
	if n.def.kind == "Comment" do return n.size == {} ? {320, 200} : n.size
	return {NODE_WIDE, HEAD + f32(node_rows(n)) * ROW + 6 + (slot_of(e, node) >= 0 ? PICTURE + 4 : 0)}
}

@(private)
slot_of :: proc(e: ^Material_Editor, node: int) -> int {
	for s, i in e.shows do if s.owner == e.number && s.hidden > 0 && s.node == node do return i
	return -1
}

@(private)
pin_place :: proc(n: ^material.Node, pin: int, out: bool) -> [2]f32 {
	return n.at + {out ? NODE_WIDE : 0, HEAD + (f32(pin) + 0.5) * ROW + 2}
}

@(private)
to_screen :: proc(e: ^Material_Editor, p: [2]f32) -> [2]f32 { return (p - e.pan) * e.zoom + {f32(e.canvas.x), f32(e.canvas.y)} }
@(private)
to_canvas :: proc(e: ^Material_Editor, p: [2]f32) -> [2]f32 { return (p - {f32(e.canvas.x), f32(e.canvas.y)}) / e.zoom + e.pan }

// Moves the canvas so that the whole graph is seen.
@(private)
frame_graph :: proc(e: ^Material_Editor, g: ^material.Graph) {
	if g == nil || len(g.nodes) == 0 do return
	low, high: [2]f32 = 1e30, -1e30
	for &n, i in g.nodes do low, high = linalg.min(low, n.at), linalg.max(high, n.at + node_size(e, &n, i))
	room := e.canvas.w > 0 ? [2]f32{f32(e.canvas.w), f32(e.canvas.h)} : {600, 560}
	low -= 20
	high += 20
	e.zoom = clamp(min(room.x / (high.x - low.x), room.y / (high.y - low.y)), 0.15, 1)
	e.pan = (low + high) / 2 - room / e.zoom / 2
}

@(private)
type_color :: proc(t: material.Type) -> mu.Color {
	#partial switch t {
	case .Number, .Bool: return {170, 175, 185, 255}
	case .Vec2:          return {120, 200, 120, 255}
	case .Vec3:          return {230, 200, 90, 255}
	case .Vec4:          return {220, 130, 200, 255}
	case .Bump:          return {120, 140, 240, 255}
	case .Look:          return {90, 200, 210, 255}
	case .Surface:       return {240, 120, 80, 255}
	}
	return {140, 140, 140, 255}
}

@(private)
flat :: proc(o: ^Overlay, a, size: [2]f32, color: mu.Color) {
	mu.draw_rect(&o.ui, {i32(a.x), i32(a.y), max(1, i32(size.x)), max(1, i32(size.y))}, color)
}

@(private)
words :: proc(o: ^Overlay, at: [2]f32, text: string, size: f32, color: mu.Color, wide := f32(1e9)) {
	shown := text
	for f32(o.ui.text_width(o.ui.style.font, shown)) * size > wide && len(shown) > 1 do shown = shown[:len(shown) - 1]
	w := f32(o.ui.text_width(o.ui.style.font, shown)) * size
	add_item(o, {kind = .Text, a = at, b = at + {w, 18 * size}, width = size, text = shown, color = color})
}

@(private)
canvas :: proc(o: ^Overlay, e: ^Material_Editor, m: ^render.Materials, g: ^material.Graph, bad: int) {
	ui := &o.ui
	r := mu.layout_next(ui)
	first := e.canvas.w == 0
	e.canvas = r
	if first do frame_graph(e, g)
	id := mu.get_id(ui, "canvas")
	mu.update_control(ui, id, r)
	mu.draw_rect(ui, r, {18, 19, 22, 255})
	mu.push_clip_rect(ui, r)
	defer mu.pop_clip_rect(ui)
	// A grid that moves along.
	STEP :: 40
	if e.zoom > 0.5 {
		for x := math.ceil(e.pan.x / STEP) * STEP; x < e.pan.x + f32(r.w) / e.zoom; x += STEP do flat(o, {to_screen(e, {x, 0}).x, f32(r.y)}, {1, f32(r.h)}, {28, 30, 34, 255})
		for y := math.ceil(e.pan.y / STEP) * STEP; y < e.pan.y + f32(r.h) / e.zoom; y += STEP do flat(o, {f32(r.x), to_screen(e, {0, y}).y}, {f32(r.w), 1}, {28, 30, 34, 255})
	}
	screen := [2]f32{f32(ui.mouse_pos.x), f32(ui.mouse_pos.y)}
	over := mu.mouse_over(ui, r)
	if over && ui.scroll_delta.y != 0 && e.drag == .None {
		hold := to_canvas(e, screen)
		e.zoom = clamp(e.zoom * math.pow(1.1, f32(-ui.scroll_delta.y) / 30), 0.15, 2)
		e.pan += hold - to_canvas(e, screen)
	}
	hand := to_canvas(e, screen)

	// What lies under the pointer; the last one drawn lies on top.
	under, under_in, under_out := -1, [2]int{-1, -1}, [2]int{-1, -1}
	if over || e.drag != .None do for &n, i in g.nodes {
		size := node_size(e, &n, i)
		if n.def.kind == "Comment" {
			if under < 0 && hand.x >= n.at.x && hand.x < n.at.x + size.x && hand.y >= n.at.y && hand.y < n.at.y + HEAD do under = i
			continue
		}
		if hand.x >= n.at.x && hand.x < n.at.x + size.x && hand.y >= n.at.y && hand.y < n.at.y + size.y do under = i
		reach := max(8, 7 / e.zoom)
		for _, k in n.inputs do if linalg.length(pin_place(&n, k, false) - hand) < reach do under_in = {i, k}
		for _, k in material.outputs_of(&n) do if linalg.length(pin_place(&n, k, true) - hand) < reach do under_out = {i, k}
	}
	corner := -1
	for &n, i in g.nodes do if n.def.kind == "Comment" && linalg.length(n.at + node_size(e, &n, i) - hand) < 12 / e.zoom do corner = i

	if over && .LEFT in ui.mouse_pressed_bits && ui.focus_id == id {
		e.from, e.at = hand, hand
		switch {
		case under_out.x >= 0: e.drag, e.wire = .Wire, under_out
		case under_in.x >= 0:
			// Pulls the wire off its end.
			p := &g.nodes[under_in.x].inputs[under_in.y]
			if p.from >= 0 {
				e.drag, e.wire = .Wire, {p.from, p.pin}
				material.disconnect(g, under_in.x, under_in.y)
				e.changed += {.Graph}
			}
		case corner >= 0:
			e.drag, e.wire = .Corner, {corner, 0}
		case under >= 0:
			if e.shift {
				if under in e.chosen do delete_key(&e.chosen, under)
				else do e.chosen[under] = true
			} else if under not_in e.chosen {
				clear(&e.chosen)
				e.chosen[under] = true
			}
			e.drag = .Nodes
			// A frame takes along what lies in it.
			if n := &g.nodes[under]; n.def.kind == "Comment" {
				size := node_size(e, n, under)
				for &k, i in g.nodes do if k.at.x >= n.at.x && k.at.y >= n.at.y && k.at.x < n.at.x + size.x && k.at.y < n.at.y + size.y do e.chosen[i] = true
			}
		case e.shift: e.drag = .Frame
		case:
			clear(&e.chosen)
			e.drag = .Canvas
		}
	}
	step := hand - e.at
	#partial switch e.drag {
	case .Canvas: e.pan -= step
	case .Nodes: if step != {} {
		for i in e.chosen do if i < len(g.nodes) do g.nodes[i].at += step
		e.changed += {.Places}
	}
	case .Corner: if step != {} && e.wire.x < len(g.nodes) {
		n := &g.nodes[e.wire.x]
		n.size = linalg.max(node_size(e, n, e.wire.x) + step, [2]f32{80, 40})
		e.changed += {.Places}
	}
	}
	e.at = to_canvas(e, screen)

	for &n, i in g.nodes do if n.def.kind == "Comment" {
		a, size := to_screen(e, n.at), node_size(e, &n, i) * e.zoom
		flat(o, a, size, {60, 66, 80, 70})
		flat(o, a, {size.x, HEAD * e.zoom}, i in e.chosen ? mu.Color{110, 125, 160, 200} : mu.Color{70, 80, 105, 160})
		flat(o, a + size - 8 * e.zoom, {8, 8} * e.zoom, {110, 125, 160, 200})
		words(o, a + {5, 0} * e.zoom, material.setting(&n, "Text"), e.zoom, WHITE, size.x - 8)
	}
	for &n in g.nodes do for p, k in n.inputs do if p.from >= 0 {
		from := &g.nodes[p.from]
		outs := material.outputs_of(from)
		type := p.pin < len(outs) ? outs[p.pin].type : .None
		add_item(o, {kind = .Wire, a = to_screen(e, pin_place(from, p.pin, true)), b = to_screen(e, pin_place(&n, k, false)), width = max(1, 1.3 * e.zoom), color = type_color(type)})
	}
	for &n, i in g.nodes do if n.def.kind != "Comment" {
		a, size := to_screen(e, n.at), node_size(e, &n, i) * e.zoom
		if a.x > f32(r.x + r.w) || a.y > f32(r.y + r.h) || a.x + size.x < f32(r.x) || a.y + size.y < f32(r.y) do continue
		edge := i == bad ? RED : i in e.chosen ? mu.Color{240, 240, 240, 255} : mu.Color{12, 12, 14, 255}
		flat(o, a - 1, size + 2, edge)
		flat(o, a, size, {42, 45, 52, 245})
		head := color_of(n.def.group)
		flat(o, a, {size.x, HEAD * e.zoom}, {head.r / 2, head.g / 2, head.b / 2, 255})
		title := n.def.kind
		if n.def.group == "Parameters" || n.def.group == "Surface" do title = fmt.tprintf("%s: %s", n.def.kind, n.def.kind == "Function" ? material.setting(&n, "File") : n.name)
		if e.zoom > 0.4 do words(o, a + {5, 0} * e.zoom, title, e.zoom, WHITE, size.x - 8 * e.zoom)
		pins, outs := material.pins_of(&n), material.outputs_of(&n)
		for p, k in pins {
			q := to_screen(e, pin_place(&n, k, false))
			flat(o, q - 3.5 * e.zoom, {7, 7} * e.zoom, under_in == {i, k} ? WHITE : type_color(p.type))
			if e.zoom > 0.5 && k < len(n.inputs) do words(o, q + {7, -9} * e.zoom, p.name, e.zoom, n.inputs[k].from >= 0 || n.inputs[k].given ? WHITE : DIM, size.x * 0.6)
		}
		for p, k in outs {
			q := to_screen(e, pin_place(&n, k, true))
			flat(o, q - 3.5 * e.zoom, {7, 7} * e.zoom, under_out == {i, k} ? WHITE : type_color(p.type))
			if e.zoom > 0.5 {
				wide := f32(ui.text_width(ui.style.font, p.name)) * e.zoom
				words(o, q - {wide + 7 * e.zoom, 9 * e.zoom}, p.name, e.zoom, WHITE)
			}
		}
		if slot := slot_of(e, i); slot >= 0 {
			b := a + {(NODE_WIDE - PICTURE) / 2, HEAD + f32(node_rows(&n)) * ROW + 5} * e.zoom
			if e.shows[slot].drawn do add_item(o, {kind = .Small, a = b, b = b + PICTURE * e.zoom, layer = slot, color = WHITE})
		}
	}
	#partial switch e.drag {
	case .Wire: if e.wire.x < len(g.nodes) {
		a := to_screen(e, pin_place(&g.nodes[e.wire.x], e.wire.y, true))
		add_item(o, {kind = .Wire, a = a, b = screen, width = max(1, 1.3 * e.zoom), color = WHITE})
	}
	case .Frame:
		a, b := to_screen(e, linalg.min(e.from, hand)), to_screen(e, linalg.max(e.from, hand))
		flat(o, a, b - a, {120, 150, 220, 60})
	}
	if ui.mouse_down_bits == {} && e.drag != .None {
		#partial switch e.drag {
		case .Wire: if under_in.x >= 0 && e.wire.x < len(g.nodes) {
			if problem := material.connect(g, e.wire.x, e.wire.y, under_in.x, under_in.y); problem != "" do say(e, problem)
			else {
				e.changed += {.Graph}
				say(e, "")
			}
		}
		case .Frame:
			low, high := linalg.min(e.from, hand), linalg.max(e.from, hand)
			for &n, i in g.nodes do if n.at.x < high.x && n.at.y < high.y && n.at.x + NODE_WIDE > low.x && n.at.y + HEAD > low.y do e.chosen[i] = true
		}
		e.drag = .None
	}
}

@(private)
editor_keys :: proc(e: ^Material_Editor, m: ^render.Materials, g: ^material.Graph) {
	defer e.keys = {}
	if .Frame in e.keys do frame_graph(e, g)
	if .Delete in e.keys && len(e.chosen) > 0 {
		order := make([dynamic]int, context.temp_allocator)
		for i in e.chosen do if i < len(g.nodes) && g.nodes[i].def.kind != "Output" do append(&order, i)
		slice.reverse_sort(order[:])
		for i in order do material.remove_node(g, i)
		clear(&e.chosen)
		for &s in e.shows do s.owner = -1 // their numbers have changed
		if len(order) > 0 do e.changed += {.Graph}
	}
	if .Double in e.keys && len(e.chosen) > 0 {
		twins := make(map[int]int, context.temp_allocator)
		for i in e.chosen do if i < len(g.nodes) && g.nodes[i].def.kind != "Output" {
			k := material.add_node(g, g.nodes[i].def.kind, g.nodes[i].at + 30, g.nodes[i].name)
			old, new_ := &g.nodes[i], &g.nodes[k]
			for s, j in old.settings do if s != "" do material.set_setting(g, k, old.def.settings[j].name, s)
			new_.size, new_.function = old.size, old.function
			resize(&new_.inputs, len(old.inputs))
			copy(new_.inputs[:], old.inputs[:])
			twins[i] = k
		}
		// Wires between them go along; those from outside stay as they are.
		clear(&e.chosen)
		for _, k in twins {
			for &p in g.nodes[k].inputs do if to, there := twins[p.from]; there do p.from = to
			e.chosen[k] = true
		}
		if len(twins) > 0 do e.changed += {.Graph}
	}
	if .Undo in e.keys do go_back(e, m, &e.past, &e.future)
	if .Redo in e.keys do go_back(e, m, &e.future, &e.past)
}

// ---------------------------------------------------------------- at the sides

// A box with a text. Says yes once it is finished, by Return or by leaving the box.
@(private)
edit_text :: proc(o: ^Overlay, e: ^Material_Editor, box: int, current: string) -> (text: string, done: bool) {
	ui, b := &o.ui, &e.boxes[box]
	if !b.inside do b.count = copy(b.bytes[:], current)
	mu.push_id(ui, uintptr(box + 1))
	defer mu.pop_id(ui)
	result := mu.textbox(ui, b.bytes[:], &b.count)
	focus := ui.focus_id == ui.last_id
	e.typing ||= focus
	done = .SUBMIT in result || b.inside && !focus
	b.inside = focus
	text = string(b.bytes[:b.count])
	return text, done && text != current
}

@(private)
pull_number :: proc(o: ^Overlay, e: ^Material_Editor, value: ^f32, low, high: f32) -> bool {
	if e.used >= len(e.numbers) do return false
	place := &e.numbers[e.used][0]
	e.used += 1
	place^ = value^
	changed := high > low ? .CHANGE in mu.slider(&o.ui, place, min(low, value^), max(high, value^), 0, "%.3f") : .CHANGE in mu.number(&o.ui, place, 0.01, "%.3f")
	if o.ui.number_edit_id == o.ui.last_id && o.ui.last_id != 0 do e.typing = true
	if changed do value^ = place^
	return changed
}

@(private)
left_side :: proc(o: ^Overlay, e: ^Material_Editor, m: ^render.Materials, r: ^render.Renderer, g: ^material.Graph) {
	ui := &o.ui
	if len(e.names) == 0 || abs(r.seconds - e.looked) > 2 {
		e.looked = r.seconds
		for n in e.names do delete(n)
		clear(&e.names)
		files, err := os.read_all_directory_by_path(m.set.folder, context.temp_allocator)
		if err == nil do for f in files do if strings.has_suffix(f.name, ".json") && f.name != "shared.json" do append(&e.names, strings.clone(f.name[:len(f.name) - 5]))
		for &k in m.set.materials do if !material.is_hidden(&k) && !slice.contains(e.names[:], k.name) do append(&e.names, strings.clone(k.name))
		slice.sort(e.names[:])
	}
	if .ACTIVE in mu.header(ui, "Materials", {.EXPANDED}) {
		mu.layout_row(ui, {-1})
		for name in e.names {
			mu.push_id(ui, name)
			defer mu.pop_id(ui)
			here := e.opened && m.set.materials[e.number].name == name
			if .SUBMIT in mu.button(ui, here ? fmt.tprintf("> %s", name) : name, .NONE, {}) {
				number, problem := render.use_material(m, name)
				if problem != "" do say(e, problem)
				else {
					finish_editing(e, m)
					open_material(e, m, number - 1)
				}
			}
		}
	}
	mu.layout_row(ui, {34, -1})
	mu.label(ui, "Find")
	find, _ := edit_text(o, e, 0, string(e.boxes[0].bytes[:e.boxes[0].count]))
	find = strings.to_lower(find, context.temp_allocator)
	groups := make([dynamic]string, context.temp_allocator)
	for d in material.DEFS do if !slice.contains(groups[:], d.group) do append(&groups, d.group)
	for group in groups {
		fits :: proc(d: ^material.Def, find: string) -> bool {
			return find == "" || strings.contains(strings.to_lower(d.kind, context.temp_allocator), find) || strings.contains(strings.to_lower(d.help, context.temp_allocator), find)
		}
		some := false
		for &d in material.DEFS do some ||= d.group == group && fits(&d, find)
		if !some do continue
		if find != "" {
			mu.layout_row(ui, {-1})
			line(ui, DIM, group)
		} else if .ACTIVE not_in mu.header(ui, group) do continue
		mu.layout_row(ui, {-1})
		for &d in material.DEFS do if d.group == group && fits(&d, find) && d.kind != "Output" {
			if .SUBMIT in mu.button(ui, d.kind, .NONE, {}) {
				middle := e.pan + [2]f32{f32(e.canvas.w), f32(e.canvas.h)} / e.zoom / 2
				i := material.add_node(g, d.kind, middle - {NODE_WIDE / 2, 40})
				clear(&e.chosen)
				e.chosen[i] = true
				e.changed += {.Graph}
			}
			if ui.hover_id == ui.last_id do say(e, d.help)
		}
	}
}

@(private)
one_node :: proc(o: ^Overlay, e: ^Material_Editor, m: ^render.Materials, g: ^material.Graph, i: int) {
	ui, n := &o.ui, &g.nodes[i]
	mu.push_id(ui, uintptr(i + 1000))
	defer mu.pop_id(ui)
	mu.layout_row(ui, {-1})
	line(ui, WHITE, n.def.kind)
	mu.text(ui, n.def.help)
	mu.layout_row(ui, {90, -1})
	mu.label(ui, "Name")
	if name, done := edit_text(o, e, 1, n.name); done {
		if name == "" || strings.contains_rune(name, '.') || material.find_node(g, name) >= 0 do say(e, "a name must be new and have no point in it")
		else {
			n.name = strings.clone(name, material.graph_allocator(g))
			e.changed += {.Graph} // a parameter may be called after it
		}
	}
	for s, k in n.def.settings {
		mu.layout_row(ui, {90, -1})
		mu.label(ui, s.name)
		now := material.setting(n, s.name)
		mu.push_id(ui, uintptr(k + 1))
		defer mu.pop_id(ui)
		set := ""
		switch s.kind {
		case .Choice:
			if .SUBMIT in mu.button(ui, now) do mu.open_popup(ui, "choices")
			if mu.begin_popup(ui, "choices") {
				mu.layout_row(ui, {150})
				for c in s.choices do if .SUBMIT in mu.button(ui, c) {
					set = c
					mu.get_current_container(ui).open = false
				}
				mu.end_popup(ui)
			}
		case .Flag:
			on := now == "true"
			if .CHANGE in mu.checkbox(ui, "", &on) do set = on ? "true" : "false"
		case .Number:
			v := material.setting_number(n, s.name)
			if pull_number(o, e, &v, s.low, s.high) do set = fmt.tprintf("%v", v)
		case .Text:
			if text, done := edit_text(o, e, 2 + k, now); done do set = text
		}
		if set == "" || set == now do continue
		material.set_setting(g, i, s.name, set)
		if n.def.kind == "Function" && s.name == "File" {
			f, problem := material.need_function(&m.set.library, set)
			if problem != "" do say(e, problem)
			n.function = f
			resize(&n.inputs, len(material.pins_of(n)))
			for &p in n.inputs do p = {from = -1}
		}
		e.changed += {.Graph}
	}
	for p, k in material.pins_of(n) {
		if k >= len(n.inputs) do break
		v := &n.inputs[k]
		count := p.type == .None ? max(v.count, 1) : material.size_of_type(p.type)
		if p.type == .Look || p.type == .Surface || p.type == .Bump do count = 0
		if v.from >= 0 || count == 0 {
			mu.layout_row(ui, {90, -1})
			line(ui, DIM, p.name, v.from >= 0 ? fmt.tprintf("from %s", g.nodes[v.from].name) : "not connected")
			continue
		}
		widths := [5]i32{90, 0, 0, 0, 0}
		for c in 0 ..< count do widths[c + 1] = i32(152 / count)
		mu.layout_row(ui, widths[:count + 1])
		if p.source != .None && !v.given {
			line(ui, DIM, p.name, "from the point")
			for _ in 1 ..< count do mu.label(ui, "")
			continue
		}
		mu.label(ui, p.name)
		value := v.given ? v.value : p.usual
		for c in 0 ..< count do if pull_number(o, e, &value[c], 0, 0) {
			v.value, v.given, v.count = value, true, count
			e.changed += {.Graph}
		}
	}
	slot := slot_of(e, i)
	if n.def.kind != "Output" && len(material.outputs_of(n)) > 0 {
		mu.layout_row(ui, {-1})
		on := slot >= 0
		if .CHANGE in mu.checkbox(ui, "Show its picture", &on) {
			if on do watch_node(e, m, g, i)
			else {
				e.shows[slot].owner = -1
			}
		}
	}
}

// Makes or renews the small picture of a node.
@(private)
watch_node :: proc(e: ^Material_Editor, m: ^render.Materials, g: ^material.Graph, node: int) {
	slot := slot_of(e, node)
	if slot < 0 {
		for s, k in e.shows do if slot < 0 && s.owner != e.number do slot = k
		if slot < 0 {
			slot = e.next_slot
			e.next_slot = (e.next_slot + 1) % SLOTS
		}
	}
	s := &e.shows[slot]
	hidden, bump, problem := material.show_node(&m.set, e.number, node, 0, slot)
	if problem != "" {
		say(e, problem)
		s.owner = -1
		return
	}
	delete(s.name)
	s^ = {drawn = s.owner == e.number && s.node == node && s.drawn, owner = e.number, node = node, hidden = hidden, bump = bump, name = strings.clone(g.nodes[node].name)}
	render.graph_changed(m, hidden)
}

@(private)
right_side :: proc(o: ^Overlay, e: ^Material_Editor, m: ^render.Materials, r: ^render.Renderer, g: ^material.Graph) {
	ui := &o.ui
	mu.layout_row(ui, {-1}, 236)
	box := mu.layout_next(ui)
	id := mu.get_id(ui, "picture")
	mu.update_control(ui, id, box)
	if ui.focus_id == id {
		e.preview.turn -= f64(ui.mouse_delta.x) * 0.01
		e.preview.pitch = clamp(e.preview.pitch + f64(ui.mouse_delta.y) * 0.01, -1.4, 1.4)
	}
	side := f32(min(box.w, box.h))
	at := [2]f32{f32(box.x) + (f32(box.w) - side) / 2, f32(box.y)}
	if e.drawn do add_item(o, {kind = .Large, a = at, b = at + side, color = WHITE})
	else do words(o, at + side / 2 - {60, 9}, "being compiled ...", 1, DIM)
	mu.layout_row(ui, {84, 84, -1})
	if .SUBMIT in mu.button(ui, fmt.tprint(e.preview.shape)) do e.preview.shape = render.Material_Shape((int(e.preview.shape) + 1) % len(render.Material_Shape))
	if .SUBMIT in mu.button(ui, fmt.tprint(e.preview.look)) do e.preview.look = render.Material_Look((int(e.preview.look) + 1) % len(render.Material_Look))
	sun := f32(e.preview.sun)
	if pull_number(o, e, &sun, -3.1, 3.1) do e.preview.sun = f64(sun)

	group, v, variants := render.material_report(m, e.number)
	if v == nil {
		mu.layout_row(ui, {-1})
		line(ui, DIM, "being compiled, or never without a mistake")
	}
	if len(e.chosen) == 1 do for i in e.chosen do if i < len(g.nodes) && .ACTIVE in mu.header(ui, "Node", {.EXPANDED}) do one_node(o, e, m, g, i)
	if v != nil && .ACTIVE in mu.header(ui, "Parameters", {.EXPANDED}) {
		own :: proc(k: ^material.Material, name: string) -> bool {
			for c in k.changes do if c.name == name do return true
			return false
		}
		mat := &m.set.materials[e.number]
		for p, i in v.parameters do if p.kind != .Shared {
			value, path := material.parameter_of(&m.set, e.number, p)
			mu.push_id(ui, uintptr(i + 1))
			defer mu.pop_id(ui)
			count := p.kind == .Number ? material.size_of_type(p.type) : 1
			widths := [6]i32{90, 0, 0, 0, 0, 0}
			for c in 0 ..< count do widths[c + 1] = i32((132 - 4 * (count - 1)) / count)
			widths[count + 1] = -1
			mu.layout_row(ui, widths[:count + 2])
			line(ui, own(mat, p.name) ? WHITE : DIM, p.name)
			if p.kind != .Number {
				if text, done := edit_text(o, e, 10 + min(i, 13), path); done {
					material.change_parameter(&m.set, e.number, p.name, {}, text)
					e.changed += {.Numbers}
				}
			} else do for c in 0 ..< count do if pull_number(o, e, &value[c], p.low, p.high) {
				material.change_parameter(&m.set, e.number, p.name, value)
				e.changed += {.Numbers}
			}
			if own(mat, p.name) {
				if .SUBMIT in mu.button(ui, "x") {
					material.drop_parameter(&m.set, e.number, p.name)
					e.changed += {.Numbers}
				}
			} else do mu.label(ui, "")
		}
		switches := material.all_switches(&m.set, e.number)
		mu.layout_row(ui, {-1})
		for s in v.switches {
			on, set := switches[s.name]
			if !set do on = s.usual.x > 0.5
			if .CHANGE in mu.checkbox(ui, fmt.tprintf("%s (another shader)", s.name), &on) {
				material.change_switch(&m.set, e.number, s.name, on)
				e.changed += {.Numbers}
			}
		}
	}
	if v == nil do return
	if .ACTIVE in mu.header(ui, "What became of it") {
		mu.layout_row(ui, {110, 70, -1})
		line(ui, DIM, "", "near", "far")
		near, far := &v.code[.Near], &v.code[.Far]
		line(ui, WHITE, "picture reads", fmt.tprint(near.reads), fmt.tprint(far.reads))
		line(ui, WHITE, "work (a guess)", fmt.tprint(near.work), fmt.tprint(far.work))
		line(ui, WHITE, "values", fmt.tprint(near.values), fmt.tprint(far.values))
		mu.layout_row(ui, {110, -1})
		line(ui, WHITE, "model", fmt.tprint(v.model))
		line(ui, WHITE, "holes, bends", fmt.tprintf("%v, %v", v.masked, v.moves))
		line(ui, WHITE, "own pass", fmt.tprint(v.special))
		line(ui, WHITE, "registers", fmt.tprintf("%d of four numbers", v.registers))
		line(ui, WHITE, "shares shader", group.tag == "" ? "with all instances" : group.tag)
	}
	if .ACTIVE in mu.header(ui, fmt.tprintf("Shaders: %d", len(variants))) {
		mu.layout_row(ui, {130, 50, 50, -1})
		line(ui, DIM, "", "Slang s", "Metal s", "")
		for k in variants do line(ui, k.problem != "" ? RED : WHITE, fmt.tprintf("%v %v", k.pass, k.level), fmt.tprintf("%.2f", k.seconds), fmt.tprintf("%.2f", k.finishing), k.problem != "" ? "failed" : !k.done ? "waits" : k.cached ? "from cache" : "compiled")
	}
	if .ACTIVE in mu.header(ui, "All materials together") {
		mu.layout_row(ui, {130, -1})
		line(ui, WHITE, "compiled", fmt.tprint(m.compiler.compiled))
		line(ui, WHITE, "found in cache", fmt.tprint(m.compiler.hits))
		line(ui, WHITE, "waiting", fmt.tprint(material.busy(&m.compiler)))
		line(ui, WHITE, "shaders in use", fmt.tprint(len(m.pipes)))
		line(ui, WHITE, "registers", fmt.tprintf("%d of %d", m.registers, render.MAX_REGISTERS))
		line(ui, WHITE, "pictures", m.whole ? fmt.tprintf("%d in %d layers", len(m.pictures), m.layers) : fmt.tprintf("%d in pages", len(m.pages.pictures)))
		for k in gpu.memory() do if strings.has_prefix(k.label, "material") && k.count > 0 do line(ui, WHITE, k.label, bytes_text(f64(k.bytes)))
		// Measured, but for a whole pass: the GPU does not say which material took how long.
		for row in o.rows do if row.key.source == .GPU && (row.key.name == "scene" || row.key.name == "special surfaces" || row.key.name == "glass") {
			line(ui, WHITE, fmt.tprintf("pass \"%s\"", row.key.name), fmt.tprintf("%.2f ms measured", row.median))
		}
	}
	if .ACTIVE in mu.header(ui, "Where its numbers lie") {
		mu.layout_row(ui, {110, 60, -1})
		line(ui, DIM, "", "type", "register")
		parts := [4]rune{'x', 'y', 'z', 'w'}
		for p in v.parameters do line(ui, WHITE, p.name, p.kind == .Number ? fmt.tprint(p.type) : fmt.tprint(p.kind), fmt.tprintf("%d.%c", p.register, parts[p.first & 3]))
	}
	if .ACTIVE in mu.header(ui, "Slang") {
		mu.layout_row(ui, {84, -1})
		if .SUBMIT in mu.button(ui, fmt.tprint(e.level)) do e.level = e.level == .Near ? .Far : .Near
		if .SUBMIT in mu.button(ui, fmt.tprint(e.pass)) do e.pass = material.Pass((int(e.pass) + 1) % len(material.Pass))
		text, first := material.shader_text(&v.compiled, e.level, e.pass)
		defer delete(text)
		mu.layout_row(ui, {-1}, 13)
		rest, at_line := text, 0
		for row in strings.split_lines_iterator(&rest) {
			at_line += 1
			mine := false
			if e.pass != .Shadow do for k in v.code[e.level].origins do if first + k.line == at_line && k.node in e.chosen do mine = true
			line(ui, mine ? mu.Color{255, 210, 110, 255} : DIM, strings.clone(row, context.temp_allocator))
		}
	}
}

@(private)
material_editor :: proc(o: ^Overlay, e: ^Material_Editor, r: ^render.Renderer) {
	ui := &o.ui
	if !mu.begin_window(ui, EDITOR_TITLE, {20, 20, 1200, 680}, {.NO_CLOSE, .NO_SCROLL}) do return
	defer mu.end_window(ui)
	m := r.settings.materials
	if m == nil {
		mu.layout_row(ui, {-1})
		mu.label(ui, "This program was started without materials; start it with --scene=Gallery.")
		return
	}
	refresh_tables(o)
	if e.zoom == 0 do e.zoom = 1
	if !e.opened {
		for &k, i in m.set.materials do if !e.opened && !material.is_hidden(&k) do open_material(e, m, i)
		if !e.opened {
			number, problem := render.use_material(m, "plain")
			if problem != "" {
				mu.layout_row(ui, {-1})
				mu.label(ui, problem)
				return
			}
			open_material(e, m, number - 1)
		}
	}
	if !e.made {
		e.made = true
		e.preview, e.node_preview = render.make_material_preview(), render.make_material_preview()
		e.large = gpu.create_texture({label = "material preview", width = 512, height = 512, format = .BGRA8, usage = {.Sampled, .Target}})
		e.small = gpu.create_texture({label = "material preview", width = 192, height = 192, layers = SLOTS, format = .BGRA8, usage = {.Sampled, .Target}})
	}
	e.typing, e.used = false, 0
	master := material.master_of(&m.set, e.number)
	g := m.set.materials[master].graph
	// A file that was read again may have fewer nodes.
	for i in e.chosen do if i >= len(g.nodes) {
		clear(&e.chosen)
		break
	}

	mu.layout_row(ui, {60, 60, 60, 60, 60, 90, 90, 84, 84, -1})
	if .SUBMIT in mu.button(ui, "Save") {
		finish_editing(e, m)
		problem := material.save_material(&m.set, e.number)
		if problem == "" && master != e.number do problem = material.save_material(&m.set, master)
		say(e, problem == "" ? "saved" : problem)
	}
	if .SUBMIT in mu.button(ui, "Undo") do e.keys += {.Undo}
	if .SUBMIT in mu.button(ui, "Redo") do e.keys += {.Redo}
	if .SUBMIT in mu.button(ui, "Delete") do e.keys += {.Delete}
	if .SUBMIT in mu.button(ui, "Double") do e.keys += {.Double}
	if .SUBMIT in mu.button(ui, "Whole graph") do e.keys += {.Frame}
	if .SUBMIT in mu.button(ui, "New instance") {
		number := material.make_instance(&m.set, e.number, fmt.tprintf("%s_instance", m.set.materials[e.number].name))
		open_material(e, m, number)
		e.looked = -10
		return
	}
	if .SUBMIT in mu.button(ui, "New graph") {
		number, problem := material.make_master(&m.set, "material", `{version: 1, nodes: [
			{name: "color", kind: "Color_Parameter", at: [0, 0], in: {Value: [0.5, 0.5, 0.5]}},
			{name: "out", kind: "Output", at: [300, 0], in: {Base_Color: "color.Out", Roughness: 0.6}},
		]}`)
		if problem != "" do say(e, problem)
		else do open_material(e, m, number)
		e.looked = -10
		return
	}
	mu.label(ui, master == e.number ? "" : fmt.tprintf("of %s", m.set.materials[master].name))
	mu.label(ui, m.set.materials[e.number].name)

	group, _, _ := render.material_report(m, e.number)
	mu.layout_row(ui, {-1})
	wrong := group != nil && group.problem != ""
	first_row := wrong ? group.problem : e.message
	if at := strings.index_byte(first_row, '\n'); at >= 0 do first_row = first_row[:at]
	line(ui, wrong ? RED : DIM, first_row)

	editor_keys(e, m, g)
	g = m.set.materials[material.master_of(&m.set, e.number)].graph // undo reads it again
	mu.layout_row(ui, {180, -290, -1}, -1)
	mu.begin_panel(ui, "left")
	left_side(o, e, m, r, g)
	mu.end_panel(ui)
	g = m.set.materials[material.master_of(&m.set, e.number)].graph
	canvas(o, e, m, g, wrong ? group.node : -1)
	mu.begin_panel(ui, "right")
	right_side(o, e, m, r, g)
	mu.end_panel(ui)
	if e.changed != {} && ui.mouse_down_bits == {} do finish_editing(e, m)
	if e.stale {
		e.stale = false
		for s in e.shows do if s.owner == e.number && s.hidden > 0 && s.node < len(g.nodes) do watch_node(e, m, g, s.node)
	}
	profile.zone("material previews")
	if render.draw_material_preview(m, r, &e.preview, e.number + 1, e.large) do e.drawn = true
	for &s, i in e.shows do if s.owner == e.number && s.hidden > 0 {
		e.node_preview.look = s.bump ? .Normal : .Base_Color
		if render.draw_material_preview(m, r, &e.node_preview, s.hidden + 1, e.small, i) do s.drawn = true
	}
}

// A place on the screen in interface units, for tests: a pin, or the title of a node.
editor_place :: proc(o: ^Overlay, r: ^render.Renderer, node: string, pin := "", out := false) -> (at: [2]i32, ok: bool) {
	e, m := &o.editor, r.settings.materials
	g := m.set.materials[material.master_of(&m.set, e.number)].graph
	i := material.find_node(g, node)
	if i < 0 do return
	n := &g.nodes[i]
	p := to_screen(e, n.at + {40, 8})
	if pin != "" {
		ok = false
		for q, k in out ? material.outputs_of(n) : material.pins_of(n) do if q.name == pin do p, ok = to_screen(e, pin_place(n, k, out)), true
		return {i32(p.x), i32(p.y)}, ok
	}
	return {i32(p.x), i32(p.y)}, true
}
