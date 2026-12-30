package main

import "../engine/environment"
import "../engine/gpu"
import "../engine/planet"
import "../engine/profile"
import "../engine/render"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/info"
import "core:time"
import "vendor:sdl3"

// Measures the same moving pictures with every way to make edges and to scale up, at several sizes, and writes what it
// found as JSON. The camera moves by frames, not by the clock, so every run draws the same pictures. Nothing is
// shown on a screen: frames follow each other as fast as they can, so their rate is not bound to a display.

SUITE_FRAMES :: 300

@(private = "file")
Mode :: struct {
	name:     string,
	aa:       render.Anti_Aliasing,
	upscaler: string,
	scale:    f32,
}

@(private = "file")
MODES := [?]Mode {
	{"native, no anti-aliasing", .Off, "", 1},
	{"native, temporal", .Temporal, "", 1},
	{"own temporal upscaling", .Temporal, "", 0.67},
	{"MetalFX Spatial", .Temporal, "MetalFX Spatial", 0.67},
	{"MetalFX Temporal", .Temporal, "MetalFX Temporal", 0.67},
}

Path :: enum {
	Walk,   // 2 m above the ground, 4 m/s, looking around
	Flight, // 60 m above the ground, 40 m/s
	Turn,   // a full turn on the spot
}

@(private = "file")
Pass_Time :: struct {
	name:        string,
	median, p95: f64,
}

@(private = "file")
Result :: struct {
	mode, path:                              string,
	output, inside:                          [2]int,
	trees, grass, rocks:                     int, // around the camera at the start
	frames:                                  int,
	fps, fps_low:                            f64, // average, and of the slowest hundredth of the frames
	frame, frame_p95, frame_p99:             f64, // ms from frame to frame
	gpu, gpu_p95, gpu_p99:                   f64,
	cpu, cpu_p95, cpu_p99:                   f64, // work, without waiting
	shadows, temporal, post:                 f64, // medians of what belongs together
	draw_calls:                              f64,
	terrain_triangles, plant_triangles, plants: int, // drawn, median along the path
	left_out:                                int, // plants there was no room for
	memory, memory_metal:                    f64, // highest, MB: what the engine made, and all that Metal holds
	start:                                   f64, // seconds to make the renderer, with its shaders
	passes:                                  []Pass_Time,
}

@(private = "file")
Machine :: struct {
	gpu:                    string,
	families:               []string,
	unified_memory:         bool,
	memory_gb, working_set_gb: f64,
	system, display:        string,
	profile_build:          bool,
	note:                   string,
	results:                [dynamic]Result,
}

// Where the camera is in a frame of a path.
path_camera :: proc(path: Path, start: Fly_Camera, frame: int, ground: ^planet.Ground) -> render.Camera {
	c := start
	t := f64(frame) / 60
	direction := linalg.normalize(c.position)
	height, speed, yaw := 2.0, 4.0, 0.0
	c.pitch = math.to_radians(f64(-3))
	switch path {
	case .Walk:   yaw = 35 * math.sin(t * 0.9)
	case .Flight: height, speed, c.pitch = 60, 40, math.to_radians(f64(-12))
	case .Turn:   speed, yaw = 0, t * 360 / (f64(SUITE_FRAMES) / 60)
	}
	direction = linalg.normalize(direction + c.heading * (speed * t / render.EARTH_RADIUS))
	c.position = direction * (ground_radius(ground, direction, true) + height)
	basis := camera_basis(&c) // keeps the heading level
	if yaw != 0 {
		turn(&c, math.to_radians(yaw))
		basis = camera_basis(&c)
	}
	return basis
}

// One percent of the slowest frames, as a rate.
@(private = "file")
slow_rate :: proc(sorted: []f64) -> f64 {
	n := max(1, len(sorted) / 100)
	return 1000 * f64(n) / max(math.sum(sorted[len(sorted) - n:]), 1e-6)
}

@(private = "file")
at_share :: proc(sorted: []f64, share: f64) -> f64 {
	return len(sorted) == 0 ? 0 : sorted[min(int(f64(len(sorted)) * share), len(sorted) - 1)]
}

