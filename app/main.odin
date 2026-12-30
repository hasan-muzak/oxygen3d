// Oxygen3D viewer: fly from the ground to orbit.
package main

import "../engine/environment"
import "../engine/forest"
import "../engine/gpu"
import "../engine/overlay"
import "../engine/planet"
import "../engine/profile"
import "../engine/render"
import "base:runtime"
import "core:c"
import "core:flags"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import mu "vendor:microui"
import "vendor:sdl3"

Options :: struct {
	shot:          string `usage:"Render without a window and save a PNG or BMP here, or an EXR with the light before the camera changes it."`,
	frames:        int    `usage:"With --shot, save this many frames in a row, numbered, to look for flicker."`,
	bench:         int    `usage:"Render this many frames without a window and print GPU times."`,
	suite:         string `usage:"Measure all ways to make edges and to scale up along fixed paths, and save the numbers here as JSON."`,
	suite_sizes:   string `usage:"With --suite, sizes of the picture, such as 1080p,4K,7680x4320, or all from 720p to 8K (default 720p,1080p,1440p). The display does not matter."`,
	memory_limit:  f64    `usage:"With --suite or --size, gigabytes the GPU may hold; larger sizes are left out (default 80 % of what the system advises)."`,
	size:          string `usage:"Size of the picture, such as 4K or 3840x2160, whatever the display; the window shows it scaled to fit."`,
	suite_path:    string `usage:"With --suite, only this path: Walk, Flight or Turn."`,
	suite_steps:   string `usage:"With --suite and --crowd, ways to compare, such as Bodies,CPU,Frustum,Levels,Occlusion,All, or each for every one of them (default All, the whole of the new way)."`,
	suite_mode:    string `usage:"With --suite, only modes with this in their name, such as Temporal."`,
	report:        string `usage:"Save the --bench results here as JSON."`,
	compare:       string `usage:"Compare the --bench results with a saved report; fails when slower."`,
	trace:         string `usage:"Save a Perfetto trace of the --bench frames here."`,
	capture:       string `usage:"With --bench or --shot, record one finished frame here as .gputrace for Xcode. Needs MTL_CAPTURE_ENABLED=1."`,
	profiler:      bool   `usage:"Show the profiler."`,
	jump:          f64    `usage:"Leap forward by so many metres after every 60 frames of --bench."`,
	fly:           f64    `usage:"Move forward at this speed (m/s, at 60 FPS steps) during --bench."`,
	view:          string `usage:"Start view: ground, high or orbit."`,
	altitude:      f64    `usage:"Height above the ground in metres; overrides the view."`,
	at:            string `usage:"Exact camera, as copied by F4; overrides the view."`,
	yaw:           f64    `usage:"Heading in degrees."`,
	pitch:         f64    `usage:"Pitch in degrees; overrides the view."`,
	width:         int    `usage:"Output width in pixels without a window (default 2560)."`,
	height:        int    `usage:"Output height in pixels without a window (default 1440)."`,
	scale:         f64    `usage:"Internal resolution scale (default 0.67, or 1 without temporal filtering)."`,
	map_file:      string `args:"name=map" usage:"Height map to put on the planet: PNG, TIFF, EXR, RAW, R16 or R32."`,
	map_size:      f64    `usage:"Width of the height map in km (default 10)."`,
	map_height:    f64    `usage:"Metres between the lowest and the highest value (default 2600)."`,
	map_low:       f64    `usage:"Height of the lowest value in metres (default: that of the ground there)."`,
	map_fade:      f64    `usage:"Share of the map that blends into the ground around it (default 0.15)."`,
	map_detail:    f64    `usage:"Roughness added below the size of a map pixel (default 1, 0 for none)."`,
	world:         string `usage:"Folder of a world made with worlds/convert.py; a plain is around it."`,
	place:         string `usage:"Where to start in the world: how far east and south, from 0 to 1, such as 0.4,0.6."`,
	only_map:      bool   `usage:"A plain around the height map instead of procedural ground."`,
	no_terrain:    bool   `usage:"Turn the planet surface off."`,
	material:      string `usage:"Auto material of the ground (default assets/ground/material.json)."`,
	no_material:   bool   `usage:"Plain colours instead of ground textures."`,
	models:        string `usage:"What stands on the ground (default assets/models/forest.json)."`,
	no_models:     bool   `usage:"Nothing on the ground: no trees, no stones."`,
	forest:        int    `usage:"A made-up forest for load tests with this many trees around the camera; no files needed."`,
	grass:         int    `usage:"With --forest, tufts of grass around the camera (default 100000)."`,
	rocks:         int    `usage:"With --forest, stones around the camera (default one for ten trees)."`,
	tree_reach:    f64    `usage:"With --forest, metres up to which trees stand (default 1500)."`,
	landscape:     int    `usage:"Ground made by rivers from this number, which can be shaped."`,
	landscape_file: string `usage:"Landscape to go on with, as saved in the F9 panel."`,
	show_landscape: bool `usage:"Start with the tools for the landscape (F9); in a picture, they are drawn as well."`,
	landscape_size: f64   `usage:"With --landscape, its width in km (default 8)."`,
	landscape_levels: int `usage:"With --landscape, how often samples around the eye are halved beyond those in memory, 0 to 6."`,
	landscape_store: string `usage:"With --landscape, write all levels to this file and stop. --landscape-file reads it again piece by piece."`,
	landscape_samples: int `usage:"With --landscape, heights along a side, an even number (default 1024)."`,
	grass_reach:   f64    `usage:"With --forest, metres up to which grass stands (default from its number)."`,
	tree_triangles: int   `usage:"With --forest, triangles of a tree near the camera (default 6000)."`,
	plain_forest:  bool   `usage:"With --forest, one picture per surface instead of two."`,
	crowd:         Crowd_Scene `usage:"A made-up place full of stiff things: Rocks, City, Open or Dynamic."`,
	crowd_count:   int    `usage:"With --crowd, how many (default 100000)."`,
	crowd_error:   f64    `usage:"With --crowd, pixels that a coarser level of detail may be off (default 1)."`,
	crowd_steps:   Crowd_Steps `usage:"With --crowd, how much is done in the new way: All (default), Bodies, CPU, Frustum, Levels or Occlusion."`,
	things:        int    `usage:"Put this many things in front of the camera that move, bend and wave."`,
	scripts:       string `usage:"Run the scripts in this folder, such as scripts, and take over every change that is saved there."`,
	scene:         Material_Scene `usage:"A place to look at materials: Gallery, Cliff, Vegetation, Wet or Stress."`,
	only:          string `usage:"With --scene, only these materials of assets/materials, such as marble,leather."`,
	no_soil:       bool   `usage:"With --scene in a --landscape, let bodies end at the ground in a hard line, to compare."`,
	whole_textures: bool  `usage:"Keep the pictures of materials, of the ground and of what grows on it in memory with all their pixels instead of only the pages that are seen."`,
	page_layers:   int    `usage:"Room for at most so many times 256 pages of folders of pictures, 20.6 MB each (default 8)."`,
	gpu_budget:    f64    `usage:"Megabytes the engine may hold on the GPU; pictures get coarser to stay below (default 80 % of what the system advises)."`,
	page_copies:   int    `usage:"Pages copied to the GPU in a frame at most (default 48)."`,
	page_cells:    int    `usage:"Pages that can be on their way at once, 70 KB each (default 192)."`,
	ground_pages:  bool   `usage:"Mix the layers of the ground once, into pages that are kept, instead of for every pixel of every frame."`,
	blades:        bool   `usage:"Blades of grass around the camera, where the material of the ground says so."`,
	page_ahead:    f64    `usage:"Seconds that pages are fetched ahead of a moving camera; negative for not at all (default 0.12)."`,
	picture_folders: string `usage:"With --scene Pictures, a folder of folders, each with color, normal, arm and height as .jpg or .png."`,
	bare:          bool   `usage:"With --scene, everything in plain colours and no decals, to see what the materials cost."`,
	cook_materials: bool  `usage:"Make every shader the materials can need, then stop."`,
	sweep:         bool   `usage:"With --cook-materials, remove cached shaders that no material uses."`,
	mirrors:       int    `usage:"Put this many mirrors in front of the camera, the first of them lying like a pond."`,
	probes:        int    `usage:"Put this many probes for reflections in front of the camera, with a shiny ball in each."`,
	mirror_scale:  f64    `usage:"Resolution of what is seen in mirrors, relative to the picture inside (default 0.5)."`,
	mirror_every:  int    `usage:"Draw what is seen in mirrors only in every so many frames (default 1)."`,
	environment:   string `usage:"File with date, place, sun, air, exposure and shadows, as saved in the F5 panel."`,
	date:          string `usage:"Date as year-month-day, such as 2026-06-21."`,
	time:          string `usage:"Local time, such as 18:45."`,
	time_speed:    f64    `usage:"Seconds of the world per real second (default 1)."`,
	latitude:      f64    `usage:"Degrees north; the default is where the camera starts on the planet."`,
	longitude:     f64    `usage:"Degrees east."`,
	utc:           f64    `usage:"Hours the local time is ahead of UTC (default from the longitude)."`,
	haze:          f64    `usage:"Metres one can see through the mist near the ground; 0 for none."`,
	ev:            f64    `usage:"Fixed exposure value at ISO 100 instead of the automatic one."`,
	quality:       render.Quality `usage:"Low, Medium, High (default), Ultra, Cinematic or Custom."`,
	custom:        string `usage:"File with the numbers of --quality=Custom, as saved in the F5 panel."`,
	budget:        f64    `usage:"Milliseconds of the GPU per frame to stay below; clouds, light and rain give way."`,
	lowest_scale:  f64    `usage:"With --budget, the internal resolution may go down to this, such as 0.5; it gives way before the rest."`,
	picture:       string `usage:"File with camera, grading, film and lens, as saved in the F6 panel."`,
	look:          string `usage:"Table of colours in the .cube format, laid over the graded picture."`,
	tone:          string `usage:"How light becomes display colours: AgX (default), ACES, Neutral, Filmic or Clipped."`,
	show:          render.Debug_View `usage:"Show a part of the light instead of the picture, such as Cascades or Tables."`,
	show_layer:    int    `usage:"Shadow map for --show=Shadow_Map, level for --show=Depth_Pyramid."`,
	fresh:         bool   `usage:"Start the window with the usual settings instead of those of last time, and keep none."`,
	settings:      bool   `usage:"Show the settings of the outdoors (F5)."`,
	show_picture:  bool   `usage:"Show the settings of the picture (F6)."`,
	show_materials: bool   `usage:"Start with the editor of materials (F8); in a picture, it is drawn as well."`,
	no_outdoors:   bool   `usage:"Plain colours before black: no sun, sky, air or light."`,
	no_shadows:    bool   `usage:"Turn the sun's shadows off."`,
	no_indirect:   bool   `usage:"No light that bounces off the ground."`,
	no_occlusion:  bool   `usage:"No near occlusion of the light from sky and ground."`,
	no_weather:    bool   `usage:"No clouds, rain, fog or snow."`,
	weather:       string `usage:"Fixed weather: Clear, Fair, Broken, Overcast, Drizzle, Heavy_Rain, Thunderstorm, Mist, Dense_Fog, Snow or Dusty. Without it, the weather follows from place and date."`,
	seed:          int    `usage:"Another number gives other natural weather (default 1)."`,
	cover:         f64    `usage:"Share of the sky under clouds, 0 to 1; with --weather."`,
	strike:        f64    `usage:"Lightning strikes this many metres ahead, on the 10th frame of --frames."`,
	aa:            render.Anti_Aliasing `usage:"Anti-aliasing: Off, FXAA, SMAA or Temporal (default), which also upscales."`,
	upscaler:      string `usage:"An upscaler of the platform instead of our own: MetalFX-Temporal or MetalFX-Spatial."`,
}

