package main

import "../engine/environment"
import "../engine/gpu"
import "../engine/planet"
import "../engine/profile"
import "../engine/render"
import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/darwin"
import "core:sys/info"
import "core:sys/posix"
import "core:time"
import "vendor:sdl3"

// Measures the same moving pictures with every way to make edges and to scale up, at several sizes, and writes what it
// found as JSON. The camera moves by frames, not by the clock, so every run draws the same pictures. Nothing is
// shown on a screen: frames follow each other as fast as they can, so their rate is not bound to a display, and the
// size of the picture is not, either. A size that does not work is left out and named, never made smaller.

SUITE_FRAMES :: 300

@(private = "file")
Mode :: struct {
	name:     string,
	aa:       render.Anti_Aliasing,
	upscaler: string,
	scale:    f32,
	steps:    Crowd_Steps, // with --crowd
}

@(private = "file")
MODES := [?]Mode {
	{"native, no anti-aliasing", .Off, "", 1, .All},
	{"native, temporal", .Temporal, "", 1, .All},
	{"own temporal upscaling", .Temporal, "", 0.67, .All},
	{"MetalFX Spatial", .Temporal, "MetalFX Spatial", 0.67, .All},
	{"MetalFX Temporal", .Temporal, "MetalFX Temporal", 0.67, .All},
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
	upscaler:                                string, // empty without one
	scale:                                   f32, // of the resolution inside, fixed
	fps, fps_low:                            f64, // average, and of the slowest hundredth of the frames
	frame, frame_p95, frame_p99:             f64, // ms from frame to frame
	gpu, gpu_p95, gpu_p99:                   f64,
	cpu, cpu_p95, cpu_p99:                   f64, // work, without waiting
	waiting, waiting_p95:                    f64, // of the CPU for the GPU, which is no work of either
	shadows, temporal, post:                 f64, // medians of what belongs together
	draw_calls:                              f64,
	terrain_triangles, plant_triangles, plants: int, // drawn, median along the path
	left_out:                                int, // plants there was no room for
	crowd:                                   Crowd_Result,
	upload:                                  f64, // KB sent to the GPU in each frame, median
	memory, memory_metal:                    f64, // highest, MB: what the engine made, and all that Metal holds
	memory_program:                          f64, // highest, MB: all of the program, which on this kind of Mac includes the GPU's
	memory_forecast:                         f64, // MB for Metal, as told before the size was tried; 0 for small sizes
	start:                                   f64, // seconds to make the renderer, with its shaders
	passes:                                  []Pass_Time,
	targets:                                 []Target, // textures of the engine, largest first
}

// Of the made-up places, at the end of the path.
@(private = "file")
Crowd_Result :: struct {
	scene:     string,
	steps:     Crowd_Steps,
	members:   int,
	drawn, triangles: int,
	levels:    [render.MAX_CROWD_LEVELS]int,
	outside, hidden, small, late: int,
	kb_each:   f64, // GPU memory per member, KB
}

// Textures of the same label and size.
@(private = "file")
Target :: struct {
	label: string,
	size:  [2]int,
	count: int,
	mb:    f64,
}

@(private = "file")
Left_Out :: struct {
	mode:   string,
	output: [2]int,
	reason: string,
}

