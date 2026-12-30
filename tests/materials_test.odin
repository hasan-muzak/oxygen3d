package tests

import "../engine/gpu"
import "../engine/material"
import "../engine/render"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import stbi "vendor:stb/image"

@(private = "file")
Bench :: struct {
	stage:     Stage,
	things:    render.Things,
	crowd:     render.Crowd,
	materials: render.Materials,
}

// Balls with materials side by side in front of the camera.
@(private = "file")
bench_start :: proc(t: ^testing.T, b: ^Bench, folder: string, names: []string, shaders := "shaders", cache := "build/materials") -> bool {
	if !testing.expect(t, start_gpu()) do return false
	if problem := render.open_materials(&b.materials, folder, shaders, cache); problem != "" {
		testing.expectf(t, false, "%s", problem)
		return false
	}
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.things, settings.materials = .Low, &b.things, &b.materials
	settings.anti_aliasing, settings.render_scale = .Off, 1
	ball := render.add_ball(&b.things)
	if !testing.expect(t, stage_start(&b.stage, settings, 640, 360, .Clear)) do return false
	for name, i in names {
		number, problem := render.use_material(&b.materials, name)
		testing.expectf(t, problem == "", "%s", problem)
		c := &b.stage.camera
		body := render.make_body(ball, c.position + c.forward * 6 + c.right * (f64(i) - f64(len(names) - 1) / 2) * 2.2, {0, 0, 1})
		body.material = number
		append(&b.things.bodies, body)
	}
	return true
}

@(private = "file")
bench_end :: proc(b: ^Bench) {
	stage_end(&b.stage)
	render.destroy_things(&b.things)
	render.close_materials(&b.materials)
}

// Draws until everything has arrived.
@(private = "file")
settle :: proc(t: ^testing.T, b: ^Bench) {
	start := time.tick_now()
	for i := 0; i < 8 || render.materials_pending(&b.materials) > 0; i += 1 {
		stage_draw(&b.stage, 1)
		if time.duration_seconds(time.tick_since(start)) > 30 {
			testing.expect(t, false, "materials never arrived")
			break
		}
	}
	stage_settle(&b.stage) // the ground behind them loads over several frames, too
	stage_draw(&b.stage, 4)
}

@(private = "file")
expect_fine :: proc(t: ^testing.T, m: ^render.Materials) {
	for g in m.groups do testing.expectf(t, g.problem == "", "%s: %s", m.set.materials[g.master].name, g.problem)
	for problem in render.picture_problems(m) do testing.expectf(t, false, "%s", problem)
}

// What the G-buffer holds in the middle of a ball: albedo and roughness.
@(private = "file")
seen :: proc(b: ^Bench, ball, of: int) -> (color: [3]f32, roughness: f32) {
	l := &b.stage.r.lighting
	w, h := l.colors.desc.width, l.colors.desc.height
	x := w / 2 + int((f32(ball) - f32(of - 1) / 2) * 2.2 / 6 / 0.5463 * f32(h) / 2)
	a, n := gpu.fetch_texture(l.colors, 4), gpu.fetch_texture(l.normals, 4)
	defer delete(a)
	defer delete(n)
	at := (h / 2 * w + x) * 4
	for i in 0 ..< 3 do color[i] = f32(a[at + i]) / 255 * f32(a[at + i]) / 255
	packed := (^u32)(&n[at])^
	return color, f32(packed >> 20 & 1023) / 1023
}

