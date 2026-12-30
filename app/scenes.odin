package main

import "../engine/material"
import "../engine/planet"
import "../engine/render"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"

// Places to look at materials and to measure them. Everything in them is made from numbers; none of it is scanned.

Material_Scene :: enum {
	None,
	Gallery,    // a ball, or a sheet, of every material
	Cliff,      // large rocks that fill the picture
	Vegetation, // bushes of leaves with holes, that bend in the wind
	Wet,        // what water changes, in the rain
	Decals,     // paint and stains on a wall, a rock and the ground
	Stress,     // very many bodies, every one with numbers of its own
	Pictures,   // an alley of balls with as many different pictures as there are folders in --picture-folders
}

Scenes :: struct {
	things:    render.Things,
	materials: render.Materials,
}

scenes_end :: proc(s: ^Scenes) {
	render.destroy_things(&s.things)
	render.close_materials(&s.materials)
}

// Names of all materials in a folder, or only of those that can cover a body.
all_materials :: proc(folder: string, decals := true) -> []string {
	files, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	out := make([dynamic]string, context.temp_allocator)
	if err == nil do for f in files do if strings.has_suffix(f.name, ".json") && f.name != "shared.json" {
		if !decals {
			text, _ := os.read_entire_file(fmt.tprintf("%s/%s", folder, f.name), context.temp_allocator)
			if strings.contains(string(text), `"Model": "Decal"`) do continue
		}
		append(&out, strings.clone(f.name[:len(f.name) - 5], context.temp_allocator))
	}
	slice.sort(out[:])
	return out[:]
}

