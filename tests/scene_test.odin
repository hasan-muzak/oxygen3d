package tests

import "../engine/environment"
import "../engine/gpu"
import "../engine/planet"
import "../engine/render"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"

// Scenes that come out the same every time, and ways to compare pictures. The forest of the demo world is not in the
// repository, so plants are made up here: stems with crossed cards full of holes, the worst case for every filter.

@(private)
PLANT_TEXTURE :: 2048

// One layer of leaves with holes and one of bark, written the way tools/models.py does.
make_plants :: proc() -> (m: render.Models, problem: string) {
	context.allocator = runtime.default_allocator()
	folder := "build/models/plants"
	for path in ([?]string{"build/models", folder}) do _ = os.make_directory(path)
	Vertex :: struct {
		place:   [3]f32,
		normal:  [2]i16,
		uv, uv2: [2]f32,
	}
	#assert(size_of(Vertex) == 32)
	vertices: [dynamic]Vertex
	indices: [dynamic]u32
	defer delete(vertices)
	defer delete(indices)
	card :: proc(vertices: ^[dynamic]Vertex, indices: ^[dynamic]u32, middle, along, up: [3]f32, repeat: f32) {
		n := linalg.normalize(linalg.cross(along, up))
		n /= abs(n.x) + abs(n.y) + abs(n.z)
		p := n.xz
		if n.y < 0 do p = {(1 - abs(n.z)) * (n.x >= 0 ? 1 : -1), (1 - abs(n.x)) * (n.z >= 0 ? 1 : -1)}
		first := u32(len(vertices))
		for c in ([4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}) {
			uv := (c * 0.5 + 0.5) * repeat
			append(vertices, Vertex{middle + along * c.x + up * c.y, {i16(p.x * 32767), i16(p.y * 32767)}, uv, uv})
		}
		for i in ([6]u32{0, 1, 2, 0, 2, 3}) do append(indices, first + i)
	}
	// A stem of two crossed boards, 0.2 m wide and 3 m high.
	for i in 0 ..< 2 {
		s, c := math.sincos(f32(i) * math.PI / 2)
		card(&vertices, &indices, {0, 1.5, 0}, {c * 0.1, 0, s * 0.1}, {0, 1.5, 0}, 1)
	}
	stem := len(indices)
	for i in 0 ..< 14 {
		s, c := math.sincos(f32(i) * 2.4)
		card(&vertices, &indices, {c * 0.8, 2.2 + 0.25 * f32(i), s * 0.8}, {-s * 1.2, 0.1, c * 1.2}, {c * 0.2, 0.7, s * 0.2}, 0.5)
	}
	mesh := make([]byte, len(vertices) * 32 + len(indices) * 4)
	defer delete(mesh)
	runtime.mem_copy(raw_data(mesh), raw_data(vertices), len(vertices) * 32)
	runtime.mem_copy(raw_data(mesh[len(vertices) * 32:]), raw_data(indices), len(indices) * 4)
	_ = os.write_entire_file(fmt.tprintf("%s/mesh.bin", folder), mesh)

	// Compressed blocks of a single colour.
	pictures :: proc(leaf, bark: [3]u32, holes: bool) -> []byte {
		out: [dynamic]byte
		for layer in 0 ..< 2 do for mip := uint(0); PLANT_TEXTURE >> mip > 0; mip += 1 {
			n := max(1, (PLANT_TEXTURE >> mip) / 4)
			for y in 0 ..< n do for x in 0 ..< n {
				k := layer == 0 ? leaf : bark
				// A checker of holes 64 pixels wide, exact in every mip that can show it. In the others, alpha is
				// the cutoff, which draws half of the pixels: as much as there is of the leaves.
				first, second, picks := u8(255), u8(0), u64(0)
				if wide := 64 >> mip; holes && layer == 0 {
					if wide == 0 do first = 128
					else do for k in 0 ..< 16 {
						px, py := x * 4 + k % 4, y * 4 + k / 4
						if (px / wide + py / wide) % 2 == 1 do picks |= 1 << uint(k * 3)
					}
				}
				light := u32((x * 7 + y * 13) % 5) * 2
				c := u16((k.r + light) << 11 | (k.g + 2 * light) << 5 | (k.b + light))
				append(&out, first, second)
				for k in 0 ..< uint(6) do append(&out, u8(picks >> (k * 8)))
				append(&out, u8(c), u8(c >> 8), u8(c), u8(c >> 8), 0, 0, 0, 0)
			}
		}
		return out[:]
	}
	colors, details := pictures({9, 26, 6}, {14, 24, 8}, true), pictures({28, 32, 18}, {28, 32, 24}, false)
	// The alpha of the details is a slope; the middle is flat.
	for i := 0; i < len(details); i += 16 do details[i], details[i + 1] = 128, 128
	defer delete(colors)
	defer delete(details)
	_ = os.write_entire_file(fmt.tprintf("%s/colors.bc3", folder), colors)
	_ = os.write_entire_file(fmt.tprintf("%s/details.bc3", folder), details)
	set := fmt.tprintf(`{{"size": 2048, "layers": 2, "vertices": %d, "indices": %d, "models": [{{"name": "plant", "height": 6, "width": 2, "levels": [{{"height": 0.001, "parts": [` +
		`{{"first": 0, "count": %d, "layer": 1, "second": -1, "cutoff": 0}}, {{"first": %d, "count": %d, "layer": 0, "second": -1, "cutoff": 0.5}}]}}]}}]}}`,
		len(vertices), len(indices), stem, stem, len(indices) - stem)
	_ = os.write_entire_file(fmt.tprintf("%s/models.json", folder), transmute([]byte)set)
	_ = os.write_entire_file(fmt.tprintf("%s.json", folder), transmute([]byte)string(
		`{"spread": [{"model": "plant", "grid": "trees", "share": 0.10, "scale": [0.7, 1.2]}, {"model": "plant", "grid": "shrubs", "share": 0.10, "scale": [0.15, 0.4]}]}`))
	return render.load_models(fmt.tprintf("%s.json", folder))
}

