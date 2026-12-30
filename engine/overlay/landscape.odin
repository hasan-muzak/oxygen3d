package overlay

import "../gpu"
import "../landscape"
import "../render"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import mu "vendor:microui"

// Shapes the land while it is seen: brushes, roads and rivers, layers, climate, and a map of what the ground knows.

LANDSCAPE_TITLE :: "Landscape   F9 hide"

@(private)
Work :: enum {
	Brush,
	Road,
	River,
	Copy,  // drag from one corner to the other
	Paste, // press where the middle goes
}

@(private)
Chart :: enum {
	Height,
	Slope,
	Hollows,
	Water,
	Moisture,
	Cold,
	Forest,
	Biomes,
	Paint,
	Layers, // of the auto material
}

@(private)
CHART_SIZE :: 256

Landscape_Panel :: struct {
	visible: bool,
	shown:   ^render.Shown_Landscape, // nil when the ground is no landscape
	path:    string, // file for the save button
	message: string,
	started: bool,
	work:    Work,
	brush:   landscape.Brush,
	alpha:   enum {Round, Stones, Ridges},
	alphas:  [2][]f32, // pictures for them, made when first used
	layer:   int,
	stroke:  landscape.Stroke,
	busy:    bool, // a stroke is being made
	done:    bool, // one has ended since the last frame
	points:  [dynamic]landscape.Path_Point,
	way:     ^landscape.Layer, // of the path that is being laid
	width:   f64,
	corner:  [2]f64, // where the piece to copy begins
	piece:   landscape.Piece,
	tall:    f32, // how many times as high it is pasted
	aim:     Maybe([2]f64), // where the pointer meets the land, in its metres
	asked:   render.Ground_Answer, // about that place
	ring:    [dynamic][2]f32, // of the brush on the screen, in interface units; pairs of ends
	chart:   Chart,
	picture: gpu.Texture,
	pixels:  [][4]u8,
	fresh:   bool, // the picture shows the ground as it is
	copied_climate, settling: bool, // a slider is still held
}

@(private)
start_landscape :: proc(p: ^Landscape_Panel) {
	if p.started do return
	p.started = true
	p.brush, p.width, p.tall = landscape.DEFAULT_BRUSH, 14, 1
	p.brush.tool = .Raise
}

@(private)
destroy_landscape :: proc(p: ^Landscape_Panel) {
	if p.picture.native != nil do gpu.destroy_texture(&p.picture)
	delete(p.pixels)
	delete(p.points)
	delete(p.ring)
	landscape.destroy_piece(&p.piece)
	for a in p.alphas do delete(a)
}

// The layer that tools work on; there is always one.
@(private)
work_layer :: proc(p: ^Landscape_Panel) -> ^landscape.Layer {
	l := p.shown.ground
	if len(l.layers) == 0 do landscape.add_layer(l, "Layer 1")
	p.layer = clamp(p.layer, 0, len(l.layers) - 1)
	return l.layers[p.layer]
}

// Pictures that give a brush a form: scattered stones, or ridges that run one way.
@(private)
alpha_picture :: proc(p: ^Landscape_Panel) -> []f32 {
	if p.alpha == .Round do return nil
	k := int(p.alpha) - 1
	if p.alphas[k] == nil {
		N :: 128
		p.alphas[k] = make([]f32, N * N)
		for y in 0 ..< N do for x in 0 ..< N {
			q := [2]f64{f64(x), f64(y)} / N
			if k == 0 do p.alphas[k][y * N + x] = clamp(landscape.fbm(q * 9, 5, 4) * 1.6 + 0.2, 0, 1)
			else do p.alphas[k][y * N + x] = clamp(landscape.ridges(q * {1.5, 6}, 8, 4), 0, 1)
		}
	}
	return p.alphas[k]
}

