// Oxygen3D viewer: fly from the ground to orbit.
package main

import "../engine/gpu"
import "../engine/overlay"
import "../engine/planet"
import "../engine/profile"
import "../engine/render"
import "core:c"
import "core:flags"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import mu "vendor:microui"
import "vendor:sdl3"

Options :: struct {
	shot:          string `usage:"Render without a window and save a PNG or BMP here."`,
	bench:         int    `usage:"Render this many frames without a window and print GPU times."`,
	report:        string `usage:"Save the --bench results here as JSON."`,
	compare:       string `usage:"Compare the --bench results with a saved report; fails when slower."`,
	trace:         string `usage:"Save a Perfetto trace of the --bench frames here."`,
	profiler:      bool   `usage:"Show the profiler."`,
	fly:           f64    `usage:"Move forward at this speed (m/s, at 60 FPS steps) during --bench."`,
	view:          string `usage:"Start view: ground, high or orbit."`,
	altitude:      f64    `usage:"Height above the ground in metres; overrides the view."`,
	at:            string `usage:"Exact camera and sun, as copied by F4; overrides the view."`,
	yaw:           f64    `usage:"Heading in degrees."`,
	pitch:         f64    `usage:"Pitch in degrees; overrides the view."`,
	sun:           f64    `usage:"Sun height above the horizon in degrees (default 28)."`,
	width:         int    `usage:"Output width in pixels without a window (default 2560)."`,
	height:        int    `usage:"Output height in pixels without a window (default 1440)."`,
	scale:         f64    `usage:"Internal resolution scale (default 0.67, or 1 without temporal filtering)."`,
	map_file:      string `args:"name=map" usage:"Height map to put on the planet: PNG, TIFF, EXR, RAW, R16 or R32."`,
	map_size:      f64    `usage:"Width of the height map in km (default 10)."`,
	map_height:    f64    `usage:"Metres between the lowest and the highest value (default 2600)."`,
	map_low:       f64    `usage:"Height of the lowest value above the sea in metres (default: that of the ground there)."`,
	map_fade:      f64    `usage:"Share of the map that blends into the ground around it (default 0.15)."`,
	map_detail:    f64    `usage:"Roughness added below the size of a map pixel (default 1, 0 for none)."`,
	world:         string `usage:"Folder of a world made with worlds/convert.py; the sea is around it."`,
	place:         string `usage:"Where to start in the world: how far east and south, from 0 to 1, such as 0.4,0.6."`,
	only_map:      bool   `usage:"Sea around the height map instead of procedural ground."`,
	no_terrain:    bool   `usage:"Turn the planet surface off."`,
	no_atmosphere: bool   `usage:"Turn sky and aerial perspective off."`,
	material:      string `usage:"Auto material of the ground (default assets/ground/material.json)."`,
	no_material:   bool   `usage:"Plain colours instead of ground textures."`,
	models:        string `usage:"What stands on the ground (default assets/models/forest.json)."`,
	no_models:     bool   `usage:"Nothing on the ground: no trees, no stones."`,
	no_water:      bool   `usage:"Turn water off: a flat sea and dry rivers."`,
	wind:          f64    `usage:"Wind over the sea in m/s (default 9)."`,
	time:          f64    `usage:"Seconds the water has moved for pictures and measurements."`,
	no_shadows:    bool   `usage:"Turn sun shadows off."`,
	aa:            render.Anti_Aliasing `usage:"Anti-aliasing: Off, Temporal (default) or Vendor, which is MetalFX."`,
}

// A camera that walks around a sphere: heading stays tangent to the ground.
Fly_Camera :: struct {
	position: [3]f64,
	heading:  [3]f64,
	pitch:    f64,
	speed:    f64, // multiplier set with the scroll wheel
}

camera_basis :: proc(c: ^Fly_Camera) -> render.Camera {
	up := linalg.normalize(c.position)
	c.heading = linalg.normalize(c.heading - up * linalg.dot(c.heading, up))
	right := linalg.cross(c.heading, up)
	s, co := math.sincos(c.pitch)
	forward := c.heading * co + up * s
	return {
		position = c.position,
		forward  = forward,
		right    = right,
		up       = linalg.cross(right, forward),
		fov_y    = math.to_radians(f64(60)),
	}
}