@(test)
materials_reach_the_picture :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	b: Bench
	if !bench_start(t, &b, "assets/materials", {"plain", "rocky_cliff", "ceramic"}) do return
	defer bench_end(&b)
	settle(t, &b)
	expect_fine(t, &b.materials)
	color, roughness := seen(&b, 0, 3)
	testing.expectf(t, abs(color.r - 0.8) < 0.02 && abs(roughness - 0.4) < 0.02, "plain: %v, roughness %v", color, roughness)
	color, _ = seen(&b, 2, 3)
	testing.expectf(t, abs(color.r - 0.78) < 0.02 && abs(color.b - 0.73) < 0.02, "ceramic: %v", color)
	testing.expect(t, b.stage.r.lighting.special)
	_ = os.make_directory("build/pictures")
	save_target(b.stage.target, "build/pictures/materials.ppm")

	// Numbers change without a shader being made.
	compiled := b.materials.compiler.compiled + b.materials.compiler.hits
	material.change_parameter(&b.materials.set, b.things.bodies[0].material - 1, "color", {0.1, 0.3, 0.1, 0})
	stage_draw(&b.stage, 5)
	color, _ = seen(&b, 0, 3)
	testing.expectf(t, abs(color.r - 0.1) < 0.02 && abs(color.g - 0.3) < 0.02, "changed: %v", color)
	testing.expect_value(t, b.materials.compiler.compiled + b.materials.compiler.hits, compiled)
}

@(private)
save_target :: proc(target: gpu.Texture, path: string) {
	gpu.wait_idle()
	w, h := target.desc.width, target.desc.height
	raw := make([]byte, w * h * 4)
	defer delete(raw)
	gpu.read_texture(target, raw, 4)
	out := make([dynamic]byte)
	defer delete(out)
	append(&out, fmt.tprintf("P6\n%d %d\n255\n", w, h))
	for i in 0 ..< w * h do append(&out, raw[i * 4 + 2], raw[i * 4 + 1], raw[i * 4])
	_ = os.write_entire_file(path, out[:])
}

// Where a material of the glass kind is drawn, and what is seen in its upper and lower half.
@(private = "file")
halves :: proc(b: ^Bench) -> (upper, lower: [3]f32) {
	w, h := b.stage.target.desc.width, b.stage.target.desc.height
	raw := make([]byte, w * h * 4)
	defer delete(raw)
	gpu.wait_idle()
	gpu.read_texture(b.stage.target, raw, 4)
	radius := f32(h) / 2 / 0.5463 / 6
	mean :: proc(raw: []byte, w, x, y: int) -> (sum: [3]f32) {
		for dy in -3 ..= 3 do for dx in -3 ..= 3 {
			at := ((y + dy) * w + x + dx) * 4
			sum += {f32(raw[at + 2]), f32(raw[at + 1]), f32(raw[at])} / 49
		}
		return
	}
	return mean(raw, w, w / 2, h / 2 - int(radius * 0.45)), mean(raw, w, w / 2, h / 2 + int(radius * 0.45))
}

// A ball of glass turns what is behind it upside down: blue sky below, land above.
@(test)
glass_turns_the_world_over :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	b: Bench
	if !bench_start(t, &b, "assets/materials", {"clear_glass"}) do return
	defer bench_end(&b)
	settle(t, &b)
	expect_fine(t, &b.materials)
	upper, lower := halves(&b)
	testing.expectf(t, lower.b > lower.r && lower.b - lower.r > upper.b - upper.r + 20, "above %v, below %v", upper, lower)
}

// Files are looked at every half second.
@(private = "file")
let_files_be_seen :: proc(t: ^testing.T, b: ^Bench) {
	stage_draw(&b.stage, 2, 0.6)
	settle(t, b)
}

@(private = "file")
write_text :: proc(t: ^testing.T, path, text: string) {
	testing.expectf(t, os.write_entire_file(path, transmute([]byte)text) == nil, "cannot write %s", path)
}

@(private = "file")
expect_color :: proc(t: ^testing.T, b: ^Bench, ball: int, red: f32, what: string, at := #caller_location) {
	color, _ := seen(b, ball, len(b.things.bodies))
	testing.expectf(t, abs(color.r - red) < 0.02, "%s: red is %v, not %v", what, color.r, red, loc = at)
}