// The pointer over the land, in interface units, on a picture of `size` such units. Call once per frame, before the ground is
// drawn. `down`: the button is held, and was pressed beside the panels.
landscape_hand :: proc(o: ^Overlay, r: ^render.Renderer, camera: render.Camera, size: [2]f32, pointer: [2]f32, down: bool) {
	p := &o.land
	clear(&p.ring)
	if p.shown == nil do return
	start_landscape(p)
	defer {
		looking := p.shown.job != nil || len(p.shown.blocks) > 0
		render.update_landscape(r, p.shown, p.done, camera.position)
		if p.done || looking && p.shown.job == nil && len(p.shown.blocks) == 0 do p.fresh = false
		p.done = false
	}
	p.aim = nil
	if !p.visible {
		end_work(p)
		return
	}
	l := p.shown.ground
	ty := math.tan(camera.fov_y / 2)
	tx := ty * f64(size.x) / f64(size.y)
	over_panel := wants_mouse(o, i32(pointer.x), i32(pointer.y))
	if !over_panel || p.busy {
		dir := camera.forward + camera.right * (tx * (2 * f64(pointer.x) / f64(size.x) - 1)) + camera.up * (ty * (1 - 2 * f64(pointer.y) / f64(size.y)))
		ground := render.make_ground(r.settings)
		if at, hit := render.raycast_ground(p.shown, &ground, camera.position, camera.position + linalg.normalize(dir) * 60_000); hit {
			p.aim = render.landscape_place(p.shown, at)
			p.asked = render.ask_ground(p.shown, &ground, r.settings.material, at)
		}
	}
	at, there := p.aim.?
	switch p.work {
	case .Brush:
		if !down do end_work(p)
		if !there do break
		if down && !p.busy && !over_panel {
			layer := work_layer(p)
			if can_work(p, layer) {
				p.brush.alpha = alpha_picture(p)
				p.brush.seed += 1
				p.stroke = landscape.start_stroke(l, layer, p.brush, at)
				p.busy, p.message = true, ""
			}
		} else if p.busy do landscape.continue_stroke(l, &p.stroke, at)
		draw_ring(p, camera, size, {tx, ty}, at, p.brush.radius)
		draw_ring(p, camera, size, {tx, ty}, at, p.brush.radius * f64(p.brush.hardness))
	case .Road, .River:
		if there && down && !p.busy && !over_panel {
			p.busy = true
			append(&p.points, landscape.Path_Point{at = at})
			lay_work(p)
		}
		if !down do p.busy = false
		if there do draw_ring(p, camera, size, {tx, ty}, at, p.width / 2)
		for q in p.points do draw_ring(p, camera, size, {tx, ty}, q.at, max(p.width / 4, 1))
	case .Copy:
		if there && down && !p.busy && !over_panel do p.busy, p.corner = true, at
		if there && p.busy do draw_box(p, camera, size, {tx, ty}, p.corner, at)
		if !down && p.busy {
			p.busy = false
			if !there do break
			a, z := linalg.min(p.corner, at) / l.spacing, linalg.max(p.corner, at) / l.spacing
			area := landscape.overlap({{int(a.x + 0.5), int(a.y + 0.5)}, {int(z.x + 0.5) + 1, int(z.y + 0.5) + 1}}, landscape.whole(l))
			if area.high.x - area.low.x < 8 || area.high.y - area.low.y < 8 do p.message = "Too small to copy."
			else {
				landscape.destroy_piece(&p.piece)
				p.piece = landscape.copy_region(l, area)
				p.work, p.message = .Paste, "copied"
			}
		}
	case .Paste:
		half := [2]f64{f64(p.piece.wide - 1), f64(p.piece.tall - 1)} * l.spacing / 2
		if there && half.x > 0 {
			draw_box(p, camera, size, {tx, ty}, at - half, at + half)
			if layer := work_layer(p); down && !p.busy && !over_panel && can_work(p, layer) {
				low := (at - half) / l.spacing
				landscape.begin_stroke(l)
				landscape.paste_region(l, layer, p.piece, {int(math.round(low.x)), int(math.round(low.y))}, p.tall)
				landscape.end_stroke(l)
				p.done = true
			}
		}
		p.busy = down && (p.busy || !over_panel)
	}
}

@(private)
can_work :: proc(p: ^Landscape_Panel, layer: ^landscape.Layer) -> bool {
	p.message = layer.locked ? "This layer is locked." : !layer.visible ? "This layer is hidden." : ""
	return !layer.locked && layer.visible
}

@(private)
end_work :: proc(p: ^Landscape_Panel) {
	if !p.busy do return
	if p.work == .Brush {
		landscape.finish_stroke(p.shown.ground, &p.stroke)
		p.done = true
	}
	p.busy = false
}