turn :: proc(c: ^Fly_Camera, angle: f64) {
	up := linalg.normalize(c.position)
	s, co := math.sincos(angle)
	c.heading = c.heading * co + linalg.cross(up, c.heading) * s
}

ground_radius :: proc(g: ^planet.Ground, direction: [3]f64, terrain: bool) -> f64 {
	if !terrain do return render.EARTH_RADIUS
	return render.EARTH_RADIUS + render.surface_height(g, direction)
}

// Looks for a low spot with high mountains a few kilometres ahead.
find_start :: proc() -> (direction, heading: [3]f64) {
	g := planet.Ground{radius = render.EARTH_RADIUS, procedural = true}
	best := -1.0
	for i in 0 ..< 3000 {
		z := 0.75 - 1.5 * (f64(i) + 0.5) / 3000
		a := f64(i) * 2.399963229728653
		s := math.sqrt(1 - z * z)
		d := [3]f64{s * math.cos(a), s * math.sin(a), z}
		here := planet.ground_height(&g, d, 16)
		if here < 20 || here > 1200 do continue
		east := linalg.normalize(linalg.cross([3]f64{0, 0, 1}, d))
		north := linalg.cross(d, east)
		for k in 0 ..< 8 {
			t := f64(k) * math.PI / 4
			h := east * math.cos(t) + north * math.sin(t)
			peak := 0.0
			for step in 1 ..= 5 {
				peak = max(peak, planet.ground_height(&g, d + h * (f64(step) * 3500 / render.EARTH_RADIUS), 16))
			}
			if peak - here > best {
				best = peak - here
				direction, heading = d, h
			}
		}
	}
	return
}

// Where --world lies: 41 degrees north, 29 degrees east.
WORLD_CENTER := linalg.normalize([3]f64{0.660087, 0.365894, 0.656059})

// Default for --map-low.
GROUND_LEVEL :: -1e9

// Looks for land without mountains, `size` metres wide, and its usual height.
find_plain :: proc(size: f64) -> (direction: [3]f64, height: f64) {
	g := planet.Ground{radius = render.EARTH_RADIUS, procedural = true}
	best: f64 = 1e30
	for i in 0 ..< 3000 {
		z := 0.7 - 1.4 * (f64(i) + 0.5) / 3000
		s, c := math.sincos(f64(i) * 2.399963229728653)
		d := [3]f64{math.sqrt(1 - z * z) * c, math.sqrt(1 - z * z) * s, z}
		if planet.ground_height(&g, d, 12) < 60 do continue
		east := linalg.normalize(linalg.cross([3]f64{0, 0, 1}, d))
		north := linalg.cross(d, east)
		low, high, sum: f64 = 1e30, -1e30, 0
		for k in 0 ..< 12 {
			ks, kc := math.sincos(f64(k) * math.PI / 6)
			reach := size * (k % 2 == 0 ? 0.5 : 0.9) / render.EARTH_RADIUS
			h := planet.ground_height(&g, d + (east * kc + north * ks) * reach, 14)
			low, high = min(low, h), max(high, h)
			sum += h
		}
		if low > 30 && high - low < best {
			best = high - low
			direction, height = d, sum / 12
		}
	}
	return
}