@(private = "file")
measure :: proc(o: Options, settings: render.Settings, env: environment.Environment, anchor: [3]f64, mode: Mode, path: Path, size: [2]int) -> (out: Result, ok: bool) {
	settings := settings
	settings.anti_aliasing, settings.upscaler, settings.render_scale = mode.aa, mode.upscaler, mode.scale
	began := time.tick_now()
	r := new(render.Renderer)
	defer free(r)
	render.init(r, settings, env, anchor) or_return
	defer render.destroy(r)
	out.start = time.duration_seconds(time.tick_since(began))
	if mode.upscaler != "" && r.settings.upscaler != mode.upscaler do return
	ground := render.make_ground(settings)
	start := make_camera(o, &ground)
	target := gpu.create_texture({label = "output", width = size.x, height = size.y, format = .BGRA8, usage = {.Target}})
	defer gpu.destroy_texture(&target)

	draw :: proc(r: ^render.Renderer, camera: render.Camera, target: gpu.Texture) {
		gpu.autorelease_scope()
		profile.begin_frame()
		gpu.begin_frame()
		environment.advance(&r.env.clock, 1.0 / 60)
		render.render(r, camera, target)
		gpu.end_frame()
	}
	// Let everything load, and every pipeline be made.
	first := path_camera(path, start, 0, &ground)
	for i in 0 ..< 900 {
		draw(r, first, target)
		if i > 60 && r.terrain.planet.pending == 0 && len(r.terrain.planet.new_tiles) == 0 && render.scatter_pending(r) == 0 && render.shadows_pending(r) == 0 do break
	}
	count := render.scatter_count(r, first.position)
	profile.reset(0)
	peak, peak_metal := 0, 0
	for i in 0 ..< SUITE_FRAMES {
		draw(r, path_camera(path, start, i, &ground), target)
		if i % 10 == 0 {
			sum := 0
			for m in gpu.memory() do sum += m.bytes
			peak, peak_metal = max(peak, sum), max(peak_metal, gpu.allocated())
		}
	}
	profile.begin_frame() // ends the last one
	gpu.wait_idle()
	for _ in 0 ..< gpu.FRAMES_IN_FLIGHT { // collects the results of the last frames
		gpu.begin_frame()
		gpu.end_frame()
	}
	gpu.wait_idle()

	walls, gpus, cpus, shadows, temporal, post := make([dynamic]f64, context.temp_allocator), make([dynamic]f64, context.temp_allocator), make([dynamic]f64, context.temp_allocator), make([dynamic]f64, context.temp_allocator), make([dynamic]f64, context.temp_allocator), make([dynamic]f64, context.temp_allocator)
	calls := make([dynamic]f64, context.temp_allocator)
	for &f in profile.state.frames {
		if f.index == 0 || f.end == 0 || !f.gpu_ready do continue
		append(&walls, profile.wall_ms(&f))
		append(&gpus, profile.gpu_ms(&f))
		append(&cpus, profile.cpu_ms(&f))
		sums: [3]f64
		for s in f.spans[:f.span_count] {
			ms := f64(s.end - s.begin) / 1e6
			switch {
			case strings.contains(s.name, "shadow"): sums[0] += ms
			case s.name == "motion", s.name == "resolve", s.name == "upscale": sums[1] += ms
			case s.name == "post", s.name == "glare", s.name == "exposure", s.name == "color table", s.name == "show": sums[2] += ms
			}
		}
		append(&shadows, sums[0])
		append(&temporal, sums[1])
		append(&post, sums[2])
		for c in f.counters[:f.counter_count] do if c.name == "draw calls" do append(&calls, c.value)
	}
	if len(walls) == 0 do return
	total := math.sum(walls[:])
	for list in ([]^[dynamic]f64{&walls, &gpus, &cpus, &shadows, &temporal, &post, &calls}) do slice.sort(list[:])
	out.mode, out.path = mode.name, strings.clone(fmt.tprint(path))
	out.output, out.inside = size, {r.scene.desc.width, r.scene.desc.height}
	out.trees, out.rocks, out.grass = count.standing[.Trees], count.standing[.Shrubs], count.standing[.Herbs]
	out.frames = len(walls)
	out.fps, out.fps_low = 1000 * f64(len(walls)) / total, slow_rate(walls[:])
	out.frame, out.frame_p95, out.frame_p99 = at_share(walls[:], 0.5), at_share(walls[:], 0.95), at_share(walls[:], 0.99)
	out.gpu, out.gpu_p95, out.gpu_p99 = at_share(gpus[:], 0.5), at_share(gpus[:], 0.95), at_share(gpus[:], 0.99)
	out.cpu, out.cpu_p95, out.cpu_p99 = at_share(cpus[:], 0.5), at_share(cpus[:], 0.95), at_share(cpus[:], 0.99)
	out.shadows, out.temporal, out.post = at_share(shadows[:], 0.5), at_share(temporal[:], 0.5), at_share(post[:], 0.5)
	out.draw_calls = at_share(calls[:], 0.5)
	out.memory, out.memory_metal = f64(peak) / 1e6, f64(peak_metal) / 1e6
	passes := make([dynamic]Pass_Time)
	for row in profile.summarize() do if row.key.source == .GPU do append(&passes, Pass_Time{strings.clone(row.key.name), row.median, row.p95})
	out.passes = passes[:]

	// Counting copies buffers, so it comes after the clock has stopped: the same path once more, at a few places.
	ground_triangles, plant_triangles, plants: [dynamic; 6]int
	for k in 0 ..< 6 {
		frame := k * (SUITE_FRAMES - 1) / 5
		camera := path_camera(path, start, frame, &ground)
		for _ in 0 ..< 60 {
			draw(r, camera, target)
			if render.scatter_pending(r) == 0 && r.terrain.planet.pending == 0 do break
		}
		n := render.scatter_count(r, camera.position)
		append(&ground_triangles, render.terrain_triangles(r))
		append(&plant_triangles, n.triangles)
		append(&plants, n.drawn)
		out.left_out = max(out.left_out, n.lost)
	}
	for list in ([][]int{ground_triangles[:], plant_triangles[:], plants[:]}) do slice.sort(list)
	out.terrain_triangles, out.plant_triangles, out.plants = ground_triangles[3], plant_triangles[3], plants[3]
	return out, true
}

