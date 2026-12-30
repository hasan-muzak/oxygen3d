package tests

import "../engine/gpu"
import "../engine/overlay"
import "../engine/render"
import "../engine/texture"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"
import "core:time"
import stbi "vendor:stb/image"

// Pictures in pages, on the GPU. All of them change slowly from pixel to pixel, so that a blurred one is nearly the same as
// a sharp one, while a page in the wrong place, or of another picture, stands out.

@(private = "file")
Pages_Bench :: struct {
	stage:     Stage,
	things:    render.Things,
	materials: render.Materials,
}

@(private = "file")
SIZES := [4][2]int{{1024, 1024}, {1024, 256}, {128, 128}, {256, 2048}}

@(private = "file")
make_pictures :: proc(t: ^testing.T, folder: string) {
	os.remove_all(folder)
	testing.expect(t, os.make_directory_all(folder) == nil)
	for size, k in SIZES {
		pixels := make([][3]u8, size.x * size.y)
		defer delete(pixels)
		for y in 0 ..< size.y do for x in 0 ..< size.x {
			u, v := f64(x) / f64(size.x) * 2 * math.PI, f64(y) / f64(size.y) * 2 * math.PI
			a, b := 0.5 + 0.5 * math.sin(2 * u + f64(k)), 0.5 + 0.5 * math.cos(v + math.sin(u))
			p := [3]f64{60 + 60 * a, 60 + 60 * b, 60 + 30 * a + 30 * b}
			if k < 3 do p[k] += 110
			pixels[y * size.x + x] = {u8(p.x), u8(p.y), u8(p.z)}
		}
		testing.expect(t, stbi.write_png(fmt.ctprintf("%s/%d.png", folder, k), i32(size.x), i32(size.y), 3, raw_data(pixels), auto_cast (size.x * 3)) != 0)
		text := fmt.tprintf(`{{version: 1, nodes: [
			{{name: "picture", kind: "Picture", at: [0, 0], set: {{File: "%s/%d.png"}}}},
			{{name: "out", kind: "Output", at: [0, 0], in: {{Base_Color: "picture.RGB", Roughness: 0.5}}}},
		]}}`, folder, k)
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/m%d.json", folder, k), text) == nil)
	}
}

@(private = "file")
pages_start :: proc(t: ^testing.T, b: ^Pages_Bench, folder: string, pages := render.DEFAULT_TEXTURES, whole := false) -> bool {
	if !testing.expect(t, start_gpu()) do return false
	pages := pages
	pages.cache = fmt.tprintf("%s/cooked", folder)
	// Shaders of its own, so that they are always compiled while frames go by, as in the first start of a program.
	if problem := render.open_materials(&b.materials, folder, cache = fmt.tprintf("%s/shaders", folder), pages = pages, whole = whole); problem != "" {
		testing.expectf(t, false, "%s", problem)
		return false
	}
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.things, settings.materials = .Low, &b.things, &b.materials
	settings.anti_aliasing, settings.render_scale = .Off, 1
	ball := render.add_ball(&b.things, 96)
	if !testing.expect(t, stage_start(&b.stage, settings, 640, 360, .Clear)) do return false
	for _, i in SIZES {
		number, problem := render.use_material(&b.materials, fmt.tprintf("m%d", i))
		testing.expectf(t, problem == "", "%s", problem)
		body := render.make_body(ball, b.stage.camera.position, {0, 0, 1})
		body.material = number
		append(&b.things.bodies, body)
	}
	show_ball(b, 0, 3)
	return true
}

@(private = "file")
pages_end :: proc(b: ^Pages_Bench) {
	stage_end(&b.stage)
	render.destroy_things(&b.things)
	render.close_materials(&b.materials)
}

// Only one of them, `away` radii before the camera. The others stand behind it.
@(private = "file")
show_ball :: proc(b: ^Pages_Bench, ball: int, away: f64) {
	c := &b.stage.camera
	for &body, i in b.things.bodies {
		body.place = c.position + c.forward * (i == ball ? away : -20 - 3 * f64(i))
		body.jumped = true
	}
}