make_camera :: proc(o: Options, g: ^planet.Ground) -> (camera: Fly_Camera, sun: [3]f64) {
	direction, heading := find_start()
	altitude, pitch: f64
	if o.map_file != "" {
		// South of the middle of the map, looking across it.
		center, _ := find_plain(o.map_size * 1000)
		heading = linalg.normalize([3]f64{0, 0, 1} - center * center.z)
		direction = linalg.normalize(center - heading * (o.map_size * 1000 * 0.4 / render.EARTH_RADIUS))
		heading = linalg.normalize(heading - direction * linalg.dot(heading, direction))
	}
	if o.world != "" {
		// Spots are given on the map; the height map lies flat on the ground there.
		spot := [2]f64{0.47, 0.80}
		if o.place != "" {
			east, _, south := strings.partition(o.place, ",")
			a, a_ok := strconv.parse_f64(strings.trim_space(east))
			b, b_ok := strconv.parse_f64(strings.trim_space(south))
			if !a_ok || !b_ok {
				fmt.eprintln("--place needs two numbers, such as 0.4,0.6")
				os.exit(1)
			}
			spot = {a, b}
		}
		size := len(g.maps) > 0 ? f64(g.maps[0].east.w) * 2 : 0
		north := linalg.normalize([3]f64{0, 0, 1} - WORLD_CENTER * WORLD_CENTER.z)
		east := linalg.cross(north, WORLD_CENTER)
		direction = linalg.normalize(WORLD_CENTER + (east * (spot.x - 0.5) + north * (0.5 - spot.y)) * (size / render.EARTH_RADIUS))
		heading = linalg.normalize(north - direction * linalg.dot(north, direction))
	}
	switch o.view {
	case "high":  altitude, pitch = 12_000, -12
	case "orbit": altitude, pitch = 9_000_000, -65
	case:         altitude, pitch = 60, 3
	}
	if o.altitude > 0 do altitude = o.altitude
	if o.pitch != 0 do pitch = o.pitch
	camera = {
		position = direction * (ground_radius(g, direction, !o.no_terrain) + altitude),
		heading  = heading,
		pitch    = math.to_radians(pitch),
		speed    = 1,
	}
	// Sun to the side of the first view, so relief shows.
	e := math.to_radians(o.sun)
	side := linalg.cross(heading, direction)
	sun = direction * math.sin(e) + linalg.normalize(side + heading * 0.5) * math.cos(e)
	turn(&camera, math.to_radians(o.yaw))
	if o.at != "" {
		v: [10]f64
		rest := o.at
		for &x in v {
			part, _ := strings.split_iterator(&rest, ",")
			ok: bool
			if x, ok = strconv.parse_f64(part); !ok {
				fmt.eprintln("--at needs ten numbers, as copied by F4")
				os.exit(1)
			}
		}
		camera.position = {v[0], v[1], v[2]}
		camera.heading = {v[3], v[4], v[5]}
		camera.pitch = v[6]
		sun = {v[7], v[8], v[9]}
		turn(&camera, math.to_radians(o.yaw))
	}
	return
}

// Copies the options that show exactly this view again.
copy_view :: proc(window: ^sdl3.Window, panel: ^overlay.Overlay, c: Fly_Camera, sun: [3]f64) {
	text := fmt.ctprintf("--at=%.3f,%.3f,%.3f,%.6f,%.6f,%.6f,%.5f,%.6f,%.6f,%.6f", c.position.x, c.position.y, c.position.z,
		c.heading.x, c.heading.y, c.heading.z, c.pitch, sun.x, sun.y, sun.z)
	fmt.println(text)
	_ = os.make_directory("captures")
	saved := os.write_entire_file("captures/view.txt", transmute([]byte)string(text)) == nil
	// Every one is kept as well, newest last.
	if log, err := os.open("captures/views.txt", {.Write, .Create, .Append}); err == nil {
		fmt.fprintln(log, text)
		os.close(log)
	}
	_ = sdl3.SetClipboardText(text)
	message := saved ? "View copied, and saved to captures/view.txt" : "View copied"
	overlay.set_message(panel, message)
	_ = sdl3.SetWindowTitle(window, fmt.ctprint(message))
}