forest_of :: proc(o: Options) -> (f: forest.Forest) {
	f = forest.DEFAULT
	f.trees = o.forest
	f.rocks = o.rocks > 0 ? o.rocks : o.forest / 10
	if o.grass > 0 do f.grass = o.grass
	if o.tree_triangles > 0 do f.triangles = o.tree_triangles
	f.tree_reach, f.grass_reach, f.plain = o.tree_reach, o.grass_reach, o.plain_forest
	return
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

make_camera :: proc(o: Options, g: ^planet.Ground) -> (camera: Fly_Camera) {
	direction, heading := find_start()
	altitude, pitch: f64
	if o.map_file != "" || with_landscape(o) {
		// South of the middle of the map, looking across it.
		size := o.map_file != "" ? o.map_size * 1000 : landscape_width(o)
		center, _ := find_plain(size)
		heading = linalg.normalize([3]f64{0, 0, 1} - center * center.z)
		if with_landscape(o) && o.place != "" {
			// --place counts from the north-west corner, as for a world.
			east := linalg.cross(heading, center)
			x, _, y := strings.partition(o.place, ",")
			u, _ := strconv.parse_f64(x)
			v, _ := strconv.parse_f64(y)
			center = linalg.normalize(center + (east * (u - 0.5) + heading * (0.7 - v)) * (size / render.EARTH_RADIUS))
		}
		direction = linalg.normalize(center - heading * (size * (with_landscape(o) ? 0.2 : 0.4) / render.EARTH_RADIUS))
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
	turn(&camera, math.to_radians(o.yaw))
	if o.at != "" {
		v: [7]f64
		rest := o.at
		for &x in v {
			part, _ := strings.split_iterator(&rest, ",")
			ok: bool
			if x, ok = strconv.parse_f64(part); !ok {
				fmt.eprintln("--at needs seven numbers, as copied by F4")
				os.exit(1)
			}
		}
		camera.position = {v[0], v[1], v[2]}
		camera.heading = {v[3], v[4], v[5]}
		camera.pitch = v[6]
		turn(&camera, math.to_radians(o.yaw))
	}
	return
}

// What the window was left with, for the next start. Options on the command line go before it, and pictures and
// measurements never read it.
LAST_CHOICES :: "captures/last_settings.json"
LAST_PICTURE :: "captures/last_picture.json"

Kept :: struct {
	choices: render.Choices,
	picture: render.Picture,
	tone:    render.Tone,
	probes:  f64, // a sum that changes with any of their numbers
	still:   f64, // seconds since the last change
	saved:   bool,
}

what_is_set :: proc(r: ^render.Renderer) -> (k: Kept) {
	k.choices, k.picture, k.tone = render.choices_of(r), r.picture, r.tone
	for p, i in r.reflections.probes {
		numbers := [?]f64{1, p.place.x, p.place.y, p.place.z, p.size.x, p.size.y, p.size.z, p.eye.x, p.eye.y, p.eye.z, p.fade, p.priority, f64(int(p.ball)), f64(int(p.moving)), f64(int(p.off))}
		for x, j in numbers do k.probes += x * f64(i * len(numbers) + j + 1)
	}
	return
}

// Writes what was changed once it has rested for a moment, so nothing is lost if the program does not end well.
keep_settings :: proc(k: ^Kept, r: ^render.Renderer, compared: bool, dt: f64, at_once := false) {
	if compared do return // the panel shows the picture without its settings
	now := what_is_set(r)
	if now.choices != k.choices || now.picture != k.picture || now.tone != k.tone || now.probes != k.probes do k^ = now
	k.still += dt
	if k.saved || !(at_once || k.still > 1) do return
	k.saved = true
	_ = os.make_directory("captures")
	if problem := render.save_choices(LAST_CHOICES, k.choices); problem != "" do fmt.eprintln(problem)
	if problem := render.save_picture_file(LAST_PICTURE, {k.tone, k.picture, r.volumes, r.reflections.probes}); problem != "" do fmt.eprintln(problem)
}

// Marks options that were not given.
UNSET :: -1e9

// Date, place, sun and air from the options. `anchor` is the spot of the planet that
// lies at the latitude and longitude; without those, the place is where the camera starts.
make_environment :: proc(o: Options, start: [3]f64) -> (e: environment.Environment, anchor: [3]f64) {
	fail :: proc(message: string) {
		fmt.eprintln(message)
		os.exit(1)
	}
	e = environment.DEFAULT
	anchor = linalg.normalize(o.world != "" ? WORLD_CENTER : start)
	e.latitude, e.longitude = environment.direction_place(anchor)
	e.clock.utc_offset = UNSET
	if o.environment != "" && os.exists(o.environment) {
		if problem := environment.load(o.environment, &e); problem != "" do fail(problem)
	}
	if o.latitude != UNSET do e.latitude = o.latitude
	if o.longitude != UNSET do e.longitude = o.longitude
	if o.utc != UNSET do e.clock.utc_offset = o.utc
	if e.clock.utc_offset == UNSET do e.clock.utc_offset = math.round(e.longitude / 15)
	if o.time_speed != UNSET do e.clock.speed = o.time_speed
	if o.date != "" {
		rest := o.date
		numbers: [3]int
		for &n in numbers {
			part, _ := strings.split_iterator(&rest, "-")
			ok: bool
			if n, ok = strconv.parse_int(part, 10); !ok do fail("--date needs a year, a month and a day, such as 2026-06-21")
		}
		e.clock.year, e.clock.month, e.clock.day = numbers.x, numbers.y, numbers.z
	}
	if o.time != "" {
		hours, _, minutes := strings.partition(o.time, ":")
		h, h_ok := strconv.parse_f64(hours)
		m, m_ok := strconv.parse_f64(minutes != "" ? minutes : "0")
		if !h_ok || !m_ok do fail("--time needs hours and minutes, such as 18:45")
		e.clock.hours = h + m / 60
	}
	if o.weather != "" {
		preset, known := reflect.enum_from_name(environment.Preset, o.weather)
		if !known do fail(fmt.tprintf("--weather=%s is unknown; see --help", o.weather))
		e.weather.mode, e.weather.chosen = .Chosen, environment.PRESETS[preset]
	}
	if o.cover != UNSET do e.weather.chosen.cover = o.cover
	if o.seed != 0 do e.weather.seed = o.seed
	if o.haze > 0 do e.atmosphere.haze = 3.912 / o.haze // Koschmieder: contrast falls to 2 percent
	if o.ev != UNSET do e.exposure.metering, e.exposure.ev = .Manual, o.ev
	if changed := environment.validate(&e); len(changed) > 0 do fail(changed[0])
	return
}

// Copies the options that show exactly this view again.
copy_view :: proc(window: ^sdl3.Window, panel: ^overlay.Overlay, c: Fly_Camera) {
	text := fmt.ctprintf("--at=%.3f,%.3f,%.3f,%.6f,%.6f,%.6f,%.5f", c.position.x, c.position.y, c.position.z,
		c.heading.x, c.heading.y, c.heading.z, c.pitch)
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

run_headless :: proc(r: ^render.Renderer, o: Options, movers: ^Movers, crowds: ^Crowds, play: ^Play, land: ^render.Shown_Landscape) -> bool {
	ground := render.make_ground(r.settings)
	camera := make_camera(o, &ground)
	target := gpu.create_texture({
		label = "output", width = o.width, height = o.height,
		format = .BGRA8, usage = {.Target}, cpu_read = true,
	})
	if land != nil && land.windows != nil {
		// Finer samples lie a little higher or lower than the coarse ones the camera was put on.
		render.finish_windows(r, land, camera.position)
		ground = render.make_ground(r.settings)
		camera = make_camera(o, &ground)
	}
	view := camera_basis(&camera)

	if play.on {
		// The first build of the scripts has to be there before anything is measured or shown.
		for i := 0; len(play.workshop.loaded) == 0 && i < 3000; i += 1 {
			play_step(play, 0, {}, &camera)
			time.sleep(10 * time.Millisecond)
		}
		play_step(play, 0, {}, &camera)
		if len(play.workshop.loaded) == 0 do return false
	}

	// Let streaming settle first. Debug views come after that, because they keep the exposure as it was.
	show := r.debug
	r.debug = .None
	settled := 0
	for ; settled < 600; settled += 1 {
		gpu.autorelease_scope()
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		gpu.begin_frame()
		render.render(r, view, target)
		gpu.end_frame()
		if render.textures_cooking(r) {
			settled = -1 // that is no matter of frames
			time.sleep(5 * time.Millisecond)
			continue
		}
		// Temporal filtering needs a while to converge on a still picture.
		if r.settings.materials != nil && render.materials_pending(r.settings.materials) > 0 || render.pictures_pending(r) + render.mips_pending(r) > 0 do continue
		if settled > (o.aa == .Off ? 4 : 70) && (o.no_terrain || (r.terrain.planet.pending == 0 && len(r.terrain.planet.new_tiles) == 0 && render.scatter_pending(r) == 0 && render.shadows_pending(r) == 0)) && render.crowd_pending(r) == 0 do break
	}
	if n := render.pictures_pending(r); n > 0 do fmt.eprintfln("%d pictures and pages are still on their way", n)
	if m := r.settings.materials; m != nil {
		for g in m.groups do if g.problem != "" do fmt.eprintfln("%s: %s", m.set.materials[g.master].name, g.problem)
		for problem in render.picture_problems(m) do fmt.eprintln(problem)
	}
	r.debug = show
	if show != .None do for _ in 0 ..< 40 {
		gpu.autorelease_scope()
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		gpu.begin_frame()
		render.render(r, view, target)
		gpu.end_frame()
	}
	if !o.no_terrain {
		fmt.printfln("streaming: %d frames, %d tiles in use, %d waiting, %d patches, %d triangles", settled,
			r.terrain.planet.in_use, r.terrain.planet.pending,
			len(r.terrain.planet.draws), len(r.terrain.planet.draws) * planet.QUADS * planet.QUADS * 2)
	}

	if o.forest > 0 {
		n := render.scatter_count(r, camera.position)
		fmt.printfln("made-up forest: %d trees, %d stones, %d tufts of grass around the camera; %d drawn with %d triangles, %d left out", n.standing[.Trees], n.standing[.Shrubs], n.standing[.Herbs], n.drawn, n.triangles, n.lost)
	}
	if o.crowd != .None && o.crowd_steps != .Bodies {
		n := render.crowd_count(r)
		fmt.printfln("crowd: %d drawn with %d triangles, levels %v; %v", n.drawn, n.triangles, n.levels, r.crowd.numbers)
	}
	if o.capture != "" {
		gpu.wait_idle()
		if !gpu.start_capture(o.capture) do return false
		gpu.begin_frame()
		render.render(r, view, target)
		gpu.end_frame()
		gpu.stop_capture()
		fmt.println("recorded a frame in", o.capture)
	}
	profile.reset(gpu.FRAMES_IN_FLIGHT)
	panel := new(overlay.Overlay)
	if (o.profiler || o.settings || o.show_picture || o.show_materials || o.show_landscape) && !overlay.init(panel, 1) do return false
	panel.visible, panel.outdoors.visible, panel.picture.visible = o.profiler, o.settings, o.show_picture
	panel.editor.visible = o.show_materials
	panel.land.shown, panel.land.visible = land, o.show_landscape
	record: Texture_Record
	pages: ^render.Textures
	if all := render.textures_in_use(r); o.bench > 0 && len(all) > 0 do pages = all[0]
	if pages != nil do texture_record(&record, pages, begin = true)
	for i in 0 ..< max(o.bench, o.frames, o.profiler || o.settings || o.show_picture || o.show_materials || o.show_landscape ? 60 : 0) + gpu.FRAMES_IN_FLIGHT {
		gpu.autorelease_scope()
		profile.begin_frame()
		gpu.begin_frame()
		if o.fly != 0 {
			radius := linalg.length(camera.position)
			camera.position = linalg.normalize(camera.position + camera.heading * (o.fly / 60)) * radius
			view = camera_basis(&camera)
		}
		if o.jump != 0 && i % 60 == 59 {
			camera.position = linalg.normalize(camera.position + camera.heading * o.jump) * linalg.length(camera.position)
			view = camera_basis(&camera)
		}
		environment.advance(&r.env.clock, 1.0 / 60)
		if o.things > 0 do movers_step(movers, f64(i) / 60)
		crowds_step(crowds, i)
		if play.on {
			play_step(play, 1.0 / 60, {}, &camera)
			if play.game.camera.taken do view = camera_basis(&camera)
		}
		if o.strike > 0 && i == 10 do render.strike_lightning(r, camera.position + camera.heading * o.strike)
		if land != nil && !panel.land.visible do render.update_landscape(r, land, false, view.position)
		if panel.land.visible do overlay.landscape_hand(panel, r, view, {f32(o.width), f32(o.height)}, {f32(o.width) * 0.6, f32(o.height) * 0.6}, false)
		render.render(r, view, target)
		overlay.draw(panel, r, target, {})
		gpu.end_frame()
		if pages != nil do texture_record(&record, pages)
		if i < o.frames && o.shot != "" {
			gpu.wait_idle()
			base, end := o.shot, ""
			if dot := strings.last_index(o.shot, "."); dot > 0 do base, end = o.shot[:dot], o.shot[dot:]
			save_picture(target, fmt.tprintf("%s_%03d%s", base, i, end)) or_return
		}
	}
	gpu.wait_idle()
	profile.toggle_pause()

	ok := true
	if o.bench > 0 {
		cost := gpu.compile_cost()
		fmt.printfln("%d pipelines: %.2f s to read the shaders, %.2f s to finish them for this GPU", cost.pipelines, cost.reading, cost.finishing)
		report := profile.make_report()
		profile.print_report(report)
		if pages != nil do texture_report(&record, pages)
		if n := render.grass_count(r); n.cells > 0 do fmt.printfln("grass: %d blades (%v) in %d cells (%d more hidden) and %d batches, %d triangles, %d lost", n.blades[0] + n.blades[1] + n.blades[2], n.blades, n.cells, n.hidden, n.batches, n.triangles, n.lost)
		if g := &r.terrain.pages; r.settings.ground_pages do fmt.printfln("ground pages: %v, room for %d", g.numbers, len(g.places))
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
	if strings.has_suffix(o.shot, ".exr") {
		problem := render.save_light(r, o.shot, {o.width, o.height})
		if problem != "" do fmt.eprintln(problem)
		ok &= problem == ""
	} else if o.shot != "" do ok &= save_picture(target, o.shot)
	return ok
}

save_picture :: proc(t: gpu.Texture, file: string) -> bool {
	w, h := t.desc.width, t.desc.height
	pixels := gpu.fetch_texture(t, 4)
	defer delete(pixels)
	path := strings.clone_to_cstring(file, context.temp_allocator)
	surface := sdl3.CreateSurfaceFrom(c.int(w), c.int(h), .BGRX32, raw_data(pixels), c.int(w * 4))
	defer sdl3.DestroySurface(surface)
	saved := strings.has_suffix(file, ".bmp") ? sdl3.SaveBMP(surface, path) : sdl3.SavePNG(surface, path)
	if !saved do fmt.eprintln("could not write", file)
	return saved
}

// Saves the last frame in the size it was drawn in.
save_view :: proc(r: ^render.Renderer, picture: gpu.Texture, exr: bool) -> string {
	_ = os.make_directory("captures")
	size := [2]int{picture.desc.width, picture.desc.height}
	name := fmt.tprintf("captures/picture-%dx%d-%d.%s", size.x, size.y, time.to_unix_seconds(time.now()), exr ? "exr" : "png")
	if exr do if problem := render.save_light(r, name, size); problem != "" do return problem
	if !exr && !save_picture(picture, name) do return "could not save the picture"
	return fmt.tprintf("saved %s", name)
}

// Keys that boxes with text know.
box_key :: proc(code: sdl3.Scancode) -> (key: mu.Key, ok: bool) {
	#partial switch code {
	case .LSHIFT, .RSHIFT:           return .SHIFT, true
	case .LCTRL, .RCTRL, .LGUI, .RGUI: return .CTRL, true
	case .LALT, .RALT:               return .ALT, true
	case .BACKSPACE:                 return .BACKSPACE, true
	case .DELETE:                    return .DELETE, true
	case .RETURN, .KP_ENTER:         return .RETURN, true
	case .LEFT:                      return .LEFT, true
	case .RIGHT:                     return .RIGHT, true
	case .HOME:                      return .HOME, true
	case .END:                       return .END, true
	case .A:                         return .A, true
	case .X:                         return .X, true
	case .C:                         return .C, true
	case .V:                         return .V, true
	}
	return
}

save_trace :: proc(panel: ^overlay.Overlay) {
	_ = os.make_directory("captures")
	name := fmt.tprintf("captures/trace-%d.json", time.to_unix_seconds(time.now()))
	overlay.set_message(panel, profile.write_trace(name) ? fmt.tprintf("saved %s", name) : "could not save the trace")
}

run_window :: proc(r: ^render.Renderer, o: Options, window: ^sdl3.Window, movers: ^Movers, crowds: ^Crowds, play: ^Play, land: ^render.Shown_Landscape) {
	settings := r.settings
	surface := render.make_ground(settings)
	camera := make_camera(o, &surface)
	panel := new(overlay.Overlay)
	if !overlay.init(panel, max(1, sdl3.GetWindowPixelDensity(window))) do return
	panel.visible, panel.outdoors.visible, panel.picture.visible = o.profiler, o.settings, o.show_picture
	panel.editor.visible = o.show_materials
	panel.outdoors.path = o.environment != "" ? o.environment : "captures/environment.json"
	panel.picture.path = o.picture != "" ? o.picture : "captures/picture.json"
	terrain := settings.terrain
	panel.land.shown, panel.land.visible = land, o.show_landscape
	panel.land.path = o.landscape_file != "" ? o.landscape_file : "captures/landscape.land"
	captured, running := false, true
	shaping, looking := false, false // the left button works on the land; the right one looks around meanwhile
	previous := time.tick_now()
	title_time: f64
	title_frames: int
	preview: render.Preview
	defer render.preview_destroy(&preview)
	wanted := panel.picture.size // of the picture; zero for that of the window
	if o.size != "" do panel.picture.size, _ = parse_size(o.size)
	drawn := [2]int{1280, 720} // of the last picture
	kept := what_is_set(r)
	kept.saved = true

	for running {
		gpu.autorelease_scope()
		free_all(context.temp_allocator)
		looked, rolled: [2]f64 // for scripts
		profile.begin_frame()
		events := profile.zone("events")
		event: sdl3.Event
		for sdl3.PollEvent(&event) {
			#partial switch event.type {
			case .QUIT:
				running = false
			case .MOUSE_BUTTON_DOWN:
				if captured do continue
				if panel.land.visible && land != nil && event.button.button == sdl3.BUTTON_RIGHT && !shaping {
					captured, looking = true, true
					_ = sdl3.SetWindowRelativeMouseMode(window, true)
					continue
				}
				if overlay.mouse_down(panel, i32(event.button.x), i32(event.button.y)) do continue
				if panel.land.visible && land != nil {
					shaping = event.button.button == sdl3.BUTTON_LEFT
					continue
				}
				captured = true
				_ = sdl3.SetWindowRelativeMouseMode(window, true)
			case .MOUSE_BUTTON_UP:
				if event.button.button == sdl3.BUTTON_LEFT do shaping = false
				if looking && event.button.button == sdl3.BUTTON_RIGHT {
					captured, looking = false, false
					_ = sdl3.SetWindowRelativeMouseMode(window, false)
				}
				if !captured do mu.input_mouse_up(&panel.ui, i32(event.button.x), i32(event.button.y), .LEFT)
			case .MOUSE_MOTION:
				if captured do looked += {f64(event.motion.xrel), f64(event.motion.yrel)}
				if captured && play.game.camera.taken {
					// Scripts say where the camera looks.
				} else if captured {
					turn(&camera, -f64(event.motion.xrel) * 0.002)
					camera.pitch = clamp(camera.pitch - f64(event.motion.yrel) * 0.002, -1.55, 1.55)
				} else {
					mu.input_mouse_move(&panel.ui, i32(event.motion.x), i32(event.motion.y))
				}
			case .MOUSE_WHEEL:
				if captured do rolled.y += f64(event.wheel.y)
				if !captured && overlay.wants_mouse(panel, i32(event.wheel.mouse_x), i32(event.wheel.mouse_y)) {
					mu.input_scroll(&panel.ui, 0, i32(event.wheel.y * -30))
				} else do camera.speed = clamp(camera.speed * math.pow(1.15, f64(event.wheel.y)), 0.01, 50)
			case .TEXT_INPUT:
				if !captured && overlay.wants_keys(panel) do mu.input_text(&panel.ui, string(event.text.text))
			case .KEY_UP:
				if key, there := box_key(event.key.scancode); there do mu.input_key_up(&panel.ui, key)
				panel.editor.shift = event.key.mod & sdl3.KMOD_SHIFT != {}
			case .KEY_DOWN:
				panel.editor.shift = event.key.mod & sdl3.KMOD_SHIFT != {}
				if !captured && overlay.wants_keys(panel) && event.key.scancode != .ESCAPE {
					if key, there := box_key(event.key.scancode); there do mu.input_key_down(&panel.ui, key)
					continue
				}
				if !captured && panel.editor.visible {
					command := event.key.mod & (sdl3.KMOD_GUI | sdl3.KMOD_CTRL) != {}
					#partial switch event.key.scancode {
					case .DELETE, .BACKSPACE: overlay.editor_key(panel, .Delete)
					case .Z: if command do overlay.editor_key(panel, panel.editor.shift ? .Redo : .Undo)
					case .D: if command do overlay.editor_key(panel, .Double)
					case .HOME: overlay.editor_key(panel, .Frame)
					}
				}
				if !captured && panel.land.visible && !panel.editor.visible {
					command := event.key.mod & (sdl3.KMOD_GUI | sdl3.KMOD_CTRL) != {}
					#partial switch event.key.scancode {
					case .Z: if command do overlay.landscape_key(panel, event.key.mod & sdl3.KMOD_SHIFT != {} ? .Redo : .Undo)
					case .LEFTBRACKET: overlay.landscape_key(panel, .Smaller)
					case .RIGHTBRACKET: overlay.landscape_key(panel, .Larger)
					case .RETURN: overlay.landscape_key(panel, .Finish)
					}
				}
				#partial switch event.key.scancode {
				case .ESCAPE:
					// First the pointer, then the panels. It never closes the program: that would lose everything set in them.
					if !captured do panel.visible, panel.outdoors.visible, panel.picture.visible, panel.editor.visible, panel.land.visible = false, false, false, false, false
					captured, looking, shaping = false, false, false
				case .F1: panel.visible = !panel.visible
				case .F2: profile.toggle_pause()
				case .F3: save_trace(panel)
				case .F5: panel.outdoors.visible = !panel.outdoors.visible
				case .F6: panel.picture.visible = !panel.picture.visible
				case .F7: panel.picture.wish = .Save_PNG
				case .F8: panel.editor.visible = !panel.editor.visible
				case .F9: panel.land.visible, shaping = !panel.land.visible, false
				case .F4:
					copy_view(window, panel, camera)
					title_time, title_frames = -3, 0 // leave the message up for a while
				}
				// A panel is of no use without the pointer.
				#partial switch event.key.scancode {
				case .F1, .F5, .F6, .F8, .F9: if overlay.any_panel(panel) do captured = false
				}
				_ = sdl3.SetWindowRelativeMouseMode(window, captured)
			}
		}

		if !captured {
			// Where the pointer is, even if it has not moved since it came back.
			x, y: f32
			_ = sdl3.GetMouseState(&x, &y)
			mu.input_mouse_move(&panel.ui, i32(x), i32(y))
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
		// While somebody types, letters are letters, and with Command they are orders to the editor.
		if !captured && (overlay.wants_keys(panel) || (panel.editor.visible || panel.land.visible) && (keys[sdl3.Scancode.LGUI] || keys[sdl3.Scancode.RGUI] || keys[sdl3.Scancode.LCTRL])) do move = {}
		if typing := !captured && overlay.wants_keys(panel); typing != sdl3.TextInputActive(window) {
			if typing do _ = sdl3.StartTextInput(window)
			else do _ = sdl3.StopTextInput(window)
		}
		if play.on && play.game.camera.taken do move = {}
		camera.position += move * speed * dt
		up = linalg.normalize(camera.position)
		camera.position = up * max(linalg.length(camera.position), ground_radius(&surface, up, terrain) + 1.8)
		w, h: c.int
		_ = sdl3.GetWindowSizeInPixels(window, &w, &h)
		gpu.resize_surface(int(w), int(h))
		if panel.picture.size != wanted {
			// Only after it is known to fit, so the size is refused and not made smaller.
			problem := panel.picture.size == {} || r.scene.native == nil ? "" : render.size_problem(r, drawn, panel.picture.size, int(o.memory_limit * 1e9))
			if r.scene.native == nil && panel.picture.size != {} && max(panel.picture.size.x, panel.picture.size.y) > gpu.largest_texture() do problem = "this GPU has no textures as large as that"
			if problem != "" {
				panel.picture.size = wanted
				delete(panel.picture.told)
				panel.picture.told = strings.clone(problem)
				fmt.eprintln(problem)
			} else if r.scene.native != nil || panel.picture.size == {} do wanted = panel.picture.size // at the start, one frame comes first to know its memory
			if wanted == {} do render.preview_destroy(&preview)
		}
		{
			// The land changes before anything of this frame is drawn.
			x, y: f32
			_ = sdl3.GetMouseState(&x, &y)
			density := max(1, sdl3.GetWindowPixelDensity(window))
			if land != nil && min(w, h) > 0 do overlay.landscape_hand(panel, r, camera_basis(&camera), {f32(w), f32(h)} / density, captured ? {-1, -1} : {x, y}, shaping && !captured)
		}
		wish := panel.picture.wish
		panel.picture.wish = .None
		size := wanted
		if size == {} do size = {int(w), int(h)}
		if wish != .None && min(size.x, size.y) > 0 {
			// Between two frames of the window, which keeps what it shows. So none of this is in the times of a frame.
			delete(panel.picture.told)
			if wish == .Measure do panel.picture.told = strings.clone(measure_view(r, camera_basis(&camera), size, "captures"))
			else {
				picture := render.preview_picture(&preview, size)
				gpu.begin_frame()
				render.render(r, camera_basis(&camera), picture, dt)
				gpu.end_frame()
				panel.picture.told = strings.clone(save_view(r, picture, wish == .Save_EXR))
			}
			fmt.println(panel.picture.told)
			if wanted == {} do render.preview_destroy(&preview)
			profile.reset(10)
			_ = time.tick_lap_time(&previous)
			continue
		}
		gpu.begin_frame()
		action: overlay.Action
		if output, ok := gpu.acquire_surface(); ok {
			environment.advance(&r.env.clock, dt)
			if o.things > 0 do movers_step(movers, r.seconds + dt)
			crowds_step(crowds, int(r.seconds * 60))
			play_step(play, dt, captured ? play_input(keys, looked, rolled) : {}, &camera)
			if wanted != {} {
				render.render(r, camera_basis(&camera), render.preview_picture(&preview, wanted), dt)
				render.preview_draw(&preview, output)
				drawn = wanted
			} else {
				render.render(r, camera_basis(&camera), output, dt)
				drawn = {output.desc.width, output.desc.height}
			}
			action = overlay.draw(panel, r, output, {
				{"terrain", &settings.terrain},
				{"models", &settings.scatter},
				{"grass", &settings.grass},
				{"outdoors", &settings.outdoors},
				{"shadows", &settings.shadows},
				{"glare", &settings.glare},
				{"indirect", &settings.indirect},
				{"occlusion", &settings.occlusion},
				{"weather", &settings.weather},
			})
		}
		gpu.end_frame()
		#partial switch action {
		case .Save_Trace: save_trace(panel)
		case .Switches_Changed:
			terrain = settings.terrain
			env, anchor := r.env, r.anchor
			// The picture stays as it was set, and its volumes change owner.
			picture, tone, volumes := r.picture, r.tone, r.volumes
			r.volumes = {}
			choices, crowd_look := render.choices_of(r), r.crowd_look
			mirrors, probes := slice.clone_to_dynamic(r.reflections.mirrors[:]), slice.clone(r.reflections.probes[:], context.temp_allocator)
			render.destroy(r)
			if !render.init(r, settings, env, anchor) do return
			r.picture, r.tone, r.volumes = picture, tone, volumes
			render.apply_choices(r, choices)
			r.crowd_look = crowd_look
			delete(r.reflections.mirrors)
			r.reflections.mirrors = mirrors
			render.replace_probes(r, probes)
			if o.look != "" do _ = render.load_look(r, o.look)
			profile.reset(60)
		}
		if panel.outdoors.visible && (panel.outdoors.quality != r.settings.quality || panel.outdoors.apply) {
			panel.outdoors.apply = false
			if !render.set_quality(r, panel.outdoors.quality, panel.outdoors.custom) do return
			settings.quality, settings.custom = r.settings.quality, r.settings.custom
			profile.reset(60)
		}
		settings.frame_budget, settings.lowest_scale = r.settings.frame_budget, r.settings.lowest_scale
		settings.anti_aliasing, settings.upscaler, settings.render_scale = r.settings.anti_aliasing, r.settings.upscaler, r.settings.render_scale

		if !o.fresh do keep_settings(&kept, r, panel.picture.apart, dt)

		title_time += dt
		title_frames += 1
		if title_time >= 0.5 {
			title := fmt.ctprintf("Oxygen3D | %.0f FPS | GPU %.2f ms | %.0f m above ground", f64(title_frames) / title_time,
				gpu.gpu_ms(), linalg.length(camera.position) - ground)
			_ = sdl3.SetWindowTitle(window, title)
			title_time, title_frames = 0, 0
		}
	}
	if !o.fresh do keep_settings(&kept, r, panel.picture.apart, 0, true)
	gpu.wait_idle()
}