@(private = "file")
pages_settle :: proc(t: ^testing.T, b: ^Pages_Bench) {
	start := time.tick_now()
	for i := 0; i < 8 || render.materials_pending(&b.materials) > 0; i += 1 {
		stage_draw(&b.stage, 1, 0)
		if time.duration_seconds(time.tick_since(start)) > 20 {
			testing.expect(t, false, "pictures never arrived")
			break
		}
	}
	stage_draw(&b.stage, 1, 0)
}

@(private = "file")
colors_of :: proc(b: ^Pages_Bench) -> []byte { return gpu.fetch_texture(b.stage.r.lighting.colors, 4) }


@(private = "file")
VIEWS := [?]f64{1.15, 1.6, 4, 12, 40, 150}

// Read page by page, a picture looks as it does when all of it lies in one texture: near and far, square or not.
@(test)
pages_look_like_whole_pictures :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	folder := fmt.tprintf("build/test_whole_%d", os.get_pid())
	defer os.remove_all(folder)
	make_pictures(t, folder)
	taken: [2][len(SIZES)][len(VIEWS)][]byte
	defer for a in taken do for c in a do for p in c do delete(p)
	for whole in 0 ..< 2 {
		b: Pages_Bench
		if !pages_start(t, &b, folder, whole = whole == 1) do return
		defer pages_end(&b)
		for ball in 0 ..< len(SIZES) do for away, i in VIEWS {
			show_ball(&b, ball, away)
			pages_settle(t, &b)
			taken[whole][ball][i] = colors_of(&b)
		}
		for problem in render.picture_problems(&b.materials) do testing.expectf(t, false, "%s", problem)
	}
	for ball in 0 ..< len(SIZES) do for away, i in VIEWS {
		mean, share := difference(taken[0][ball][i], taken[1][ball][i], 6)
		log.infof("picture of %v, %.2f away: %.3f of 255 apart, %.4f %% by more than 6", SIZES[ball], away, mean, share * 100)
		testing.expectf(t, mean < 1.5 && share < 0.001, "picture of %v, %.2f away: %.3f of 255 apart, %.3f %% by more than 6", SIZES[ball], away, mean, share * 100)
	}
}

// With far fewer places than pages, and a camera that jumps, there is always something of the right picture to see.
@(test)
a_small_cache_never_shows_holes :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	folder := fmt.tprintf("build/test_small_%d", os.get_pid())
	defer os.remove_all(folder)
	make_pictures(t, folder)
	truth: [len(SIZES)][]byte
	defer for p in truth do delete(p)
	AWAY :: 1.15
	for small in 0 ..< 2 {
		b: Pages_Bench
		pages := render.DEFAULT_TEXTURES
		if small == 1 do pages.limit, pages.per_frame = 24, 3
		if !pages_start(t, &b, folder, pages) do return
		defer pages_end(&b)
		pages_settle(t, &b)
		for round in 0 ..< (small == 1 ? 12 : 1) do for ball in 0 ..< len(SIZES) {
			show_ball(&b, ball, AWAY)
			if small == 0 {
				pages_settle(t, &b)
				truth[ball] = colors_of(&b)
				continue
			}
			for look in 0 ..< 4 {
				stage_draw(&b.stage, look * 2 + 1, 0)
				now := colors_of(&b)
				defer delete(now)
				_, share := difference(now, truth[ball], 24)
				if !testing.expectf(t, share < 0.002, "round %d, picture %d, look %d: %.2f %% of the pixels are wrong", round, ball, look, share * 100) do return
			}
		}
		if small == 1 {
			c := &b.materials.pages.caches[1]
			used, pinned := texture.occupied(c)
			log.infof("%d of %d places used, %d for good; %d pages came, %d went, %d found no place; %.2f mips coarser", used, len(c.slots), pinned, c.filled, c.evicted, c.refused, b.materials.pages.numbers.bias)
			testing.expect(t, c.evicted > 0 && pinned == len(SIZES))
			// What is seen does not fit, so all of it becomes coarser. With nothing to see it becomes finer again.
			show_ball(&b, 0, 1.15)
			stage_draw(&b.stage, 200, 0)
			testing.expect(t, b.materials.pages.numbers.bias > 0)
			show_ball(&b, -1, 0)
			stage_draw(&b.stage, 1200, 0)
			testing.expect_value(t, b.materials.pages.numbers.bias, 0)
		}
	}
}