run_headless :: proc(r: ^render.Renderer, o: Options) -> bool {
	ground := render.make_ground(r.settings)
	camera, sun := make_camera(o, &ground)
	target := gpu.create_texture({
		label = "output", width = o.width, height = o.height,
		format = .BGRA8, usage = {.Target}, cpu_read = true,
	})
	view := camera_basis(&camera)
	r.time = o.time

	// Let streaming settle first.
	settled := 0
	for ; settled < 600; settled += 1 {
		gpu.autorelease_scope()
		gpu.begin_frame()
		r.time += 1.0 / 60
		render.render(r, view, sun, target)
		gpu.end_frame()
		// Temporal filtering needs a while to converge on a still picture.
		if settled > (o.aa == .Off ? 4 : 70) && (o.no_terrain || (r.terrain.planet.pending == 0 && len(r.terrain.planet.new_tiles) == 0 && render.scatter_pending(r) == 0)) do break
	}
	if !o.no_terrain {
		fmt.printfln("streaming: %d frames, %d tiles in use, %d waiting, %d patches, %d triangles", settled,
			r.terrain.planet.in_use, r.terrain.planet.pending,
			len(r.terrain.planet.draws), len(r.terrain.planet.draws) * planet.QUADS * planet.QUADS * 2)
	}

	profile.reset(gpu.FRAMES_IN_FLIGHT)
	panel := new(overlay.Overlay)
	if o.profiler && !overlay.init(panel, 1) do return false
	panel.visible = o.profiler
	for _ in 0 ..< max(o.bench, o.profiler ? 60 : 0) + gpu.FRAMES_IN_FLIGHT {
		gpu.autorelease_scope()
		profile.begin_frame()
		gpu.begin_frame()
		if o.fly != 0 {
			radius := linalg.length(camera.position)
			camera.position = linalg.normalize(camera.position + camera.heading * (o.fly / 60)) * radius
			view = camera_basis(&camera)
		}
		r.time += 1.0 / 60
		render.render(r, view, sun, target)
		overlay.draw(panel, target, {})
		gpu.end_frame()
	}
	gpu.wait_idle()
	profile.toggle_pause()

	ok := true
	if o.bench > 0 {
		report := profile.make_report()
		profile.print_report(report)
		total := 0
		for m in gpu.memory() {
			total += m.bytes
			if m.bytes > 2_000_000 do fmt.printfln("memory %-27s %6.1f MB", m.label, f64(m.bytes) / 1e6)
		}
		fmt.printfln("memory %-27s %6.1f MB", "total", f64(total) / 1e6)
		if o.report != "" do ok &= profile.write_report(o.report, report)
		if o.trace != "" do ok &= profile.write_trace(o.trace)
		if o.compare != "" do ok &= profile.compare_report(o.compare, report)
	}
	if o.shot != "" {
		pixels := make([]byte, o.width * o.height * 4)
		defer delete(pixels)
		gpu.read_texture(target, pixels, 4)
		path := strings.clone_to_cstring(o.shot, context.temp_allocator)
		surface := sdl3.CreateSurfaceFrom(c.int(o.width), c.int(o.height), .BGRX32, raw_data(pixels), c.int(o.width * 4))
		defer sdl3.DestroySurface(surface)
		saved := strings.has_suffix(o.shot, ".bmp") ? sdl3.SaveBMP(surface, path) : sdl3.SavePNG(surface, path)
		if !saved {
			fmt.eprintln("could not write", o.shot)
			return false
		}
	}
	return ok
}

save_trace :: proc(panel: ^overlay.Overlay) {
	_ = os.make_directory("captures")
	name := fmt.tprintf("captures/trace-%d.json", time.to_unix_seconds(time.now()))
	overlay.set_message(panel, profile.write_trace(name) ? fmt.tprintf("saved %s", name) : "could not save the trace")
}