// Files that change while the program runs reach the picture. Whatever is wrong in them is told, the last shader that
// worked stays until then, and the complaint goes away with the mistake.
@(test)
files_can_change_while_running :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	folder := fmt.tprintf("build/test_reload_%d", os.get_pid())
	os.remove_all(folder)
	defer os.remove_all(folder)
	shaders := fmt.tprintf("%s/shaders", folder)
	testing.expect(t, os.make_directory_all(shaders) == nil)
	files, err := os.read_all_directory_by_path("shaders", context.temp_allocator)
	testing.expect(t, err == nil)
	for f in files do if strings.has_suffix(f.name, ".slang") {
		text, wrong := os.read_entire_file(fmt.tprintf("shaders/%s", f.name), context.temp_allocator)
		testing.expect(t, wrong == nil)
		write_text(t, fmt.tprintf("%s/%s", shaders, f.name), string(text))
	}
	MASTER :: `{{version: 1, nodes: [
		{{name: "red", kind: "Number_Parameter", at: [0, 0], in: {{Value: %v}}}},
		{{name: "color", kind: "Join", at: [0, 0], in: {{X: "red.Out", Y: 0.1, Z: 0.1}}}},
		{{name: "out", kind: "Output", at: [0, 0], in: {{Base_Color: "color.%s", Roughness: 0.5}}}},
	]}}`
	master, child, library := fmt.tprintf("%s/master.json", folder), fmt.tprintf("%s/child.json", folder), fmt.tprintf("%s/material_library.slang", shaders)
	write_text(t, master, fmt.tprintf(MASTER, 0.8, "XYZ"))
	write_text(t, child, `{version: 1, parent: "master", parameters: {red: 0.4}}`)
	b: Bench
	if !bench_start(t, &b, folder, {"master", "child"}, shaders, fmt.tprintf("%s/cache", folder)) do return
	defer bench_end(&b)
	b.materials.watching = true
	let_files_be_seen(t, &b)
	expect_fine(t, &b.materials)
	expect_color(t, &b, 0, 0.8, "master")
	expect_color(t, &b, 1, 0.4, "child")
	g := &b.materials.groups[0]

	write_text(t, child, `{version: 1, parent: "master", parameters: {red: 0.55}}`)
	let_files_be_seen(t, &b)
	expect_color(t, &b, 1, 0.55, "child, changed")

	write_text(t, child, `{version: 1, parent: "master", parameters: {red: `)
	let_files_be_seen(t, &b)
	testing.expect(t, g.problem != "")
	expect_color(t, &b, 1, 0.55, "child, broken")
	write_text(t, child, `{version: 1, parent: "master", parameters: {red: 0.3}}`)
	let_files_be_seen(t, &b)
	testing.expectf(t, g.problem == "", "repaired, and still: %s", g.problem)
	expect_color(t, &b, 1, 0.3, "child, repaired")

	write_text(t, master, fmt.tprintf(MASTER, 0.8, "Nowhere"))
	let_files_be_seen(t, &b)
	testing.expect(t, g.problem != "")
	expect_color(t, &b, 0, 0.8, "master, broken")
	write_text(t, master, fmt.tprintf(MASTER, 0.6, "XYZ"))
	let_files_be_seen(t, &b)
	testing.expectf(t, g.problem == "", "repaired, and still: %s", g.problem)
	expect_color(t, &b, 0, 0.6, "master, repaired")

	// A function that is not there yet.
	write_text(t, master, `{version: 1, nodes: [
		{name: "late", kind: "Function", at: [0, 0], set: {File: "late"}},
		{name: "out", kind: "Output", at: [0, 0], in: {Base_Color: "late.color", Roughness: 0.5}},
	]}`)
	let_files_be_seen(t, &b)
	testing.expect(t, g.problem != "")
	expect_color(t, &b, 0, 0.6, "function missing")
	testing.expect(t, os.make_directory_all(fmt.tprintf("%s/functions", folder)) == nil)
	write_text(t, fmt.tprintf("%s/functions/late.json", folder), `{version: 1, nodes: [
		{name: "color", kind: "Function_Output", at: [0, 0], set: {Type: "Vec3"}, in: {Value: [0.25, 0.1, 0.1]}},
	]}`)
	let_files_be_seen(t, &b)
	testing.expectf(t, g.problem == "", "there, and still: %s", g.problem)
	expect_color(t, &b, 0, 0.25, "function there")
	write_text(t, master, fmt.tprintf(MASTER, 0.6, "XYZ"))
	let_files_be_seen(t, &b)

	// A shared file that does not compile.
	good, wrong := os.read_entire_file(library, context.temp_allocator)
	testing.expect(t, wrong == nil)
	shown := g.shown
	write_text(t, library, fmt.tprintf("%s\nfloat broken() {{ return nothing_like_this; }}\n", string(good)))
	let_files_be_seen(t, &b)
	testing.expectf(t, strings.contains(g.problem, "nothing_like_this"), "problem: %s", g.problem)
	testing.expect(t, g.shown == shown)
	expect_color(t, &b, 0, 0.6, "library broken")
	compiled := b.materials.compiler.compiled
	write_text(t, library, string(good))
	let_files_be_seen(t, &b)
	testing.expectf(t, g.problem == "", "repaired, and still: %s", g.problem)
	testing.expect_value(t, b.materials.compiler.compiled, compiled) // all of it was in the cache
	expect_color(t, &b, 0, 0.6, "library repaired")
}