// A page that cannot be read is told, and a coarser one goes on standing in for it.
@(test)
damaged_pages_do_no_harm :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	folder := fmt.tprintf("build/test_damaged_%d", os.get_pid())
	defer os.remove_all(folder)
	make_pictures(t, folder)
	truth: []byte
	defer delete(truth)
	for damaged in 0 ..< 2 {
		if damaged == 1 {
			name := texture.cooked_name(fmt.tprintf("%s/cooked", folder), fmt.tprintf("%s/0.png", folder), .Picture)
			f, problem := texture.open_file(name)
			testing.expectf(t, problem == "", "%s", problem)
			h := f.header
			texture.close_file(&f)
			data, err := os.read_entire_file(name, context.allocator)
			defer delete(data)
			testing.expect(t, err == nil)
			// All but the last two, so all that is seen from nearby.
			for page in 0 ..< int(h.pages) - 2 do data[int(h.start) + page * int(h.page_bytes) + 5000] ~= 255
			testing.expect(t, os.write_entire_file(name, data) == nil)
		}
		b: Pages_Bench
		if !pages_start(t, &b, folder) do return
		defer pages_end(&b)
		show_ball(&b, 0, 1.6)
		pages_settle(t, &b)
		if damaged == 0 {
			truth = colors_of(&b)
			continue
		}
		now := colors_of(&b)
		defer delete(now)
		_, share := difference(now, truth, 24)
		testing.expectf(t, share < 0.002, "%.2f %% of the pixels are wrong", share * 100)
		testing.expect(t, b.materials.pages.numbers.failed > 0)
		testing.expect_value(t, len(render.picture_problems(&b.materials)), 1)
	}
}

// The layers of the ground, too, look in pages as they do when all of them lies in memory.
@(test)
ground_in_pages_looks_like_whole_pictures :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !os.exists("assets/ground/meadow") || !testing.expect(t, start_gpu()) do return
	pages: render.Textures
	settings := render.DEFAULT_TEXTURES
	settings.cache = "build/test_ground"
	render.open_textures(&pages, settings)
	taken: [2][]byte
	defer for p in taken do delete(p)
	means: [2][render.MAX_LAYERS][3]f32
	for whole in 0 ..< 2 {
		material, problem := render.load_material("assets/ground/material.json", whole == 1 ? nil : &pages)
		if !testing.expect(t, problem == "", problem) do break
		defer render.destroy_material(&material)
		for l, i in material.layers do means[whole][i] = l.average.rgb
		s: Stage
		look := render.DEFAULT_SETTINGS
		look.quality, look.material, look.weather, look.render_scale = .Low, &material, false, 1
		if !testing.expect(t, stage_start(&s, look, 640, 360, .Clear)) do break
		defer stage_end(&s)
		stage_settle(&s)
		stage_draw(&s, 32, 0) // one side and one corner by chance in every frame
		gpu.wait_idle()
		taken[whole] = gpu.fetch_texture(s.target, 4)
		if whole == 0 {
			n := pages.numbers
			testing.expect(t, n.seen > 20 && n.failed == 0 && n.missing * 20 < n.seen)
		}
	}
	gpu.wait_idle()
	render.close_textures(&pages)
	for a, i in means[0] do for k in 0 ..< 3 do testing.expectf(t, abs(a[k] - means[1][i][k]) < 0.004, "mean of layer %d: %v and %v", i, a, means[1][i])
	if taken[0] == nil || taken[1] == nil do return
	mean, share := difference(taken[0], taken[1], 24)
	log.infof("ground: %.3f of 255 apart, %.3f %% by more than 24", mean, share * 100)
	testing.expectf(t, mean < 2.5 && share < 0.01, "ground: %.3f of 255 apart, %.3f %% by more than 24", mean, share * 100)
}