run_window :: proc(r: ^render.Renderer, o: Options, window: ^sdl3.Window) {
	settings := r.settings
	surface := render.make_ground(settings)
	camera, sun := make_camera(o, &surface)
	panel := new(overlay.Overlay)
	if !overlay.init(panel, max(1, sdl3.GetWindowPixelDensity(window))) do return
	panel.visible = o.profiler
	terrain := settings.terrain
	temporal := settings.anti_aliasing != .Off
	captured, running := false, true
	previous := time.tick_now()
	title_time: f64
	title_frames: int

	for running {
		gpu.autorelease_scope()
		free_all(context.temp_allocator)
		profile.begin_frame()
		events := profile.zone("events")
		event: sdl3.Event
		for sdl3.PollEvent(&event) {
			#partial switch event.type {
			case .QUIT:
				running = false
			case .MOUSE_BUTTON_DOWN:
				if !captured && overlay.wants_mouse(panel) {
					mu.input_mouse_down(&panel.ui, i32(event.button.x), i32(event.button.y), .LEFT)
				} else {
					captured = true
					_ = sdl3.SetWindowRelativeMouseMode(window, true)
				}
			case .MOUSE_BUTTON_UP:
				mu.input_mouse_up(&panel.ui, i32(event.button.x), i32(event.button.y), .LEFT)
			case .MOUSE_MOTION:
				if captured {
					turn(&camera, -f64(event.motion.xrel) * 0.002)
					camera.pitch = clamp(camera.pitch - f64(event.motion.yrel) * 0.002, -1.55, 1.55)
				} else {
					mu.input_mouse_move(&panel.ui, i32(event.motion.x), i32(event.motion.y))
				}
			case .MOUSE_WHEEL:
				if !captured && overlay.wants_mouse(panel) {
					mu.input_scroll(&panel.ui, 0, i32(event.wheel.y * -30))
				} else do camera.speed = clamp(camera.speed * math.pow(1.15, f64(event.wheel.y)), 0.01, 50)
			case .KEY_DOWN:
				#partial switch event.key.scancode {
				case .ESCAPE:
					if !captured do running = false
					captured = false
					_ = sdl3.SetWindowRelativeMouseMode(window, false)
				case .F1: panel.visible = !panel.visible
				case .F2: profile.toggle_pause()
				case .F3: save_trace(panel)
				case .F4:
					copy_view(window, panel, camera, sun)
					title_time, title_frames = -3, 0 // leave the message up for a while
				}
			}
		}

		profile.end_zone(events)

		dt := min(time.duration_seconds(time.tick_lap_time(&previous)), 0.1)
		view := camera_basis(&camera)
		keys := sdl3.GetKeyboardState(nil)
		axis :: proc(keys: [^]bool, plus, minus: sdl3.Scancode) -> f64 {
			return f64(int(keys[plus])) - f64(int(keys[minus]))
		}
		up := linalg.normalize(camera.position)
		// Speed follows height, so one control works from walking pace to orbit.
		ground := ground_radius(&surface, up, terrain)
		speed := max(5, (linalg.length(camera.position) - ground) * 0.8) * camera.speed
		if keys[sdl3.Scancode.LSHIFT] do speed *= 5
		move := view.forward * axis(keys, .W, .S) + view.right * axis(keys, .D, .A) + up * axis(keys, .SPACE, .LCTRL)
		camera.position += move * speed * dt
		up = linalg.normalize(camera.position)
		camera.position = up * max(linalg.length(camera.position), ground_radius(&surface, up, terrain) + 1.8)
		if spin := axis(keys, .E, .Q) * dt * 0.25; spin != 0 {
			s, co := math.sincos(spin)
			sun = {sun.x * co - sun.y * s, sun.x * s + sun.y * co, sun.z}
		}

		w, h: c.int
		_ = sdl3.GetWindowSizeInPixels(window, &w, &h)
		gpu.resize_surface(int(w), int(h))
		gpu.begin_frame()
		action: overlay.Action
		if output, ok := gpu.acquire_surface(); ok {
			r.time += dt
			render.render(r, camera_basis(&camera), sun, output)
			action = overlay.draw(panel, output, {
				{"terrain", &settings.terrain},
				{"atmosphere", &settings.atmosphere},
				{"shadows", &settings.shadows},
				{"water", &settings.water},
				{"models", &settings.scatter},
				{"temporal AA", &temporal},
			})
		}
		gpu.end_frame()
		#partial switch action {
		case .Save_Trace: save_trace(panel)
		case .Switches_Changed:
			terrain = settings.terrain
			settings.anti_aliasing = temporal ? (o.aa == .Off ? .Temporal : o.aa) : .Off
			render.destroy(r)
			if !render.init(r, settings) do return
			profile.reset(60)
		}

		title_time += dt
		title_frames += 1
		if title_time >= 0.5 {
			title := fmt.ctprintf("Oxygen3D | %.0f FPS | GPU %.2f ms | %.0f m above ground", f64(title_frames) / title_time,
				gpu.gpu_ms(), linalg.length(camera.position) - ground)
			_ = sdl3.SetWindowTitle(window, title)
			title_time, title_frames = 0, 0
		}
	}
	gpu.wait_idle()
}