// Lays the road or river again, in a layer of its own.
@(private)
lay_work :: proc(p: ^Landscape_Panel) {
	l := p.shown.ground
	if p.way == nil {
		p.way = landscape.add_layer(l, fmt.tprintf("%v %d", p.work, len(l.layers) + 1))
		p.layer = len(l.layers) - 1
	}
	river := p.work == .River
	landscape.lay_path(l, p.way, {
		points = p.points[:], width = p.width, side = p.width * (river ? 1.2 : 1.6), depth = river ? f32(p.width) * 0.12 : 0, falls = river,
		paint = river ? 6 : 3, // pebbles and broken stone
	})
	p.done = true
}

@(private)
end_path :: proc(p: ^Landscape_Panel) {
	p.way = nil
	clear(&p.points)
}

// A circle that lies on the ground, as lines on the screen.
@(private)
draw_ring :: proc(p: ^Landscape_Panel, camera: render.Camera, size: [2]f32, t: [2]f64, at: [2]f64, radius: f64) {
	if radius <= 0 do return
	STEPS :: 48
	places: [STEPS + 1][2]f64
	for &q, i in places {
		s, c := math.sincos(f64(i) * math.TAU / STEPS)
		q = at + [2]f64{c, s} * radius
	}
	draw_line(p, camera, size, t, places[:])
}

// The same for a box from one corner to the other.
@(private)
draw_box :: proc(p: ^Landscape_Panel, camera: render.Camera, size: [2]f32, t: [2]f64, a, z: [2]f64) {
	STEPS :: 16 // on each side
	corners := [5][2]f64{a, {z.x, a.y}, z, {a.x, z.y}, a}
	places: [4 * STEPS + 1][2]f64
	for &q, i in places {
		k := min(i / STEPS, 3)
		q = linalg.lerp(corners[k], corners[k + 1], f64(i - k * STEPS) / STEPS)
	}
	draw_line(p, camera, size, t, places[:])
}

@(private)
draw_line :: proc(p: ^Landscape_Panel, camera: render.Camera, size: [2]f32, t: [2]f64, places: [][2]f64) {
	last: [2]f32
	seen := false
	for q in places {
		foot := render.landscape_position(p.shown, q)
		d := foot * (1 + (f64(landscape.height_at(p.shown.ground, q)) + 0.3) / render.EARTH_RADIUS) - camera.position
		z := linalg.dot(d, camera.forward)
		if z < 0.1 {
			seen = false
			continue
		}
		x, y := linalg.dot(d, camera.right) / (z * t.x), linalg.dot(d, camera.up) / (z * t.y)
		now := [2]f32{f32(x + 1) / 2 * size.x, f32(1 - y) / 2 * size.y}
		if seen && len(p.ring) < 4096 do append(&p.ring, last, now)
		last, seen = now, true
	}
}

Landscape_Key :: enum {
	Undo,
	Redo,
	Smaller,
	Larger,
	Finish, // the road or river
}

landscape_key :: proc(o: ^Overlay, key: Landscape_Key) {
	p := &o.land
	if p.shown == nil || p.busy do return
	start_landscape(p)
	l := p.shown.ground
	switch key {
	case .Undo:
		if !landscape.undo(l) do return
		if p.way != nil && len(p.points) > 0 do pop(&p.points)
		p.done = true
	case .Redo:
		if landscape.redo(l) do end_path(p)
		p.done = true
	case .Smaller: p.brush.radius = max(p.brush.radius / 1.15, l.spacing)
	case .Larger:  p.brush.radius = min(p.brush.radius * 1.15, 1500)
	case .Finish:  end_path(p)
	}
}