// The panel throws the pages out and the views show it: all is sharp, then nothing is, then all is again.
@(test)
views_show_which_pages_are_missing :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !os.exists("assets/ground/meadow") || !testing.expect(t, start_gpu()) do return
	pages: render.Textures
	settings := render.DEFAULT_TEXTURES
	settings.cache = "build/test_ground"
	render.open_textures(&pages, settings)
	defer render.close_textures(&pages)
	material, problem := render.load_material("assets/ground/material.json", &pages)
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_material(&material)
	s: Stage
	look := render.DEFAULT_SETTINGS
	look.quality, look.material, look.weather, look.scatter = .Low, &material, false, false
	if !testing.expect(t, stage_start(&s, look, 1280, 720, .Clear)) do return
	defer stage_end(&s)
	defer gpu.wait_idle()
	stage_look(&s, 0, -40)
	stage_settle(&s)
	o := new(overlay.Overlay)
	defer free(o)
	if !testing.expect(t, overlay.init(o, 1)) do return
	h := Hand{&s, o}
	// Share of the pixels on the right, beside the panel, that are as sharp as they should be.
	green :: proc(h: ^Hand) -> (share: f64) {
		for _ in 0 ..< 30 do hand_frame(h)
		p := stage_picture(h.s)
		defer delete(p)
		n := 0
		for y in 360 ..< 700 do for x in 700 ..< 1260 {
			c := p[y * 1280 + x]
			n += 1
			if c[1] > c[0] && c[1] > c[2] do share += 1
		}
		return share / f64(n)
	}
	o.picture.visible = true
	for _ in 0 ..< 3 do hand_frame(&h)
	testing.expect(t, click(&h, "Textures and memory"), "no such section")
	testing.expect(t, click(&h, "Picture_Sharpness"), "no such view")
	testing.expect(t, s.r.debug == .Picture_Sharpness)
	before := green(&h)
	seen := stage_picture(&s)
	defer delete(seen)
	save_ppm(&s, seen, "view_panel")
	pages.frozen = true
	render.forget_pages(&pages)
	gone := green(&h)
	pages.frozen = false
	again := green(&h)
	log.infof("sharp: %.1f %%, %.1f %% without pages, %.1f %% again", before * 100, gone * 100, again * 100)
	testing.expectf(t, before > 0.95 && gone < 0.3 && again > 0.95, "sharp: %.3f, %.3f without pages, %.3f again", before, gone, again)
	for v in render.PICTURE_VIEWS[0] ..= render.PICTURE_VIEWS[1] {
		p := stage_view(&s, v)
		defer delete(p)
		save_ppm(&s, p, fmt.tprintf("view_%v", v))
		lit := part_of(p, 1280, 400, 400, 900, 700)
		testing.expectf(t, lit > 0.03, "%v is dark: %.3f", v, lit)
	}
}