scenes_start :: proc(s: ^Scenes, scene: Material_Scene, only: string, camera: ^Fly_Camera, ground: ^planet.Ground, terrain: bool, whole_textures := false, picture_folders := "", pages := render.DEFAULT_TEXTURES) -> (problem: string) {
	if problem = render.open_materials(&s.materials, "assets/materials", pages = pages, whole = whole_textures); problem != "" do return
	s.materials.watching = true
	view := camera_basis(camera)
	level := linalg.normalize(camera.heading)
	t := &s.things
	ball, sheet := render.add_ball(t, 96), render.add_sheet(t, {1, 1}, 12, 12)
	// Stands upright on the ground at a place given in metres ahead, to the right and up.
	put :: proc(s: ^Scenes, camera: ^Fly_Camera, ground: ^planet.Ground, terrain: bool, view: render.Camera, level: [3]f64, mesh, material: int, ahead, right, high, size: f64, turn := 0.0, even := false) -> ^render.Body {
		d := linalg.normalize(camera.position + level * ahead + view.right * right)
		b := render.make_body(mesh, d * (ground_radius(ground, even ? linalg.normalize(camera.position) : d, terrain) + high), 0.5, 0.6)
		across := linalg.normalize(linalg.cross(view.right, d))
		x, y, z := linalg.cross(d, across), d, across
		upright := linalg.quaternion_from_matrix3(matrix[3, 3]f64{x.x, y.x, z.x, x.y, y.y, z.y, x.z, y.z, z.z})
		b.turn = linalg.quaternion_angle_axis_f64(turn, d) * upright
		b.size, b.material = size, material
		append(&s.things.bodies, b)
		return &s.things.bodies[len(s.things.bodies) - 1]
	}
	use :: proc(s: ^Scenes, name: string, problem: ^string) -> int {
		n, wrong := render.use_material(&s.materials, name)
		if wrong != "" do problem^ = wrong
		return n
	}
	names := only != "" ? strings.split(only, ",", context.temp_allocator) : all_materials("assets/materials", false)
	switch scene {
	case .None:
	case .Gallery, .Wet: // hang in the air, so that the ground hides nothing
		if scene == .Wet && only == "" do names = {"dry_soil", "wet_mud", "sandy_beach", "wet_sand", "rocky_cliff", "rough_concrete", "weathered_brick", "natural_wood", "varnished_wood", "rusted_metal", "mossy_rock", "leather"}
		columns := max(1, int(math.ceil(math.sqrt(f64(len(names)) * 1.9))))
		rows := (len(names) + columns - 1) / columns
		wide := f64(columns) * 2.3
		back := wide * 0.6 + 1
		for name, i in names {
			x, y := i % columns, rows - 1 - i / columns
			number := use(s, name, &problem)
			flat_ := name == "two_sided_foliage"
			put(s, camera, ground, terrain, view, level, flat_ ? sheet : ball, number, back + f64(y) * 0.6, (f64(x) - f64(columns - 1) / 2) * 2.3, flat_ ? 1.2 + f64(y) * 2.3 : 1.25 + f64(y) * 2.3, flat_ ? 2 : 1, even = true)
		}
	case .Cliff:
		kinds := [4]int{use(s, "rocky_cliff", &problem), use(s, "mossy_rock", &problem), use(s, "weathered_stone", &problem), use(s, "snowy_rock", &problem)}
		for i in 0 ..< 90 {
			a, b := math.mod(f64(i) * 0.618034, 1), math.mod(f64(i) * 0.754878, 1)
			row := i / 18
			put(s, camera, ground, terrain, view, level, ball, kinds[i * 7 % 4], 24 + f64(row) * 5 + b * 4, (a - 0.5) * 70, f64(row) * 5 - 1, 4 + b * 3, a * 6)
		}
	case .Vegetation:
		leaves, bark := use(s, "two_sided_foliage", &problem), use(s, "bark", &problem)
		bushes := [3]int{add_bush(t, 90, 1), add_bush(t, 90, 2), add_bush(t, 90, 3)}
		trunk := render.add_limb(t, 1.6, 0.07, 1)
		for i in 0 ..< 700 {
			row := i / 28
			a := math.mod(f64(i) * 0.618034, 1)
			ahead, right := 4 + f64(row) * 1.9 + a, (f64(i % 28) - 13.5) * 1.5 + a
			put(s, camera, ground, terrain, view, level, bushes[i % 3], leaves, ahead, right, 0, 0.8 + a * 0.7, a * 6)
			if i % 2 == 0 do put(s, camera, ground, terrain, view, level, trunk, bark, ahead, right, 0, 0.8 + a * 0.7)
		}
	case .Decals:
		concrete, rock := use(s, "rough_concrete", &problem), use(s, "rocky_cliff", &problem)
		paint, stain := use(s, "worn_paint", &problem), use(s, "rust_stain", &problem)
		wall := put(s, camera, ground, terrain, view, level, render.add_box(t, {7, 4, 0.4}), concrete, 9, -2, 2.2, 1, 0.3, even = true)^
		stone := put(s, camera, ground, terrain, view, level, ball, rock, 8, 4, 2, 1.5, even = true)^
		up := linalg.normalize(camera.position)
		out := linalg.quaternion_mul_vector3(wall.turn, [3]f64{0, 0, 1})
		if linalg.dot(out, level) > 0 do out = -out
		along := linalg.cross(up, out)
		append(&t.decals, render.make_decal(wall.place + out * 0.2 + along * 1.6 - up * 0.3, render.decal_turn(out, up), {2.4, 0.7, 0.5}, paint))
		for i in 0 ..< 4 do append(&t.decals, render.make_decal(wall.place + out * 0.2 - along * (0.4 + 0.8 * f64(i)) + up * 0.6, render.decal_turn(out, up), {0.7, 1.6 + 0.4 * f64(i % 2), 0.5}, stain))
		append(&t.decals, render.make_decal(stone.place, render.decal_turn(-level, up), {1.6, 0.8, 4}, paint))
		on_ground := linalg.normalize(camera.position + level * 26 + view.right * 6)
		append(&t.decals, render.make_decal(on_ground * ground_radius(ground, on_ground, terrain), render.decal_turn(on_ground, level), {12, 5, 4}, paint))
	case .Pictures:
		folders, err := os.read_all_directory_by_path(picture_folders, context.temp_allocator)
		if err != nil || len(folders) == 0 do return fmt.tprintf("--scene Pictures needs --picture-folders with folders of pictures in it (%q)", picture_folders)
		slice.sort_by(folders, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
		numbers := make([dynamic]int, context.temp_allocator)
		master := -1
		for f in folders do if f.type == .Directory {
			path := fmt.tprintf("%s/%s", picture_folders, f.name)
			if master < 0 {
				text := fmt.tprintf(PICTURE_GRAPH, path)
				if master, problem = material.make_master(&s.materials.set, "picture_set", text); problem != "" do return
			}
			n := material.make_instance(&s.materials.set, master, fmt.tprintf("picture_set_%s", f.name))
			material.change_parameter(&s.materials.set, n, "Pictures", {}, path)
			append(&numbers, n + 1)
		}
		if len(numbers) == 0 do return fmt.tprintf("there are no folders in %s", picture_folders)
		round := render.add_ball(t, 32)
		// Four on either side and three above each other, for 300 m.
		for i in 0 ..< 2400 {
			x, y, z := i % 8, i / 8 % 3, i / 24
			put(s, camera, ground, terrain, view, level, round, numbers[i * 37 % len(numbers)], 6 + f64(z) * 3, (f64(x) - 3.5) * 2.6 + (x < 4 ? -1.2 : 1.2), 1 + f64(y) * 2.6, 1.2, even = true)
		}
	case .Stress:
		// Instances of their own, so that thousands of numbers and all shaders are in use at once.
		numbers := make([dynamic]int, context.temp_allocator)
		for name in names {
			n := use(s, name, &problem)
			if n == 0 do continue
			append(&numbers, n)
			for k in 0 ..< 12 do append(&numbers, material.make_instance(&s.materials.set, n - 1, fmt.tprintf("%s_%d", name, k)) + 1)
		}
		small := render.add_ball(t, 24)
		for i in 0 ..< 6000 {
			if len(numbers) == 0 do break
			x, y, z := i % 40, i / 40 % 10, i / 400
			put(s, camera, ground, terrain, view, level, small, numbers[i * 131 % len(numbers)], 8 + f64(z) * 1.6, (f64(x) - 19.5) * 0.9, 0.5 + f64(y) * 0.9, 0.38, even = true)
		}
	}
	return
}

// One folder of pictures from three sides, two metres wide.
@(private = "file")
PICTURE_GRAPH :: `{{version: 1, nodes: [
	{{name: "look", kind: "Box_Look", at: [0, 0], set: {{Space: "Object"}}, in: {{Size: 2}}}},
	{{name: "pictures", kind: "Pictures", at: [200, 0], set: {{Name: "Pictures", Folder: "%s"}}, in: {{Look: "look.Look", Bump: 1}}}},
	{{name: "out", kind: "Output", at: [400, 0], in: {{Base_Color: "pictures.Color", Roughness: "pictures.Roughness", Normal: "pictures.Bump", Occlusion: "pictures.Occlusion"}}}},
]}}`

// How pages came and went while frames were counted.
Texture_Record :: struct {
	waiting: [dynamic]f32, // share of the pages that were seen and not there, of each frame that looked
	bytes:   [dynamic]f32,
	seen:    [dynamic]f32,
	coarser: [dynamic]f32,
	full:    [dynamic]f32,
	first:   render.Texture_Numbers,
	most:    f32,
}

texture_record :: proc(k: ^Texture_Record, m: ^render.Materials, begin := false) {
	n := &m.pages.numbers
	if begin do k.first = n^
	else {
		append(&k.waiting, n.seen > 0 ? f32(n.missing) / f32(n.seen) * 100 : 0)
		append(&k.bytes, f32(n.bytes) / 1e6)
		append(&k.seen, f32(n.seen))
		append(&k.coarser, n.coarser)
		append(&k.full, n.full * 100)
		k.most = max(k.most, n.bias)
	}
}

texture_report :: proc(k: ^Texture_Record, m: ^render.Materials) {
	line :: proc(name, unit: string, values: []f32) {
		v := slice.clone(values, context.temp_allocator)
		if len(v) == 0 do return
		slice.sort(v)
		at :: proc(v: []f32, share: f64) -> f32 { return v[min(int(f64(len(v)) * share), len(v) - 1)] }
		fmt.printfln("%-28s %8.2f %8.2f %8.2f %8.2f %s", name, at(v, 0.5), at(v, 0.95), at(v, 0.99), v[len(v) - 1], unit)
	}
	n := &m.pages.numbers
	fmt.printfln("%-28s %8s %8s %8s %8s", "pages of pictures", "median", "95%", "99%", "worst")
	line("seen", "", k.seen[:])
	line("seen but not there yet", "%", k.waiting[:])
	line("coarser than asked for", "mips, on average", k.coarser[:])
	line("places that are needed", "%", k.full[:])
	line("copied in a frame", "MB", k.bytes[:])
	line("from the wish to the copy", "ms (of the last 256)", n.latency[:min(n.latencies, len(n.latency))])
	places, used := 0, 0
	for c in m.pages.caches {
		places += len(c.slots)
		for s in c.slots do if s.page >= 0 do used += 1
	}
	fmt.printfln("%d pages came, %d wishes dropped, %d failed; %d of %d places in use; %.2f mips coarser at most", n.copied_all - k.first.copied_all, n.dropped - k.first.dropped, n.failed, used, places, k.most)
}

// Leaves around a stem, all of them the same sheet, turned every way.
@(private = "file")
add_bush :: proc(t: ^render.Things, leaves: int, seed: int) -> int {
	vertices := make([dynamic]render.Thing_Vertex, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	for i in 0 ..< leaves {
		f := math.mod(f32(i * seed) * 0.618034 + f32(seed) * 0.3, 1)
		high := 0.35 + 1.25 * f32(i) / f32(leaves)
		turn, tilt := f32(i) * 2.399963 + f32(seed), 0.2 + 1.1 * f
		out := [3]f32{math.cos(turn) * math.cos(tilt), math.sin(tilt), math.sin(turn) * math.cos(tilt)}
		side := [3]f32{-math.sin(turn), 0, math.cos(turn)}
		normal := linalg.normalize(linalg.cross(side, out))
		from := [3]f32{out.x, 0, out.z} * 0.25 * (1.2 - high * 0.5) + {0, high, 0}
		first := u32(len(vertices))
		for v in 0 ..= 2 do for u in 0 ..= 1 {
			uv := [2]f32{f32(u), f32(v) / 2}
			sink := uv.y * uv.y * 0.12
			append(&vertices, render.Thing_Vertex{place = from + out * uv.y * 0.42 + side * (uv.x - 0.5) * 0.42 - {0, sink, 0}, normal = render.pack_normal(normal), uv = {uv.x, 1 - uv.y}})
		}
		for k in 0 ..< u32(2) do append(&indices, first + k * 2, first + k * 2 + 1, first + k * 2 + 3, first + k * 2, first + k * 2 + 3, first + k * 2 + 2)
	}
	return render.add_mesh(t, vertices[:], indices[:])
}