// A picture that is not there is told, and grey takes its place. It is used as soon as it is there.
@(test)
missing_pictures_are_grey :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	folder := fmt.tprintf("build/test_missing_%d", os.get_pid())
	os.remove_all(folder)
	defer os.remove_all(folder)
	testing.expect(t, os.make_directory_all(folder) == nil)
	picture := fmt.tprintf("%s/late.png", folder)
	write_text(t, fmt.tprintf("%s/one.json", folder), fmt.tprintf(`{{version: 1, nodes: [
		{{name: "picture", kind: "Picture", at: [0, 0], set: {{File: "%s"}}}},
		{{name: "out", kind: "Output", at: [0, 0], in: {{Base_Color: "picture.RGB", Roughness: 0.5}}}},
	]}}`, picture))
	b: Bench
	if !bench_start(t, &b, folder, {"one"}) do return
	defer bench_end(&b)
	b.materials.watching = true
	let_files_be_seen(t, &b)
	testing.expect_value(t, len(render.picture_problems(&b.materials)), 1)
	color, _ := seen(&b, 0, 1)
	testing.expectf(t, color.r > 0.05 && abs(color.r - color.g) < 0.02 && abs(color.r - color.b) < 0.02, "grey: %v", color)

	pixels := make([][3]u8, 64 * 64)
	defer delete(pixels)
	for &p in pixels do p = {188, 0, 0} // half of the light, as sRGB has it
	testing.expect(t, stbi.write_png(fmt.ctprintf("%s", picture), 64, 64, 3, raw_data(pixels), 64 * 3) != 0)
	let_files_be_seen(t, &b)
	for problem in render.picture_problems(&b.materials) do testing.expectf(t, false, "there, and still: %s", problem)
	color, _ = seen(&b, 0, 1)
	testing.expectf(t, abs(color.r - 0.503) < 0.02 && color.g < 0.01, "red: %v", color)
}

@(private = "file")
round_mesh :: proc() -> (v: [dynamic]render.Thing_Vertex, n: [dynamic]u32) {
	W, H :: 48, 24
	for j in 0 ..= H do for i in 0 ..= W {
		a, b := f32(i % W) / W * 2 * math.PI, f32(j) / H * math.PI
		d := [3]f32{math.sin(b) * math.cos(a), math.cos(b), math.sin(b) * math.sin(a)}
		append(&v, render.Thing_Vertex{place = d, normal = render.pack_normal(d), uv = {f32(i) / W, f32(j) / H}})
		k := u32(j * (W + 1) + i)
		if i < W && j < H do append(&n, k, k + 1, k + W + 2, k, k + W + 2, k + W + 1)
	}
	return
}