@(private)
landscape_panel :: proc(o: ^Overlay, p: ^Landscape_Panel, r: ^render.Renderer) {
	ui := &o.ui
	if !mu.begin_window(ui, LANDSCAPE_TITLE, {10, 10, 400, 700}, {.NO_CLOSE}) do return
	defer mu.end_window(ui)
	if p.shown == nil {
		mu.layout_row(ui, {-1})
		mu.label(ui, "The ground here is no landscape.")
		mu.label(ui, "Start with --landscape=1 to make one.")
		return
	}
	start_landscape(p)
	l := p.shown.ground
	mu.layout_row(ui, {70, 70, 70, -1})
	if .SUBMIT in mu.button(ui, "Undo") do landscape_key(o, .Undo)
	if .SUBMIT in mu.button(ui, "Redo") do landscape_key(o, .Redo)
	if .SUBMIT in mu.button(ui, "Save") {
		if dir := os.dir(p.path); dir != "" do _ = os.make_directory(dir)
		problem := landscape.save(l, p.path)
		p.message = problem == "" ? "saved" : "could not save"
		if problem != "" do fmt.eprintln(problem)
		else do fmt.println("saved", p.path)
	}
	mu.label(ui, p.message)
	if at, there := p.aim.?; there {
		a := &p.asked
		mu.layout_row(ui, {-1})
		line(ui, DIM, fmt.tprintf("%.0f, %.0f m   height %.1f m   slope %.0f", at.x, at.y, a.height, a.slope))
		line(ui, DIM, fmt.tprintf("%v   layer %d   moist %.2f   cold %.2f", a.place.biome, a.layer, a.place.wet, a.place.cold))
	} else {
		mu.layout_row(ui, {-1})
		line(ui, DIM, "Left button works, right button looks around,")
		line(ui, DIM, "[ and ] change the size, Cmd Z takes back.")
	}

	if .ACTIVE in mu.header(ui, "Tool", {.EXPANDED}) {
		before := p.work
		choose_one(ui, "Work with", &p.work)
		if before != p.work do end_path(p)
		switch p.work {
		case .Brush:
			b := &p.brush
			choose_one(ui, "Tool", &b.tool)
			slide(ui, "Radius", &b.radius, l.spacing, 1500, "m", .Powers, format = "%.0f")
			slide32(ui, "Strength", &b.strength, 0.01, 1)
			slide32(ui, "Hardness", &b.hardness, 0, 0.99)
			slide(ui, "Spacing", &b.spacing, 0.05, 1)
			choose_one(ui, "Form", &p.alpha)
			if p.alpha != .Round do slide32(ui, "Turned", &b.turn, 0, math.PI, math.DEG_PER_RAD)
			#partial switch b.tool {
			case .Terrace: slide32(ui, "Steps", &b.step, 0.5, 50)
			case .Stamp:   slide32(ui, "Height", &b.step, 0.5, 300)
			case .Flatten:
				exact := b.target != nil
				mu.layout_row(ui, {-1})
				if .CHANGE in mu.checkbox(ui, "To a given height", &exact) do b.target = exact ? f32(p.asked.height) : nil
				if h, given := b.target.?; given {
					slide32(ui, "Height", &h, -100, 3000)
					b.target = h
				}
			case .Paint:
				kind := f64(b.kind)
				if slide(ui, "Layer of the ground", &kind, 0, render.MAX_LAYERS - 1, format = "%.0f") do b.kind = u8(kind + 0.5)
			}
		case .Copy:
			mu.layout_row(ui, {-1})
			mu.label(ui, "Drag from one corner of a piece to the other.")
		case .Paste:
			mu.layout_row(ui, {-1})
			if len(p.piece.heights) == 0 do mu.label(ui, "Nothing was copied yet.")
			else do mu.label(ui, fmt.tprintf("%.0f x %.0f m; press where its middle goes.", f64(p.piece.wide - 1) * l.spacing, f64(p.piece.tall - 1) * l.spacing))
			slide32(ui, "Times as high", &p.tall, -2, 2)
		case .Road, .River:
			slide(ui, "Width", &p.width, l.spacing, 200, "m", .Powers, format = "%.0f")
			mu.layout_row(ui, {150, 110, -1})
			mu.label(ui, fmt.tprintf("%d points", len(p.points)))
			if .SUBMIT in mu.button(ui, "Lay again") && len(p.points) > 1 do lay_work(p)
			if .SUBMIT in mu.button(ui, "Finish") do end_path(p)
		}
	}
	if .ACTIVE in mu.header(ui, "Layers", {.EXPANDED}) do layers_rows(ui, p)
	if .ACTIVE in mu.header(ui, "Climate", {}) {
		c := l.climate
		slide32(ui, "Cold at the shore", &c.cold, 0, 1)
		slide32(ui, "Colder per km up", &c.colder, 0, 1)
		slide32(ui, "Rain", &c.rain, 0, 1)
		slide32(ui, "Forest", &c.forest, 0, 1)
		slide32(ui, "Beach", &c.shore, 0, 30)
		// All signs change: once the slider is let go.
		if c != l.climate do l.climate, p.copied_climate = c, true
		if p.copied_climate && ui.mouse_down_bits == {} {
			p.copied_climate = false
			render.climate_changed(p.shown)
			p.fresh = false
		}
	}
	if .ACTIVE in mu.header(ui, "Map of the ground", {}) {
		before := p.chart
		choose_one(ui, "Show", &p.chart)
		if before != p.chart || !p.fresh do draw_chart(p, r)
		mu.layout_row(ui, {CHART_SIZE}, CHART_SIZE)
		at := mu.layout_next(ui)
		add_item(o, {kind = .Map, a = {f32(at.x), f32(at.y)}, b = {f32(at.x + at.w), f32(at.y + at.h)}, color = WHITE})
	}
	if .ACTIVE in mu.header(ui, "Show in the picture", {}) {
		first, last := int(render.GROUND_VIEWS[0]), int(render.GROUND_VIEWS[1])
		mu.layout_row(ui, {-1})
		for v in first ..= last {
			view := render.Debug_View(v)
			on := r.debug == view
			if .CHANGE in mu.checkbox(ui, fmt.tprintf("%v", view), &on) do r.debug = on ? view : .None
		}
		if r.debug == .Ground_Weights {
			k := f64(r.debug_layer)
			if slide(ui, "Which layer", &k, 0, render.MAX_LAYERS - 1, format = "%.0f") do r.debug_layer = int(k + 0.5)
		}
	}
	mu.layout_row(ui, {-1})
	line(ui, DIM, fmt.tprintf("%d x %d heights, %.1f m apart; %s in layers, %s to undo", l.size, l.size, l.spacing, bytes_text(f64(landscape.layer_bytes(l))), bytes_text(f64(l.kept))))
}