main :: proc() {
	o := Options{aa = .Temporal, width = 2560, height = 1440, view = "ground", map_size = 10, map_height = 2600, map_low = GROUND_LEVEL, map_fade = 0.15, map_detail = 1, quality = .High, latitude = UNSET, longitude = UNSET, utc = UNSET, time_speed = UNSET, ev = UNSET, cover = UNSET}
	flags.parse_or_exit(&o, os.args, .Unix)
	if o.size != "" {
		size, ok := parse_size(o.size)
		if !ok {
			fmt.eprintfln("--size=%s is no size; use one such as 3840x2160 or 4K", o.size)
			os.exit(1)
		}
		o.width, o.height = size.x, size.y
	}

	if o.cook_materials do os.exit(cook_materials("assets/materials", o.sweep) ? 0 : 1)
	if o.scene != .None && o.altitude == 0 && o.at == "" do o.altitude = o.scene == .Vegetation ? 2.4 : 5.5
	if o.scene != .None && o.pitch == 0 && o.at == "" do o.pitch = o.scene == .Vegetation ? -4 : 1
	settings := render.DEFAULT_SETTINGS
	settings.terrain = !o.no_terrain
	settings.procedural = !o.only_map && o.world == ""
	settings.anti_aliasing, settings.upscaler = o.aa, o.upscaler
	settings.outdoors = !o.no_outdoors
	settings.shadows = !o.no_shadows
	settings.quality = o.quality
	settings.memory_budget = int(o.gpu_budget * 1e6)
	settings.ground_pages = o.ground_pages
	settings.grass = o.blades
	settings.frame_budget = o.budget
	settings.lowest_scale = o.lowest_scale > 0 ? f32(clamp(o.lowest_scale, 0.35, 1)) : 0
	if o.custom != "" {
		settings.custom = render.quality_settings(render.DEFAULT_SETTINGS)
		if problem := render.load_quality(o.custom, &settings.custom); problem != "" {
			fmt.eprintln(problem)
			os.exit(1)
		}
		settings.quality = .Custom
	}
	settings.weather = !o.no_weather
	settings.indirect = !o.no_indirect
	settings.occlusion = !o.no_occlusion
	settings.render_scale = o.scale > 0 ? f32(clamp(o.scale, 0.25, 1)) : o.aa != .Temporal && o.upscaler == "" ? 1 : settings.render_scale

	last: Maybe(render.Choices)
	if o.shot == "" && o.bench == 0 && o.suite == "" && !o.fresh && os.exists(LAST_CHOICES) {
		c := render.Choices{settings.anti_aliasing, settings.upscaler, settings.render_scale, settings.frame_budget, settings.lowest_scale, settings.quality, settings.custom, {}, render.DEFAULT_REFLECTIONS, environment.DEFAULT.exposure.white}
		given := c
		if problem := render.load_choices(LAST_CHOICES, &c); problem != "" do fmt.eprintfln("%s; starting with the usual settings", problem)
		else {
			last = c
			if o.aa != .Temporal || o.upscaler != "" || o.scale > 0 do c.anti_aliasing, c.upscaler, c.render_scale = given.anti_aliasing, given.upscaler, given.render_scale
			if o.budget > 0 do c.frame_budget, c.lowest_scale = given.frame_budget, given.lowest_scale
			if o.quality != .High || o.custom != "" do c.quality, c.custom = given.quality, given.custom
			render.choose_settings(&settings, c)
		}
	}
	headless := o.shot != "" || o.bench > 0 || o.suite != ""
	window: ^sdl3.Window
	layer: rawptr
	if !headless {
		if !sdl3.Init({.VIDEO}) {
			fmt.eprintln("SDL:", sdl3.GetError())
			os.exit(1)
		}
		window = sdl3.CreateWindow("Oxygen3D", 1280, 720, {.METAL, .RESIZABLE, .HIGH_PIXEL_DENSITY, .HIDDEN}) // shown when there is something to show, as it cannot answer before
		if window == nil {
			fmt.eprintln("SDL:", sdl3.GetError())
			os.exit(1)
		}
		layer = sdl3.Metal_GetLayer(sdl3.Metal_CreateView(window))
	}

	profile.init(history = o.suite != "" ? SUITE_FRAMES + 8 : profile.HISTORY)
	r := new(render.Renderer)
	if !gpu.init(layer, "build/shaders") do os.exit(1)
	if headless && max(o.width, o.height) > gpu.largest_texture() {
		fmt.eprintfln("%dx%d is more than the %d pixels this GPU allows", o.width, o.height, gpu.largest_texture())
		os.exit(1)
	}
	maps: render.Maps
	shaped: ^render.Shown_Landscape
	if o.world != "" && settings.terrain {
		file, problem := render.load_world(fmt.tprintf("%s/world.json", o.world), WORLD_CENTER)
		if problem == "" do maps, problem = render.load_maps({file})
		if problem != "" {
			fmt.eprintln(problem)
			os.exit(1)
		}
		settings.maps = &maps
	} else if with_landscape(o) && settings.terrain {
		problem: string
		shaped, problem = make_landscape(o, &maps)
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
	// The ground and the materials read their pictures from the same pages.
	textures: ^render.Textures
	if !o.whole_textures && (settings.terrain && !o.no_material || o.scene != .None) {
		pages := render.DEFAULT_TEXTURES
		if o.page_layers > 0 do pages.folder_layers = o.page_layers
		if o.page_copies > 0 do pages.per_frame = o.page_copies
		if o.page_cells > 0 do pages.cells = o.page_cells
		if o.page_ahead != 0 do pages.ahead = max(o.page_ahead, 0)
		textures = new(render.Textures)
		render.open_textures(textures, pages)
	}
	material: render.Material
	if settings.terrain && !o.no_material {
		path := o.material != "" ? o.material : "assets/ground/material.json"
		problem: string
		material, problem = render.load_material(path, textures)
		if problem == "" do settings.material = &material
		else if o.material != "" {
			fmt.eprintln(problem)
			os.exit(1)
		} else do fmt.eprintfln("%s; run assets/ground/fetch.py for ground textures", problem)
	}
	models: render.Models
	if settings.terrain && o.forest > 0 {
		start := render.make_ground(settings)
		camera := make_camera(o, &start)
		problem: string
		if models, problem = forest.make_models(forest_of(o), linalg.normalize(camera.position), o.whole_textures); problem != "" {
			fmt.eprintln(problem)
			os.exit(1)
		}
		settings.models = &models
	} else if settings.terrain && !o.no_models {
		path := o.models != "" ? o.models : "assets/models/forest.json"
		problem: string
		models, problem = render.load_models(path, o.whole_textures)
		if problem == "" do settings.models = &models
		else if o.models != "" {
			fmt.eprintln(problem)
			os.exit(1)
		} else do fmt.eprintfln("%s; run tools/models.py for trees and stones", problem)
	}
	start := render.make_ground(settings)
	first := make_camera(o, &start)
	movers: Movers
	if o.things > 0 || o.mirrors > 0 || o.probes > 0 {
		movers_start(&movers, o.things, &first, &start, settings.terrain)
		settings.things = &movers.things
	}
	if o.crowd_count <= 0 do o.crowd_count = 100_000
	env, anchor := make_environment(o, first.position)
	if o.suite != "" do os.exit(run_suite(o, settings, env, anchor) ? 0 : 1)
	crowds: Crowds
	if o.crowd != .None {
		crowds_start(&crowds, o.crowd, o.crowd_count, &first, &start, o.crowd_steps == .Bodies)
		if o.crowd_steps != .Bodies do settings.crowd = &crowds.crowd
		else if settings.things == nil do settings.things = &crowds.things
	}
	scenes: Scenes
	if o.scene != .None {
		if problem := scenes_start(&scenes, o.scene, o.only, &first, &start, settings.terrain, o.whole_textures, o.picture_folders, textures); problem != "" {
			fmt.eprintln(problem)
			os.exit(1)
		}
		// Whatever stands in a landscape goes into it without a hard line.
		if shaped != nil && !o.no_soil do for &b in scenes.things.bodies do render.rest_on_ground(shaped, &start, settings.material, &b, f32(clamp(b.size * 0.3, 0.05, 1.2)))
		if o.bare {
			for &b in scenes.things.bodies do b.material = 0
			clear(&scenes.things.decals)
		}
		settings.things, settings.materials = &scenes.things, &scenes.materials
	}
	play: Play
	if o.scripts != "" {
		if !os.is_dir(o.scripts) {
			fmt.eprintfln("--scripts=%s is no folder", o.scripts)
			os.exit(1)
		}
		own := new(render.Things)
		if settings.things == nil do settings.things = own
		else {
			fmt.eprintln("--scripts cannot be used together with --things, --mirrors, --probes, --scene or --crowd-steps=Bodies yet")
			os.exit(1)
		}
		play_start(&play, o.scripts, own, &first, &start, settings.terrain)
	}
	if !render.init(r, settings, env, anchor) do os.exit(1)
	crowds_look(r, o.crowd_steps, o.crowd_error)
	place_reflections(r, &movers.things, o.mirrors, o.probes, &first, &start, settings.terrain)
	if o.mirror_scale > 0 do r.reflections.look.mirror_scale = o.mirror_scale
	if o.mirror_every > 0 do r.reflections.look.mirror_every = o.mirror_every
	if c, there := last.?; there do render.apply_choices(r, c)
	picture_path := o.picture != "" ? o.picture : headless || o.fresh ? "" : LAST_PICTURE
	if picture_path != "" && os.exists(picture_path) {
		file := render.Picture_File{tone = r.tone, picture = r.picture}
		if problem := render.load_picture_file(picture_path, &file); problem != "" {
			fmt.eprintln(problem)
			if o.picture != "" do os.exit(1)
		}
		r.tone, r.picture, r.volumes = file.tone, file.picture, file.volumes
		if len(file.probes) > 0 do render.replace_probes(r, file.probes[:])
		delete(file.probes)
	}
	if o.tone != "" {
		known: bool
		if r.tone, known = reflect.enum_from_name(render.Tone, o.tone); !known {
			fmt.eprintfln("--tone=%s is unknown; see --help", o.tone)
			os.exit(1)
		}
	}
	if o.look != "" {
		if problem := render.load_look(r, o.look); problem != "" {
			fmt.eprintln(problem)
			os.exit(1)
		}
		if r.picture.look == 0 do r.picture.look = 1
	}
	r.debug, r.debug_layer = o.show, o.show_layer
	if headless {
		if !run_headless(r, o, &movers, &crowds, &play, shaped) do os.exit(1)
	} else {
		if !sdl3.ShowWindow(window) || !sdl3.RaiseWindow(window) do fmt.eprintln("SDL:", sdl3.GetError())
		fmt.println("Click to look around, WASD to move, Shift for faster, F1 F5 F6 F9 for panels (with fn where they are media keys), Esc for the pointer.")
		run_window(r, o, window, &movers, &crowds, &play, shaped)
		sdl3.Quit()
	}
	play_end(&play)
}