// A clear or cloudy noon on a plain near the equator, with a fixed exposure, so that pictures can be compared.
Stage :: struct {
	r:      ^render.Renderer,
	target: gpu.Texture,
	camera: render.Camera,
	place:  [3]f64,
}

stage_start :: proc(s: ^Stage, settings: render.Settings, width, height: int, preset := environment.Preset.Fair, hours := 9.0, wind := 0.0, rough := 9.0) -> bool {
	env := environment.DEFAULT
	env.latitude, env.longitude, env.clock.utc_offset, env.clock.hours, env.clock.speed = 0, 0, 0, hours, 0
	env.weather.mode, env.weather.chosen, env.weather.transition = .Chosen, environment.PRESETS[preset], 0
	env.weather.chosen.wind = wind
	env.exposure.metering, env.exposure.ev = .Manual, 14
	s.place = dry_place(rough)
	s.r = new(render.Renderer)
	render.init(s.r, settings, env, s.place) or_return
	s.target = gpu.create_texture({label = "test output", width = width, height = height, format = .BGRA8, usage = {.Target}, cpu_read = true})
	ground := render.make_ground(settings)
	s.camera = {position = s.place * (render.EARTH_RADIUS + render.surface_height(&ground, s.place * render.EARTH_RADIUS) + 4), fov_y = 1}
	stage_look(s, 0, 0)
	return true
}

// Land where plants grow, near the equator, that rises or falls by about `wanted` metres within 80.
@(private)
dry_place :: proc(wanted: f64) -> [3]f64 {
	best, found := f64(1e30), [3]f64{1, 0, 0}
	for i in 0 ..< 400 {
		a := f64(i) * 0.61803 * 2 * math.PI
		d := linalg.normalize([3]f64{math.cos(a), math.sin(a), 0.1})
		h := planet.ground_height(&earth, d)
		if h < 60 || h > 900 do continue
		rough := 0.0
		for k in 0 ..< 8 {
			b := f64(k) * math.PI / 4
			rough = max(rough, abs(planet.ground_height(&earth, d + [3]f64{-math.sin(a) * math.cos(b), math.cos(a) * math.cos(b), math.sin(b)} * (80 / RADIUS)) - h))
		}
		if abs(rough - wanted) < best do best, found = abs(rough - wanted), d
	}
	return found
}

stage_end :: proc(s: ^Stage) {
	if s.r != nil do render.destroy(s.r)
	free(s.r)
	gpu.destroy_texture(&s.target)
	s^ = {}
}