// Two nodes that know of pages: one tells how much of a picture is there, the other reads it coarser, which needs fewer.
@(test)
nodes_know_what_is_in_memory :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !os.exists("assets/ground/rock") do return
	folder := fmt.tprintf("build/test_nodes_%d", os.get_pid())
	defer os.remove_all(folder)
	make_pictures(t, folder)
	for mips, k in ([2]int{0, 3}) {
		text := fmt.tprintf(`{{version: 1, nodes: [
			{{name: "uv", kind: "UV", at: [0, 0], in: {{Scale: 4}}}},
			{{name: "look", kind: "Coarser_Look", at: [0, 0], in: {{Look: "uv.Out", Mips: %d}}}},
			{{name: "state", kind: "Picture_State", at: [0, 0], in: {{Look: "look.Look"}}, set: {{Folder: "assets/ground/rock"}}}},
			{{name: "part", kind: "Multiply", at: [0, 0], in: {{A: "state.Coarser", B: 0.2}}}},
			{{name: "color", kind: "Join", at: [0, 0], in: {{X: "state.There", Y: "part.Out", Z: 0}}}},
			{{name: "out", kind: "Output", at: [0, 0], in: {{Base_Color: "color.XYZ", Roughness: 0.5}}}},
		]}}`, mips)
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/m%d.json", folder, k), text) == nil)
	}
	b: Pages_Bench
	if !pages_start(t, &b, folder) do return
	defer pages_end(&b)
	middle :: proc(b: ^Pages_Bench) -> [3]f64 {
		c := colors_of(b)
		defer delete(c)
		at := (180 * 640 + 320) * 4
		v: [3]f64
		for &x, i in v do x = math.pow(f64(c[at + i]) / 255, 2)
		return v
	}
	seen: [2]int
	p := b.materials.pages
	for k in 0 ..< 2 {
		show_ball(&b, k, 1.6)
		pages_settle(t, &b)
		seen[k] = p.numbers.seen
		v := middle(&b)
		testing.expectf(t, v[0] > 0.95 && v[1] < 0.02, "material %d, all there: %v", k, v)
	}
	log.infof("%d pages seen, %d three mips coarser", seen[0], seen[1])
	testing.expectf(t, seen[1] * 3 < seen[0], "%d pages seen, %d three mips coarser", seen[0], seen[1])
	show_ball(&b, 0, 1.6)
	pages_settle(t, &b)
	p.frozen = true
	render.forget_pages(p)
	stage_draw(&b.stage, 10, 0)
	v := middle(&b)
	testing.expectf(t, v[0] > 0.95 && v[1] > 0.15, "only the coarsest there: %v", v)
}

// The pools follow a limit for all memory: they shrink when it does, the picture stays whole, and they grow again.
@(test)
pictures_give_way_when_memory_is_short :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	folder := fmt.tprintf("build/test_memory_%d", os.get_pid())
	defer os.remove_all(folder)
	make_pictures(t, folder)
	b: Pages_Bench
	if !pages_start(t, &b, folder) do return
	defer pages_end(&b)
	p, r := b.materials.pages, b.stage.r
	AWAY :: 1.6
	truth: [len(SIZES)][]byte
	defer for x in truth do delete(x)
	for ball in 0 ..< len(SIZES) {
		show_ball(&b, ball, AWAY)
		pages_settle(t, &b)
		truth[ball] = colors_of(&b)
	}
	render.grow_pools(p, {3, 2, 0})
	stage_draw(&b.stage, 30, 0)
	look :: proc(t: ^testing.T, b: ^Pages_Bench, truth: [][]byte, what: string) {
		for ball in 0 ..< len(SIZES) {
			show_ball(b, ball, AWAY)
			pages_settle(t, b)
			now := colors_of(b)
			defer delete(now)
			_, share := difference(now, truth[ball], 24)
			testing.expectf(t, share < 0.002, "%s, picture %d: %.2f %% of the pixels are wrong", what, ball, share * 100)
		}
	}
	testing.expect_value(t, p.layers, [3]int{3, 2, 0})
	look(t, &b, truth[:], "after growing")
	r.settings.memory_budget = r.memory.total - 30_000_000
	stage_draw(&b.stage, 60, 0)
	testing.expectf(t, p.layers[0] + p.layers[1] < 5 && r.memory.over == 0 && r.memory.total <= r.memory.limit, "%v layers, %d of %d bytes", p.layers, r.memory.total, r.memory.limit)
	look(t, &b, truth[:], "with less memory")
	r.settings.memory_budget = 1_000_000 // cannot be
	stage_draw(&b.stage, 60, 0)
	testing.expect(t, p.layers == {1, 1, 0} && r.memory.over > 0)
	look(t, &b, truth[:], "with none")
}