describe_machine :: proc() -> (m: Machine) {
	d := gpu.device_info()
	m.gpu, m.families, m.unified_memory, m.working_set_gb = d.name, d.families, d.unified, f64(d.working_set) / (1 << 30)
	if total, _, _, _, ok := info.ram_stats(); ok do m.memory_gb = f64(total) / (1 << 30)
	if v, ok := info.os_version(context.allocator); ok do m.system = v.full
	m.display = "unknown"
	if sdl3.Init({.VIDEO}) {
		if mode := sdl3.GetDesktopDisplayMode(sdl3.GetPrimaryDisplay()); mode != nil {
			w, h := f32(mode.w) * mode.pixel_density, f32(mode.h) * mode.pixel_density
			m.display = fmt.aprintf("%.0fx%.0f, %.0f Hz", w, h, mode.refresh_rate)
		}
	}
	m.profile_build = profile.ENABLED
	return
}

// `sizes` and `trees` are lists with commas; an empty one takes the usual.
run_suite :: proc(o: Options, settings: render.Settings, env: environment.Environment, anchor: [3]f64) -> bool {
	m := describe_machine()
	m.note = o.forest > 0 ? "The forest is made up by a program (engine/forest), to load the engine. It says nothing about a forest made by artists." : "Bare ground and sky, no plants."
	fmt.printfln("%s, %v, %.0f GB (%.1f GB advised), %s, display %s", m.gpu, m.families, m.memory_gb, m.working_set_gb, m.system, m.display)
	fmt.println(m.note)
	sizes := make([dynamic][2]int, context.temp_allocator)
	rest := o.suite_sizes != "" ? o.suite_sizes : "1280x720,1920x1080,2560x1440"
	for part in strings.split_iterator(&rest, ",") {
		w, _, h := strings.partition(part, "x")
		size := [2]int{number(w), number(h)}
		if size.x < 64 || size.y < 64 {
			fmt.eprintfln("--suite-sizes needs sizes such as 1920x1080, not \"%s\"", part)
			return false
		}
		append(&sizes, size)
	}
	fmt.printfln("%-26s %-6s %-9s %-9s %6s %6s %7s %7s %7s %7s %7s %7s %6s %7s %7s", "", "path", "output", "inside", "fps", "1% low", "frame", "95%", "99%", "GPU", "95%", "99%", "CPU", "plants", "MB")
	for size in sizes do for path in Path {
		if o.suite_path != "" && !strings.equal_fold(o.suite_path, fmt.tprint(path)) do continue
		for mode in MODES {
			if o.suite_mode != "" && !strings.contains(strings.to_lower(mode.name, context.temp_allocator), strings.to_lower(o.suite_mode, context.temp_allocator)) do continue
			n, ok := measure(o, settings, env, anchor, mode, path, size)
			if !ok {
				fmt.printfln("%-26s not available here", mode.name)
				continue
			}
			append(&m.results, n)
			fmt.printfln("%-26s %-6s %-9s %-9s %6.1f %6.1f %7.2f %7.2f %7.2f %7.2f %7.2f %7.2f %6.2f %7d %7.0f", n.mode, n.path,
				fmt.tprintf("%dx%d", n.output.x, n.output.y), fmt.tprintf("%dx%d", n.inside.x, n.inside.y),
				n.fps, n.fps_low, n.frame, n.frame_p95, n.frame_p99, n.gpu, n.gpu_p95, n.gpu_p99, n.cpu, n.plants, n.memory)
		}
	}
	if o.suite != "" {
		data, err := json.marshal(m, {pretty = true}, context.temp_allocator)
		if err != nil || os.write_entire_file(o.suite, data) != nil {
			fmt.eprintln("cannot write", o.suite)
			return false
		}
	}
	return len(m.results) > 0
}

@(private = "file")
number :: proc(text: string) -> (n: int) {
	for c in text {
		if c < '0' || c > '9' do return 0
		n = n * 10 + int(c - '0')
	}
	return
}