// The same shape with the same material looks the same, whether it is a thing of its own or a member of a crowd.
@(test)
crowds_wear_the_same_materials :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	b: Bench
	names := [?]string{"marble", "brushed_steel", "two_sided_foliage", "rocky_cliff", "emissive_crystal"}
	problem := render.open_materials(&b.materials, "assets/materials")
	testing.expectf(t, problem == "", "%s", problem)
	b.crowd = render.make_crowd()
	defer {
		stage_end(&b.stage)
		render.destroy_things(&b.things)
		render.destroy_crowd(&b.crowd)
		render.close_materials(&b.materials)
	}
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.things, settings.materials, settings.crowd = .Low, &b.things, &b.materials, &b.crowd
	settings.anti_aliasing, settings.render_scale = .Off, 1
	v, n := round_mesh()
	defer delete(v)
	defer delete(n)
	mesh := render.add_mesh(&b.things, v[:], n[:])
	members: [len(names)]render.Member
	places: [len(names)][3]f64
	if !testing.expect(t, stage_start(&b.stage, settings, 640, 360, .Clear)) do return
	c := &b.stage.camera
	away := c.position - c.forward * 300
	for name, i in names {
		number: int
		number, problem = render.use_material(&b.materials, name)
		testing.expectf(t, problem == "", "%s", problem)
		places[i] = c.position + c.forward * 9 + c.right * (f64(i) - f64(len(names) - 1) / 2) * 2.3
		body := render.make_body(mesh, places[i], {0, 0, 1})
		body.material = number
		append(&b.things.bodies, body)
		shape := render.add_crowd_shape(&b.crowd, {{v[:], n[:], 0}}) // a shape has one shader
		members[i] = render.add_member(&b.crowd, {shape = shape, place = away, turn = body.turn, stretch = 1, color = body.color, roughness = body.roughness, material = number, flags = {.Moves}})
	}
	settle(t, &b)
	expect_fine(t, &b.materials)
	take :: proc(b: ^Bench) -> []byte {
		stage_draw(&b.stage, 4, 0)
		gpu.wait_idle()
		raw := make([]byte, b.stage.target.desc.width * b.stage.target.desc.height * 4)
		gpu.read_texture(b.stage.target, raw, 4)
		return raw
	}
	_ = os.make_directory("build/pictures")
	things := take(&b)
	defer delete(things)
	save_target(b.stage.target, "build/pictures/material_things.ppm")
	for i in 0 ..< len(names) {
		b.things.bodies[i].place = away
		render.move_member(&b.crowd, members[i], places[i], b.things.bodies[i].turn, 1)
	}
	settle(t, &b) // its shaders are asked for when it is seen
	crowd := take(&b)
	defer delete(crowd)
	save_target(b.stage.target, "build/pictures/material_crowd.ppm")
	testing.expect_value(t, b.crowd.problem, "")
	for i in 0 ..< len(names) {
		b.things.bodies[i].place = places[i]
		render.move_member(&b.crowd, members[i], away, b.things.bodies[i].turn, 1)
	}
	again := take(&b)
	defer delete(again)
	apart, noise := 0, 0
	for k in 0 ..< len(things) {
		apart += abs(int(things[k]) - int(crowd[k])) > 6 ? 1 : 0
		noise += abs(int(things[k]) - int(again[k])) > 6 ? 1 : 0
	}
	fmt.printfln("different numbers: %d of %d; with the same things again: %d", apart, len(things), noise)
	testing.expectf(t, apart < len(things) / 1000, "%d of %d numbers differ; %d for the same things again", apart, len(things), noise)
}