// Pages are asked for from where the camera will be: a point must land where it does for a camera that has gone on.
@(test)
looking_ahead_is_where_the_camera_goes :: proc(t: ^testing.T) {
	seen_by :: proc(c: render.Camera) -> matrix[4, 4]f32 {
		x, y, f := c.right, c.up, c.forward
		return {f32(x.x), f32(x.y), f32(x.z), 0, f32(y.x), f32(y.y), f32(y.z), 0, 0, 0, 0, 0.1, f32(f.x), f32(f.y), f32(f.z), 0}
	}
	at :: proc(i: int) -> (c: render.Camera) {
		turn := linalg.quaternion_angle_axis_f64(f64(i) * 0.004, linalg.normalize([3]f64{0.3, 1, 0.2}))
		c.right, c.up, c.forward = linalg.mul(turn, [3]f64{1, 0, 0}), linalg.mul(turn, [3]f64{0, 1, 0}), linalg.mul(turn, [3]f64{0, 0, 1})
		c.position, c.fov_y = {6.4e6 + f64(i) * 0.3, 1000, f64(i) * 0.2}, 1
		return
	}
	r := new(render.Renderer, context.temp_allocator)
	r.camera, r.step = at(0), 1.0 / 60
	now, later := at(1), at(16)
	k := render.Frame_Constants{view_proj = seen_by(now)}
	testing.expect(t, render.look_ahead(r, &k, now, 0.25))
	for p in ([][3]f64{{5, 2, 30}, {-20, 1, 12}, {3, -8, 80}}) {
		world := now.position + p
		a := now.position - world
		q := world - later.position
		guess := k.view_proj * [4]f32{f32(-a.x), f32(-a.y), f32(-a.z), 1}
		truth := seen_by(later) * [4]f32{f32(q.x), f32(q.y), f32(q.z), 1}
		testing.expectf(t, linalg.length(guess - truth) < 0.01, "%v instead of %v", guess, truth)
	}
	still := render.Frame_Constants{}
	r.camera = now
	testing.expect(t, !render.look_ahead(r, &still, now, 0.25))
}

// A picture of light, sixteen times as bright as another and shown at a sixteenth, looks like that other one.
@(test)
light_looks_like_other_pictures :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	folder := fmt.tprintf("build/test_light_%d", os.get_pid())
	defer os.remove_all(folder)
	make_pictures(t, folder)
	N :: 1024
	w, h, n: i32
	raw := stbi.load(fmt.ctprintf("%s/0.png", folder), &w, &h, &n, 3)
	if !testing.expect(t, raw != nil && w == N && h == N) do return
	defer stbi.image_free(raw)
	light := make([]f32, N * N * 3)
	defer delete(light)
	for &v, i in light {
		s := f32(raw[i]) / 255
		v = 16 * (s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4))
	}
	testing.expect(t, stbi.write_hdr(fmt.ctprintf("%s/1.hdr", folder), N, N, 3, raw_data(light)) != 0)
	text := fmt.tprintf(`{{version: 1, nodes: [
		{{name: "picture", kind: "Picture", at: [0, 0], set: {{File: "%s/1.hdr"}}}},
		{{name: "less", kind: "Multiply", at: [0, 0], in: {{A: "picture.RGB", B: [0.0625, 0.0625, 0.0625]}}}},
		{{name: "out", kind: "Output", at: [0, 0], in: {{Base_Color: "less.Out", Roughness: 0.5}}}},
	]}}`, folder)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/m1.json", folder), text) == nil)
	b: Pages_Bench
	if !pages_start(t, &b, folder) do return
	defer pages_end(&b)
	for away in VIEWS {
		taken: [2][]byte
		defer for p in taken do delete(p)
		for ball in 0 ..< 2 {
			show_ball(&b, ball, away)
			pages_settle(t, &b)
			taken[ball] = colors_of(&b)
		}
		mean, share := difference(taken[0], taken[1], 6)
		log.infof("%.2f away: %.3f of 255 apart, %.4f %% by more than 6", away, mean, share * 100)
		// 0.5 of it is the file, whose writer rounds everything down.
		testing.expectf(t, mean < 1.8 && share < 0.001, "%.2f away: %.3f of 255 apart, %.3f %% by more than 6", away, mean, share * 100)
	}
	for problem in render.picture_problems(&b.materials) do testing.expectf(t, false, "%s", problem)
	p := b.materials.pages
	testing.expect(t, p.layers[2] == 1 && len(p.caches[2].spaces) == 1, "light has no pool of its own")
}