// Turns to a heading and a pitch, in degrees.
stage_look :: proc(s: ^Stage, yaw, pitch: f64) {
	y, p := math.to_radians(yaw), math.to_radians(pitch)
	up := linalg.normalize(s.camera.position)
	east := linalg.normalize(linalg.cross([3]f64{0, 0, 1}, up))
	north := linalg.cross(up, east)
	level := north * math.cos(y) + east * math.sin(y)
	s.camera.forward = level * math.cos(p) + up * math.sin(p)
	s.camera.right = linalg.normalize(linalg.cross(level, up))
	s.camera.up = linalg.cross(s.camera.right, s.camera.forward)
}

stage_draw :: proc(s: ^Stage, frames: int, dt := 1.0 / 60) {
	for _ in 0 ..< frames {
		gpu.autorelease_scope()
		gpu.begin_frame()
		render.render(s.r, s.camera, s.target, dt)
		gpu.end_frame()
	}
}

// Everything that loads over several frames has arrived.
stage_settle :: proc(s: ^Stage) {
	for i in 0 ..< 400 {
		stage_draw(s, 1, 0)
		p := &s.r.terrain.planet
		if i > 60 && p.pending == 0 && len(p.new_tiles) == 0 && render.scatter_pending(s.r) == 0 && render.shadows_pending(s.r) == 0 && render.pictures_pending(s.r) + render.mips_pending(s.r) == 0 do return
	}
}

stage_picture :: proc(s: ^Stage) -> [][4]u8 {
	gpu.wait_idle()
	pixels := make([][4]u8, s.target.desc.width * s.target.desc.height)
	gpu.read_texture(s.target, ([^]byte)(raw_data(pixels))[:len(pixels) * 4], 4)
	return pixels
}

// The same instant with sixteen samples for every pixel and no filter over time: what every filter tries to reach.
// `fine` was started with the same settings except for four times the size and Anti_Aliasing.Off.
stage_truth :: proc(s, fine: ^Stage) -> [][4]u8 {
	N :: 4
	fine.camera = s.camera
	fine.r.seconds = s.r.seconds
	stage_settle(fine)
	many := stage_picture(fine)
	defer delete(many)
	w, h := s.target.desc.width, s.target.desc.height
	out := make([][4]u8, w * h)
	for y in 0 ..< h do for x in 0 ..< w {
		sum: [4]f64 // of light, not of what the screen makes of it
		for j in 0 ..< N do for i in 0 ..< N {
			p := many[(y * N + j) * w * N + x * N + i]
			for c in 0 ..< 4 do sum[c] += math.pow(f64(p[c]) / 255, 2.2)
		}
		for c in 0 ..< 4 do out[y * w + x][c] = u8(math.pow(sum[c] / (N * N), 1 / 2.2) * 255 + 0.5)
	}
	return out
}

// How alike two pictures are, in decibels: 30 is visibly different, 40 hardly.
likeness :: proc(a, b: [][4]u8) -> f64 {
	sum := 0.0
	for x, i in a do for c in 0 ..< 3 {
		d := f64(x[c]) - f64(b[i][c])
		sum += d * d
	}
	return 10 * math.log10(255 * 255 / max(sum / f64(len(a) * 3), 1e-6))
}

// Mean brightness from 0 to 1.
brightness :: proc(a: [][4]u8) -> f64 {
	sum := 0.0
	for x in a do sum += 0.0722 * f64(x[0]) + 0.7152 * f64(x[1]) + 0.2126 * f64(x[2])
	return sum / f64(len(a)) / 255
}

// Saves a picture as PPM, which needs no library, to look at when a test fails.
save_ppm :: proc(s: ^Stage, pixels: [][4]u8, name: string) {
	out := make([dynamic]byte, 0, len(pixels) * 3 + 32)
	defer delete(out)
	append(&out, fmt.tprintf("P6 %d %d 255\n", s.target.desc.width, s.target.desc.height))
	for x in pixels do append(&out, x[2], x[1], x[0])
	_ = os.write_entire_file(fmt.tprintf("build/%s.ppm", name), out[:])
}

// One frame with something drawn over it.
gpu_frame :: proc(s: ^Stage, over: proc(data: rawptr), data: rawptr) {
	gpu.autorelease_scope()
	gpu.begin_frame()
	render.render(s.r, s.camera, s.target, 1.0 / 60)
	over(data)
	gpu.end_frame()
}