// Where a body changes from the near shader to the far one, both look about the same.
@(test)
far_materials_look_like_near_ones :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	b: Bench
	names := [?]string{"rocky_cliff", "mossy_rock", "bark", "weathered_brick", "natural_wood", "leather", "rusted_metal", "marble", "grass_ground", "dry_soil"}
	if !bench_start(t, &b, "assets/materials", names[:]) do return
	defer bench_end(&b)
	settle(t, &b)
	// So far away that the shader would change here.
	c := &b.stage.camera
	away := 1.0
	for away < 1000 && b.stage.r.look_scale / away > f64(b.materials.groups[0].far_size) do away *= 1.01
	for &body, i in b.things.bodies {
		body.place = c.position + c.forward * away + c.right * (f64(i) - f64(len(names) - 1) / 2) * 2.2
		body.jumped = true
	}
	take :: proc(t: ^testing.T, b: ^Bench, size: f32) -> []byte {
		for &g in b.materials.groups do g.far_size = size
		settle(t, b)
		stage_draw(&b.stage, 4, 0)
		return gpu.fetch_texture(b.stage.r.lighting.colors, 4)
	}
	near := take(t, &b, 0)
	defer delete(near)
	far := take(t, &b, 1e9)
	defer delete(far)
	expect_fine(t, &b.materials)
	w, h := b.stage.r.lighting.colors.desc.width, b.stage.r.lighting.colors.desc.height
	step, radius := 2.2 / away / 0.5463 * f64(h) / 2, 1 / away / 0.5463 * f64(h) / 2
	for name, i in names {
		x, y := f64(w) / 2 + (f64(i) - f64(len(names) - 1) / 2) * step, f64(h) / 2
		sum: [2][3]f64
		apart, n := 0.0, 0.0
		for py in int(y - radius) ..= int(y + radius) do for px in int(x - radius) ..= int(x + radius) {
			if math.hypot(f64(px) + 0.5 - x, f64(py) + 0.5 - y) > radius * 0.9 do continue
			for k in 0 ..< 3 {
				p, q := f64(near[(py * w + px) * 4 + k]) / 255, f64(far[(py * w + px) * 4 + k]) / 255
				sum[0][k] += p
				sum[1][k] += q
				apart += abs(p - q) / 3
			}
			n += 1
		}
		mean := (sum[1] - sum[0]) / n
		log.infof("%s: %.0f pixels, each %.4f apart, all together %.4f", name, n, apart / n, mean)
		testing.expectf(t, n > 100, "%s: only %.0f pixels", name, n)
		testing.expectf(t, max(abs(mean.x), abs(mean.y), abs(mean.z)) < 0.02 && apart / n < 0.04, "%s: %.4f for each pixel, %.4f all together", name, apart / n, mean)
	}
}