@(private = "file")
Machine :: struct {
	gpu:                    string,
	families:               []string,
	unified_memory:         bool,
	memory_gb, working_set_gb: f64,
	system, display:        string,
	display_size:           [2]int, // of the screen that is connected; nothing here was shown on it
	largest_texture:        int,
	memory_limit_gb:        f64,
	offscreen:              bool, // no presenting, no preview, no waiting for a display, no saving of pictures in these times
	profile_build:          bool,
	note:                   string,
	results:                [dynamic]Result,
	left_out:               [dynamic]Left_Out,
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

// Everything the system counts for this program, bytes.
@(private = "file")
footprint :: proc() -> int {
	when ODIN_OS == .Darwin {
		v: darwin.rusage_info_v0
		if darwin.proc_pid_rusage(posix.getpid(), .V0, &v) == 0 do return int(v.ri_phys_footprint)
	}
	return 0
}

// Draws one frame into a texture.
@(private = "file")
draw_offscreen :: proc(r: ^render.Renderer, camera: render.Camera, target: gpu.Texture) {
	gpu.autorelease_scope()
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // or it would grow by half a megabyte with every frame
	profile.begin_frame()
	gpu.begin_frame()
	environment.advance(&r.env.clock, 1.0 / 60)
	render.render(r, camera, target)
	gpu.end_frame()
}

// Draws `frames` frames as fast as they go and sums up their times. Nothing else is in them: no display, no preview.
@(private = "file")
measure_frames :: proc(r: ^render.Renderer, target: gpu.Texture, frames: int, camera: proc(data: rawptr, frame: int) -> render.Camera, data: rawptr) -> (out: Result, ok: bool) {
	profile.reset(0)
	peak, peak_metal, peak_program := 0, 0, 0
	for i in 0 ..< frames {
		draw_offscreen(r, camera(data, i), target)
		peak_metal = max(peak_metal, gpu.allocated())
		if i % 10 == 0 {
			sum := 0
			for m in gpu.memory() do sum += m.bytes
			peak, peak_program = max(peak, sum), max(peak_program, footprint())
		}
	}
	profile.begin_frame() // ends the last one
	gpu.wait_idle()
	for _ in 0 ..< gpu.FRAMES_IN_FLIGHT { // collects the results of the last frames
		gpu.begin_frame()
		gpu.end_frame()
	}
	gpu.wait_idle()

	List :: enum { Wall, GPU, CPU, Wait, Shadows, Temporal, Post, Calls, Upload }
	lists: [List][dynamic]f64
	for &l in lists do l.allocator = context.temp_allocator
	for &f in profile.state.frames {
		if f.index == 0 || f.end == 0 || !f.gpu_ready do continue
		append(&lists[.Wall], profile.wall_ms(&f))
		append(&lists[.GPU], profile.gpu_ms(&f))
		append(&lists[.CPU], profile.cpu_ms(&f))
		append(&lists[.Wait], f64(f.waited) / 1e6)
		shadows, temporal, post := 0.0, 0.0, 0.0
		for s in f.spans[:f.span_count] {
			ms := f64(s.end - s.begin) / 1e6
			switch {
			case strings.contains(s.name, "shadow"): shadows += ms
			case s.name == "motion", s.name == "resolve", s.name == "upscale": temporal += ms
			case s.name == "post", s.name == "glare", s.name == "exposure", s.name == "color table", s.name == "show": post += ms
			}
		}
		append(&lists[.Shadows], shadows)
		append(&lists[.Temporal], temporal)
		append(&lists[.Post], post)
		for c in f.counters[:f.counter_count] {
			if c.name == "draw calls" do append(&lists[.Calls], c.value)
			if c.name == "upload" do append(&lists[.Upload], c.value)
		}
	}
	walls := lists[.Wall][:]
	if len(walls) == 0 do return
	total := math.sum(walls)
	for l in lists do slice.sort(l[:])
	out.output, out.inside = {target.desc.width, target.desc.height}, {r.scene.desc.width, r.scene.desc.height}
	out.upscaler, out.scale = r.settings.upscaler, r.settings.render_scale
	out.frames = len(walls)
	out.fps, out.fps_low = 1000 * f64(len(walls)) / total, slow_rate(walls)
	out.frame, out.frame_p95, out.frame_p99 = at_share(walls, 0.5), at_share(walls, 0.95), at_share(walls, 0.99)
	out.gpu, out.gpu_p95, out.gpu_p99 = at_share(lists[.GPU][:], 0.5), at_share(lists[.GPU][:], 0.95), at_share(lists[.GPU][:], 0.99)
	out.cpu, out.cpu_p95, out.cpu_p99 = at_share(lists[.CPU][:], 0.5), at_share(lists[.CPU][:], 0.95), at_share(lists[.CPU][:], 0.99)
	out.waiting, out.waiting_p95 = at_share(lists[.Wait][:], 0.5), at_share(lists[.Wait][:], 0.95)
	out.shadows, out.temporal, out.post = at_share(lists[.Shadows][:], 0.5), at_share(lists[.Temporal][:], 0.5), at_share(lists[.Post][:], 0.5)
	out.draw_calls = at_share(lists[.Calls][:], 0.5)
	out.upload = at_share(lists[.Upload][:], 0.5) / 1e3
	out.memory, out.memory_metal, out.memory_program = f64(peak) / 1e6, f64(peak_metal) / 1e6, f64(peak_program) / 1e6
	passes := make([dynamic]Pass_Time)
	for row in profile.summarize() do if row.key.source == .GPU do append(&passes, Pass_Time{strings.clone(row.key.name), row.median, row.p95})
	out.passes = passes[:]
	targets := make([dynamic]Target)
	next: for t in gpu.textures() {
		for &k in targets do if k.label == t.label && k.size == {t.width, t.height} {
			k.count, k.mb = k.count + 1, k.mb + f64(t.bytes) / 1e6
			continue next
		}
		append(&targets, Target{t.label, {t.width, t.height}, 1, f64(t.bytes) / 1e6})
	}
	slice.sort_by(targets[:], proc(a, b: Target) -> bool { return a.mb > b.mb })
	out.targets = targets[:]
	return out, true
}

@(private = "file")
measure :: proc(o: Options, settings: render.Settings, env: environment.Environment, anchor: [3]f64, mode: Mode, path: Path, size: [2]int) -> (out: Result, problem: string) {
	settings := settings
	settings.anti_aliasing, settings.upscaler, settings.render_scale = mode.aa, mode.upscaler, mode.scale
	settings.frame_budget, settings.lowest_scale = 0, 0 // the resolution inside stays what the mode says
	ground := render.make_ground(settings)
	start := make_camera(o, &ground)
	crowds: Crowds
	defer crowds_end(&crowds)
	if o.crowd != .None {
		crowds_start(&crowds, o.crowd, o.crowd_count, &start, &ground, mode.steps == .Bodies)
		if mode.steps == .Bodies do settings.things = &crowds.things
		else do settings.crowd = &crowds.crowd
	}
	began := time.tick_now()
	r := new(render.Renderer)
	defer free(r)
	if !render.init(r, settings, env, anchor) do return {}, "the shaders could not be loaded"
	defer render.destroy(r)
	crowds_look(r, mode.steps)
	start_time := time.duration_seconds(time.tick_since(began))
	if mode.upscaler != "" && r.settings.upscaler != mode.upscaler do return {}, "not available on this GPU"
	first := path_camera(path, start, 0, &ground)

	// A large size is only tried after a small one has told how much memory it takes.
	SMALL :: [2]int{1280, 720}
	limit := o.memory_limit > 0 ? int(o.memory_limit * 1e9) : render.memory_limit()
	forecast := 0
	if size.x * size.y > SMALL.x * SMALL.y {
		small := gpu.create_texture({label = "output", width = SMALL.x, height = SMALL.y, format = .BGRA8, usage = {.Target}})
		for _ in 0 ..< 4 do draw_offscreen(r, first, small)
		gpu.wait_idle()
		forecast = render.memory_at(r, SMALL, size)
		problem = render.size_problem(r, SMALL, size, limit)
		gpu.destroy_texture(&small)
		if problem != "" do return {}, problem
	} else if problem = render.size_problem(r, size, size, limit); problem != "" do return {}, problem
	target := gpu.create_texture({label = "output", width = size.x, height = size.y, format = .BGRA8, usage = {.Target}})
	defer gpu.destroy_texture(&target)

	// Let everything load, and every pipeline be made.
	for i in 0 ..< 900 {
		draw_offscreen(r, first, target)
		if i > 60 && r.terrain.planet.pending == 0 && len(r.terrain.planet.new_tiles) == 0 && render.scatter_pending(r) == 0 && render.shadows_pending(r) == 0 && render.crowd_pending(r) == 0 do break
	}
	if held := gpu.allocated(); held > limit do return {}, fmt.tprintf("took %.1f GB, the limit is %.1f GB", f64(held) / 1e9, f64(limit) / 1e9)
	count := render.scatter_count(r, first.position)
	Way :: struct { path: Path, start: Fly_Camera, ground: ^planet.Ground, crowds: ^Crowds }
	way := Way{path, start, &ground, &crowds}
	ok: bool
	out, ok = measure_frames(r, target, SUITE_FRAMES, proc(data: rawptr, frame: int) -> render.Camera {
		w := (^Way)(data)
		crowds_step(w.crowds, frame)
		return path_camera(w.path, w.start, frame, w.ground)
	}, &way)
	if !ok do return {}, "no frame was measured"
	if mode.scale == 1 && out.inside != size do return {}, "was not drawn in its full size" // a mistake in the engine
	out.mode, out.path, out.start = mode.name, strings.clone(fmt.tprint(path)), start_time
	out.memory_forecast = f64(forecast) / 1e6
	if o.crowd != .None {
		k := &out.crowd
		k.scene, k.steps, k.members = fmt.aprint(o.crowd), mode.steps, mode.steps == .Bodies ? len(crowds.things.bodies) : crowds.crowd.count
		n, seen := render.crowd_count(r), r.crowd.numbers
		k.drawn, k.triangles, k.levels = n.drawn, n.triangles, n.levels
		k.outside, k.hidden, k.small, k.late = seen.outside, seen.hidden, seen.small, seen.late
		bytes := 0
		for m in gpu.memory() do if m.label == "crowd" || m.label == "crowd view" do bytes += m.bytes
		k.kb_each = f64(bytes) / 1e3 / f64(max(k.members, 1))
	}
	out.trees, out.rocks, out.grass = count.standing[.Trees], count.standing[.Shrubs], count.standing[.Herbs]

	// Counting copies buffers, so it comes after the clock has stopped: the same path once more, at a few places.
	ground_triangles, plant_triangles, plants: [dynamic; 6]int
	for k in 0 ..< 6 {
		camera := path_camera(path, start, k * (SUITE_FRAMES - 1) / 5, &ground)
		for _ in 0 ..< 60 {
			draw_offscreen(r, camera, target)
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
	return
}

// Measures what the window shows now, from where the camera stands, without the window. Between two frames. The panel's limit on the time
// per frame is set aside, since it would change the resolution.
measure_view :: proc(r: ^render.Renderer, camera: render.Camera, size: [2]int, folder: string) -> (message: string) {
	FRAMES :: 120 // fits into the history of the profiler
	budget, lowest := r.settings.frame_budget, r.settings.lowest_scale
	r.settings.frame_budget, r.settings.lowest_scale = 0, 0
	defer r.settings.frame_budget, r.settings.lowest_scale = budget, lowest
	target := gpu.create_texture({label = "output", width = size.x, height = size.y, format = .BGRA8, usage = {.Target}})
	defer gpu.destroy_texture(&target)
	camera := camera
	for _ in 0 ..< 30 do draw_offscreen(r, camera, target)
	n, ok := measure_frames(r, target, FRAMES, proc(data: rawptr, _: int) -> render.Camera { return (^render.Camera)(data)^ }, &camera)
	profile.reset(60)
	if !ok do return "nothing was measured; is the profiler paused?"
	n.mode = r.settings.upscaler != "" ? r.settings.upscaler : r.settings.render_scale < 1 ? "own upscaling" : "native"
	n.mode, n.path = fmt.aprintf("%s, %v", n.mode, r.settings.anti_aliasing), "the view in the window, standing still"
	m := describe_machine()
	m.note = "Measured from the window with its settings."
	append(&m.results, n)
	_ = os.make_directory(folder)
	file := fmt.tprintf("%s/measured-%dx%d-%d.json", folder, size.x, size.y, time.to_unix_seconds(time.now()))
	if !write_results(m, file) do return "could not save the numbers"
	return fmt.tprintf("%.0f FPS, 1%% low %.0f, GPU %.1f ms, CPU %.2f ms, %.0f MB; %s", n.fps, n.fps_low, n.gpu, n.cpu, n.memory_metal, file)
}

describe_machine :: proc() -> (m: Machine) {
	d := gpu.device_info()
	m.gpu, m.families, m.unified_memory, m.working_set_gb = d.name, d.families, d.unified, f64(d.working_set) / (1 << 30)
	if total, _, _, _, ok := info.ram_stats(); ok do m.memory_gb = f64(total) / (1 << 30)
	if v, ok := info.os_version(context.allocator); ok do m.system = v.full
	m.largest_texture, m.memory_limit_gb, m.offscreen = gpu.largest_texture(), f64(render.memory_limit()) / 1e9, true
	m.display = "unknown"
	if sdl3.Init({.VIDEO}) {
		if mode := sdl3.GetDesktopDisplayMode(sdl3.GetPrimaryDisplay()); mode != nil {
			w, h := f32(mode.w) * mode.pixel_density, f32(mode.h) * mode.pixel_density
			m.display_size = {int(w), int(h)}
			m.display = fmt.aprintf("%.0fx%.0f, %.0f Hz", w, h, mode.refresh_rate)
		}
	}
	m.profile_build = profile.ENABLED
	return
}

// Writes the numbers as JSON, and beside it tables to compare them, as Markdown.
@(private = "file")
write_results :: proc(m: Machine, file: string) -> bool {
	data, err := json.marshal(m, {pretty = true}, context.temp_allocator)
	if err != nil || os.write_entire_file(file, data) != nil do return false
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "%s, %.0f GB, %s. Connected display: %s; nothing was shown on it, so no time for presenting, preview or its refresh is in here.\n", m.gpu, m.memory_gb, m.system, m.display)
	fmt.sbprintfln(&b, "%s\n", m.note)
	fmt.sbprintln(&b, "| Path | Mode | Upscaler | Inside | Output | FPS | 1% low | Frame ms | 95% | 99% | GPU ms | 95% | 99% | CPU ms | CPU waits ms | Metal MB | Program MB |")
	fmt.sbprintln(&b, "|------|------|----------|--------|--------|-----|--------|----------|-----|-----|--------|-----|-----|--------|--------------|----------|------------|")
	for n in m.results {
		upscaler := n.upscaler != "" ? fmt.tprintf("%s, %.0f %%", n.upscaler, n.scale * 100) : n.scale < 1 ? fmt.tprintf("own, %.0f %%", n.scale * 100) : "none"
		fmt.sbprintfln(&b, "| %s | %s | %s | %dx%d | %dx%d | %.1f | %.1f | %.2f | %.2f | %.2f | %.2f | %.2f | %.2f | %.2f | %.2f | %.0f | %.0f |", n.path, n.mode, upscaler,
			n.inside.x, n.inside.y, n.output.x, n.output.y, n.fps, n.fps_low, n.frame, n.frame_p95, n.frame_p99, n.gpu, n.gpu_p95, n.gpu_p99, n.cpu, n.waiting, n.memory_metal, n.memory_program)
	}
	for l in m.left_out do fmt.sbprintfln(&b, "\nLeft out: %s at %dx%d, %s.", l.mode, l.output.x, l.output.y, l.reason)
	fmt.sbprintln(&b, "\nMedian GPU time of every pass in ms. Passes overlap, so they add up to more than a frame.")
	for n, i in m.results {
		if i > 0 && m.results[i - 1].path == n.path && m.results[i - 1].output == n.output do continue
		same := make([dynamic]Result, context.temp_allocator)
		for k in m.results[i:] do if k.path == n.path && k.output == n.output do append(&same, k)
		names := make([dynamic]string, context.temp_allocator)
		for k in same do for pass in k.passes do if !slice.contains(names[:], pass.name) do append(&names, pass.name)
		fmt.sbprintf(&b, "\n| %s, %dx%d |", n.path, n.output.x, n.output.y)
		for k in same do fmt.sbprintf(&b, " %s |", k.mode)
		fmt.sbprint(&b, "\n|---|")
		for _ in same do fmt.sbprint(&b, "---|")
		for name in names {
			fmt.sbprintf(&b, "\n| %s |", name)
			next: for k in same {
				for pass in k.passes do if pass.name == name {
					fmt.sbprintf(&b, " %.2f |", pass.median)
					continue next
				}
				fmt.sbprint(&b, " |")
			}
		}
		fmt.sbprintln(&b)
	}
	base := strings.trim_suffix(file, ".json")
	return os.write_entire_file(fmt.tprintf("%s.md", base), transmute([]byte)strings.to_string(b)) == nil
}

// A size such as 1920x1080, or a name such as 4K.
parse_size :: proc(text: string) -> (size: [2]int, ok: bool) {
	for s in render.SIZES do if strings.equal_fold(s.name, text) do return s.size, true
	w, _, h := strings.partition(text, "x")
	size = {number(w), number(h)}
	return size, size.x >= 64 && size.y >= 64
}

run_suite :: proc(o: Options, settings: render.Settings, env: environment.Environment, anchor: [3]f64) -> bool {
	m := describe_machine()
	if o.memory_limit > 0 do m.memory_limit_gb = o.memory_limit
	m.note = o.crowd != .None ? fmt.aprintf("A made-up place (app/crowds.odin) called %v with %d members, to load the engine.", o.crowd, o.crowd_count) : o.forest > 0 ? "The forest is made up by a program (engine/forest), to load the engine. It says nothing about a forest made by artists." : "Bare ground and sky, no plants."
	fmt.printfln("%s, %v, %.0f GB (%.1f GB advised), %s, display %s", m.gpu, m.families, m.memory_gb, m.working_set_gb, m.system, m.display)
	fmt.println(m.note)
	sizes := make([dynamic][2]int, context.temp_allocator)
	rest := o.suite_sizes != "" ? o.suite_sizes : "720p,1080p,1440p"
	if strings.equal_fold(rest, "all") do for s in render.SIZES do append(&sizes, s.size)
	else do for part in strings.split_iterator(&rest, ",") {
		size, ok := parse_size(part)
		if !ok {
			fmt.eprintfln("--suite-sizes needs sizes such as 1920x1080 or 4K, or all, not \"%s\"", part)
			return false
		}
		append(&sizes, size)
	}
	fmt.printfln("%-26s %-6s %-9s %-9s %6s %6s %7s %7s %7s %7s %7s %7s %6s %7s %7s", "", "path", "output", "inside", "fps", "1% low", "frame", "95%", "99%", "GPU", "95%", "99%", "CPU", "plants", "MB")
	for size in sizes do for path in Path {
		if o.suite_path != "" && !strings.equal_fold(o.suite_path, fmt.tprint(path)) do continue
		modes := make([dynamic]Mode, context.temp_allocator)
		for m in MODES {
			if o.crowd == .None || o.suite_steps == "" {
				append(&modes, m)
				continue
			}
			for steps in Crowd_Steps {
				if steps == .All || (!strings.equal_fold(o.suite_steps, "all") && !strings.contains(o.suite_steps, fmt.tprint(steps))) do continue
				k := m
				k.steps, k.name = steps, fmt.aprintf("%s, %v", m.name, steps)
				append(&modes, k)
			}
		}
		for mode in modes {
			if o.suite_mode != "" && !strings.contains(strings.to_lower(mode.name, context.temp_allocator), strings.to_lower(o.suite_mode, context.temp_allocator)) do continue
			n, problem := measure(o, settings, env, anchor, mode, path, size)
			if problem != "" {
				fmt.printfln("%-26s %-6v left out: %s", mode.name, path, problem)
				append(&m.left_out, Left_Out{mode.name, size, strings.clone(problem)})
				continue
			}
			append(&m.results, n)
			fmt.printfln("%-26s %-6s %-9s %-9s %6.1f %6.1f %7.2f %7.2f %7.2f %7.2f %7.2f %7.2f %6.2f %7d %7.0f", n.mode, n.path,
				fmt.tprintf("%dx%d", n.output.x, n.output.y), fmt.tprintf("%dx%d", n.inside.x, n.inside.y),
				n.fps, n.fps_low, n.frame, n.frame_p95, n.frame_p99, n.gpu, n.gpu_p95, n.gpu_p99, n.cpu, n.plants, n.memory_metal)
		}
	}
	if !write_results(m, o.suite) {
		fmt.eprintln("cannot write", o.suite)
		return false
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