@(private)
slide32 :: proc(ui: ^mu.Context, label: string, value: ^f32, low, high: f64, factor := 1.0) {
	x := f64(value^)
	if slide(ui, label, &x, low, high, factor = factor) do value^ = f32(x)
}

@(private)
layers_rows :: proc(ui: ^mu.Context, p: ^Landscape_Panel) {
	l := p.shown.ground
	mu.layout_row(ui, {90, 70, 70, 70, -1})
	if .SUBMIT in mu.button(ui, "New layer") {
		landscape.add_layer(l, fmt.tprintf("Layer %d", len(l.layers) + 1))
		p.layer = len(l.layers) - 1
	}
	if .SUBMIT in mu.button(ui, "Up") && p.layer + 1 < len(l.layers) {
		landscape.move_layer(l, p.layer, p.layer + 1)
		p.layer += 1
		p.done = true
	}
	if .SUBMIT in mu.button(ui, "Down") && p.layer > 0 && p.layer < len(l.layers) {
		landscape.move_layer(l, p.layer, p.layer - 1)
		p.layer -= 1
		p.done = true
	}
	if .SUBMIT in mu.button(ui, "Delete") && p.layer < len(l.layers) && !p.busy {
		if l.layers[p.layer].locked do p.message = "This layer is locked."
		else {
			if l.layers[p.layer] == p.way do end_path(p)
			landscape.remove_layer(l, l.layers[p.layer])
			p.layer = max(p.layer - 1, 0)
			p.done = true
		}
	}
	mu.label(ui, "")
	// The uppermost first, as they lie.
	#reverse for layer, i in l.layers {
		mu.push_id(ui, uintptr(layer))
		defer mu.pop_id(ui)
		mu.layout_row(ui, {60, 60, 130, -1})
		visible, opacity := layer.visible, f64(layer.opacity)
		_ = mu.checkbox(ui, "see", &visible)
		_ = mu.checkbox(ui, "lock", &layer.locked)
		if .SUBMIT in mu.button(ui, i == p.layer ? fmt.tprintf("> %s", layer.name) : layer.name) do p.layer = i
		x := f32(opacity)
		_ = mu.slider(ui, &x, 0, 1)
		if visible != layer.visible || x != layer.opacity {
			landscape.set_layer(l, layer, x, visible)
			p.settling = true
		}
	}
	// Water looks for its new way when the slider is let go.
	if p.settling && ui.mouse_down_bits == {} do p.settling, p.done = false, true
}