main :: proc() {
	o := Options{aa = .Temporal, wind = 9, sun = 28, width = 2560, height = 1440, view = "ground", map_size = 10, map_height = 2600, map_low = GROUND_LEVEL, map_fade = 0.15, map_detail = 1}
	flags.parse_or_exit(&o, os.args, .Unix)

	settings := render.DEFAULT_SETTINGS
	settings.terrain = !o.no_terrain
	settings.procedural = !o.only_map && o.world == ""
	settings.atmosphere = !o.no_atmosphere
	settings.shadows = !o.no_shadows
	settings.water = !o.no_water
	settings.wind = o.wind
	settings.anti_aliasing = o.aa
	settings.render_scale = o.scale > 0 ? f32(o.scale) : o.aa == .Off ? 1 : settings.render_scale

	headless := o.shot != "" || o.bench > 0
	window: ^sdl3.Window
	layer: rawptr
	if !headless {
		if !sdl3.Init({.VIDEO}) {
			fmt.eprintln("SDL:", sdl3.GetError())
			os.exit(1)
		}
		window = sdl3.CreateWindow("Oxygen3D", 1280, 720, {.METAL, .RESIZABLE, .HIGH_PIXEL_DENSITY})
		if window == nil {
			fmt.eprintln("SDL:", sdl3.GetError())
			os.exit(1)
		}
		layer = sdl3.Metal_GetLayer(sdl3.Metal_CreateView(window))
	}

	profile.init()
	r := new(render.Renderer)
	if !gpu.init(layer, "build/shaders") do os.exit(1)
	maps: render.Maps
	if o.world != "" && settings.terrain {
		file, problem := render.load_world(fmt.tprintf("%s/world.json", o.world), WORLD_CENTER)
		if problem == "" do maps, problem = render.load_maps({file})
		if problem != "" {
			fmt.eprintln(problem)
			os.exit(1)
		}
		settings.maps = &maps
	} else if o.map_file != "" && settings.terrain {
		center, level := find_plain(o.map_size * 1000)
		low := o.map_low == GROUND_LEVEL ? (o.only_map ? 0 : level) : o.map_low
		problem: string
		maps, problem = render.load_maps({{path = o.map_file, placement = {
			center = center, size = o.map_size * 1000, low = low, high = low + o.map_height,
			fade = o.map_fade, detail = o.map_detail,
		}}})
		if problem != "" {
			fmt.eprintln(problem)
			os.exit(1)
		}
		settings.maps = &maps
	}
	material: render.Material
	if settings.terrain && !o.no_material {
		path := o.material != "" ? o.material : "assets/ground/material.json"
		problem: string
		material, problem = render.load_material(path)
		if problem == "" do settings.material = &material
		else if o.material != "" {
			fmt.eprintln(problem)
			os.exit(1)
		} else do fmt.eprintfln("%s; run assets/ground/fetch.py for ground textures", problem)
	}
	models: render.Models
	if settings.terrain && !o.no_models {
		path := o.models != "" ? o.models : "assets/models/forest.json"
		problem: string
		models, problem = render.load_models(path)
		if problem == "" do settings.models = &models
		else if o.models != "" {
			fmt.eprintln(problem)
			os.exit(1)
		} else do fmt.eprintfln("%s; run tools/models.py for trees and stones", problem)
	}
	if !render.init(r, settings) do os.exit(1)
	if headless {
		if !run_headless(r, o) do os.exit(1)
	} else {
		run_window(r, o, window)
		sdl3.Quit()
	}
}