// A member that is stretched or turned inside out looks like a thing that was made in that shape.
@(test)
stretched_members_keep_their_material :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	folder := fmt.tprintf("build/test_stretched_%d", os.get_pid())
	defer os.remove_all(folder)
	testing.expect(t, os.make_directory_all(folder) == nil)
	TEXT :: `{version: 1, nodes: [
		{name: "place", kind: "World_Place"}, {name: "noise", kind: "Noise", in: {Place: "place.Out", Scale: 3}},
		{name: "high", kind: "Multiply", in: {A: "noise.Out", B: 0.05}}, {name: "bump", kind: "Bump_From_Height", in: {Height: "high.Out", Strength: 1}},
		{name: "color", kind: "Lerp", in: {A: [0.7, 0.2, 0.1], B: [0.1, 0.3, 0.7], Share: "noise.Out"}},
		{name: "out", kind: "Output", in: {Base_Color: "color.Out", Roughness: 0.4, Normal: "bump.Bump"}},
	]}`
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/bumps.json", folder), transmute([]byte)string(TEXT)) == nil)
	b: Bench
	problem := render.open_materials(&b.materials, folder)
	testing.expectf(t, problem == "", "%s", problem)
	b.crowd = render.make_crowd()
	defer {
		stage_end(&b.stage)
		render.destroy_things(&b.things)
		render.destroy_crowd(&b.crowd)
		render.close_materials(&b.materials)
	}
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.things, settings.materials, settings.crowd = .Low, &b.things, &b.materials, &b.crowd
	settings.anti_aliasing, settings.render_scale = .Off, 1
	if !testing.expect(t, stage_start(&b.stage, settings, 640, 360, .Clear)) do return
	number: int
	number, problem = render.use_material(&b.materials, "bumps")
	testing.expectf(t, problem == "", "%s", problem)
	v, n := round_mesh()
	defer delete(v)
	defer delete(n)
	shape := render.add_crowd_shape(&b.crowd, {{v[:], n[:], 0}})
	c := &b.stage.camera
	away := c.position - c.forward * 300
	stretches := [?][3]f64{{1, 1, 1}, {1.5, 0.5, 0.8}, {-1, 1, 1}, {0.6, -1.4, 0.9}}
	members: [len(stretches)]render.Member
	places: [len(stretches)][3]f64
	for s, i in stretches {
		// The same shape, made that way.
		made, order := make([]render.Thing_Vertex, len(v)), make([]u32, len(n))
		defer delete(made)
		defer delete(order)
		f := [3]f32{f32(s.x), f32(s.y), f32(s.z)}
		for p, k in v {
			made[k] = p
			made[k].place = p.place * f
			made[k].normal = render.pack_normal(linalg.normalize(p.place / f)) // the round one is a ball around 0
		}
		copy(order, n[:])
		if s.x * s.y * s.z < 0 do for k := 0; k < len(order); k += 3 do order[k], order[k + 1] = order[k + 1], order[k]
		places[i] = c.position + c.forward * 8 + c.right * (f64(i) - f64(len(stretches) - 1) / 2) * 2.7
		body := render.make_body(render.add_mesh(&b.things, made, order), places[i], {0, 0, 1})
		body.material = number
		append(&b.things.bodies, body)
		members[i] = render.add_member(&b.crowd, {shape = shape, place = away, turn = body.turn, stretch = s, color = body.color, roughness = body.roughness, material = number, flags = {.Moves}})
	}
	// The ground behind them has to be there as well. With shaders from the cache nothing else would wait for it.
	stage_settle(&b.stage)
	pictures: [2][2][]byte
	defer for p in pictures do for q in p do delete(q)
	for &p, round in pictures {
		if round == 1 do for i in 0 ..< len(stretches) {
			b.things.bodies[i].place = away
			render.move_member(&b.crowd, members[i], places[i], b.things.bodies[i].turn, stretches[i])
		}
		settle(t, &b)
		stage_draw(&b.stage, 4, 0)
		p = {gpu.fetch_texture(b.stage.r.lighting.colors, 4), gpu.fetch_texture(b.stage.r.lighting.normals, 4)}
		save_target(b.stage.target, fmt.tprintf("build/pictures/stretched_%d.ppm", round))
	}
	expect_fine(t, &b.materials)
	testing.expect_value(t, b.crowd.problem, "")
	apart := 0
	for i := 0; i < len(pictures[0][0]); i += 4 {
		one, other := (^u32)(&pictures[0][1][i])^, (^u32)(&pictures[1][1][i])^
		off := max(abs(int(one & 1023) - int(other & 1023)), abs(int(one >> 10 & 1023) - int(other >> 10 & 1023)))
		for k in 0 ..< 3 do off = max(off, 4 * abs(int(pictures[0][0][i + k]) - int(pictures[1][0][i + k])))
		if off > 24 do apart += 1
	}
	log.infof("%d of %d pixels differ", apart, len(pictures[0][0]) / 4)
	testing.expectf(t, apart < len(pictures[0][0]) / 4 / 1000, "%d pixels differ", apart)
}