BIOME_COLORS := [landscape.Biome][3]u8 {
	.Grassland = {150, 180, 80}, .Forest = {50, 120, 50}, .Pine_Forest = {30, 85, 70}, .Alpine = {150, 140, 120}, .Snow = {240, 245, 250},
	.Desert = {225, 190, 120}, .Wetland = {60, 130, 130}, .Tropics = {20, 150, 40}, .Coast = {240, 225, 160},
}

@(private)
draw_chart :: proc(p: ^Landscape_Panel, r: ^render.Renderer) {
	N :: CHART_SIZE
	if p.picture.native == nil {
		p.picture = gpu.create_texture({label = "map of the landscape", width = N, height = N, format = .BGRA8, usage = {.Sampled}, cpu_read = true})
		p.pixels = make([][4]u8, N * N)
	}
	l, s := p.shown.ground, &p.shown.signs
	low, high := math.INF_F32, -math.INF_F32
	for b in l.bounds do low, high = min(low, b.x), max(high, b.y)
	wide := f64(l.size) * l.spacing
	for y in 0 ..< N do for x in 0 ..< N {
		at := ([2]f64{f64(x), f64(y)} + 0.5) / N * wide
		q := landscape.place_at(s, l, at)
		n := landscape.normal_at(l, at)
		h := landscape.height_at(l, at)
		grey :: proc(v: f32) -> [3]f32 { return [3]f32{v, v, v} * 255 }
		c: [3]f32
		switch p.chart {
		case .Height:   c = grey((h - low) / max(high - low, 1)) * (0.4 + 0.6 * clamp(linalg.dot(n, [3]f32{-0.5, -0.5, 0.707}), 0, 1))
		case .Slope:    c = grey(math.to_degrees(math.acos(clamp(n.z, 0, 1))) / 60)
		case .Hollows:  c = {max(-q.hollow, 0) * 255, 60, max(q.hollow, 0) * 255} // crests red, holes blue
		case .Water:    c = {q.flow * 90, q.flow * 180, max(q.flow, q.lake > 0.05 ? 1 : 0) * 255}
		case .Moisture: c = grey(q.wet)
		case .Cold:     c = grey(q.cold)
		case .Forest:   c = grey(q.forest)
		case .Biomes:   for share, b in q.biomes do c += linalg.to_f32(BIOME_COLORS[b]) * share
		case .Paint:    c = q.paint.amount == 0 ? {20, 20, 20} : kind_color(int(q.paint.kind)) * (f32(q.paint.amount) / 255)
		case .Layers:
			if r.settings.material == nil do break
			// Without the shade, which needs the place on the planet.
			w := render.ground_layers(r.settings.material, {.Slope = math.to_degrees(math.acos(clamp(n.z, 0, 1))), .Height = h, .Forest = q.forest, .Moisture = q.wet, .Cold = q.cold, .Sand = q.sand, .Hollow = q.hollow, .Flow = q.flow, .Shade = 0})
			for share, k in w do c += kind_color(k) * share
		}
		c = linalg.clamp(c, 0, 255)
		p.pixels[y * N + x] = {u8(c.b), u8(c.g), u8(c.r), 255}
	}
	gpu.write_texture(p.picture, ([^]byte)(raw_data(p.pixels))[:N * N * 4], 4)
	p.fresh = true
}

@(private)
kind_color :: proc(k: int) -> [3]f32 {
	c := PALETTE[k % len(PALETTE)]
	return {f32(c.r), f32(c.g), f32(c.b)}
}

// Under all panels.
@(private)
push_ring :: proc(o: ^Overlay) {
	for i := 0; i + 1 < len(o.land.ring) && len(o.rects) < MAX_RECTS; i += 2 {
		a, b := o.land.ring[i], o.land.ring[i + 1]
		low, high, s := linalg.min(a, b) - 3, linalg.max(a, b) + 3, o.scale
		area := [4]f32{low.x, low.y, high.x - low.x, high.y - low.y} * s
		uv := [4]f32{a.x, a.y, b.x, b.y} * s
		append(&o.rects, Rect{area = area, uv = uv, color = {0, 0, 0, 0.6}, more = {1, 1.6 * s, 0, 0}})
		append(&o.rects, Rect{area = area, uv = uv, color = {1, 0.85, 0.3, 1}, more = {1, 0.7 * s, 0, 0}})
	}
}
