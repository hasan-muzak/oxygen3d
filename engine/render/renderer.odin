// Turns a camera and a set of enabled features into a frame.
//
// Every feature is optional. A feature that is off owns no GPU memory, records
// no passes and is compiled out of the shaders of the features that are on.
package render

import "../environment"
import "../gpu"
import "../material"
import "../planet"
import "../profile"
import "core:math"
import "core:math/linalg"

EARTH_RADIUS :: 6_371_000.0
NEAR         :: 0.1

Settings :: struct {
	terrain:      bool,
	procedural:   bool,  // off leaves the height maps alone on an endless plain
	maps:         ^Maps, // height maps on the terrain; may be nil
	material:     ^Material, // textures of the ground; nil for plain colours
	models:       ^Models, // what stands on the ground; nil for nothing
	scatter:      bool,  // draw the models; needs the terrain
	grass:        bool,  // blades around the camera, where the material of the ground says so; needs the terrain and a material
	things:       ^Things, // what moves by itself; nil for nothing
	materials:    ^Materials, // of the things; nil for plain colours
	crowd:        ^Crowd, // many stiff things that live on the GPU; nil for nothing
	outdoors:     bool,  // sun, sky and air; off shows plain colours before black
	shadows:      bool,  // of the sun; needs outdoors and the terrain
	glare:        bool,  // around bright things; needs outdoors
	indirect:     bool,  // light that bounces off the ground; needs outdoors and the terrain
	occlusion:    bool,  // of light from all around by what stands close; needs outdoors
	weather:      bool,  // clouds and what comes with them; needs outdoors
	quality:      Quality, // of light, air and shadows
	custom:       Quality_Settings, // with Quality.Custom; zero stands for those of High
	frame_budget: f64,   // milliseconds of the GPU per frame to stay below, by doing less in clouds, light and rain; 0 for no limit
	anti_aliasing: Anti_Aliasing,
	memory_budget: int, // bytes that the engine may hold on the GPU; 0 for what the system advises. See memory.odin
	ground_pages: bool,  // mix the layers of the ground once and keep them, instead of for every pixel; see ground_pages.odin
	upscaler:     string, // one of gpu.upscalers(); empty for our own ways, which work everywhere
	render_scale: f32, // internal resolution relative to the output
	lowest_scale: f32, // with a frame_budget and Anti_Aliasing.Temporal or an upscaler, the resolution may go down to this; 0 keeps it
}

DEFAULT_SETTINGS :: Settings {
	terrain      = true,
	procedural   = true,
	scatter      = true,
	outdoors     = true,
	shadows      = true,
	glare        = true,
	indirect     = true,
	occlusion    = true,
	weather      = true,
	quality      = .High,
	anti_aliasing = .Temporal,
	render_scale = 0.67,
}

Camera :: struct {
	position:             [3]f64, // planet-centred, metres
	forward, right, up:   [3]f64, // orthonormal
	fov_y:                f64,    // radians
	cut:                  bool, // shows something else than in the last frame, such as after a jump; nothing of that is kept
}

// Must match Frame in shaders/common.slang.
Frame_Constants :: struct {
	view_proj:     matrix[4, 4]f32,
	ray_x:         [4]f32,
	ray_y:         [4]f32,
	ray_z:         [4]f32,
	view:          [4]f32,
	size:          [4]u32,
	previous:      matrix[4, 4]f32,
	camera_step:   [4]f32,
	jitter:        [4]f32,
	up:            [4]f32,
	sun:           [4]f32,
	sun_color:     [4]f32,
	air:           [4]f32,
	debug:         [4]u32,
	wind:          [4]f32,
	place:         [4]f32,
	wind_before:   [4]f32,
	eye:           [4]f32,
	clip:          [4]f32,
	gusts:         [4]f32,
	gusts_before:  [4]f32,
}

Renderer :: struct {
	settings:   Settings,

	// May change from frame to frame.
	env:         environment.Environment,
	anchor:      [3]f64, // the spot on the planet that lies at the latitude and longitude of the environment
	picture:     Picture, // what the camera makes of the light
	tone:        Tone,
	volumes:     [dynamic]Volume, // places that change the picture
	near:        Near_Look,
	reflections: Local_Reflections, // mirrors and probes, placed by the app
	smaa:        Smaa_Look, // with Anti_Aliasing.SMAA
	crowd_look:  Crowd_Look,
	grass_look:  Grass_Look,
	debug:       Debug_View,
	debug_layer: int,

	sun:        environment.Sun_State, // of this frame
	sampler:    gpu.Sampler,
	tiling:     gpu.Sampler,
	scene:      gpu.Texture, // luminance times exposure
	depth:      gpu.Texture,
	light:      gpu.Texture, // the picture of the last frame before the camera changes it; see save_light
	light_packed: bool, // compressed as in common.slang
	terrain:    Terrain,    // these are empty when off
	scatter:    Scatter,
	grass:      Grass,
	atmosphere: Atmosphere,
	sky_light:  Sky_Light,
	shadows:    Shadows,
	glare:      Glare,
	things:     Things_Draw,
	crowd:      Crowd_Draw,
	temporal:   Temporal,
	upscaling:  Upscaling,
	past:       Past,
	debug_before: Debug_View,
	lighting:   Lighting,
	occlusion:  Occlusion,
	exposure:   Exposure,
	shown:      Picture, // of this frame, with the volumes around the camera
	develop:    Develop,
	smaa_state: Smaa,
	indirect:   Indirect, // its maps of the ground serve the weather, too
	fog:        Fog,
	rain:       Precipitation,
	lightning:  Lightning,
	weather:    Weather_Field,
	clouds:     Clouds,
	look_scale: f64, // share of the screen's height that 1 m covers at 1 m
	quality:    Quality_Settings, // in use
	budget:     Budget,
	memory:     Memory_State,
	resolution: Resolution,
	scale:      f32, // internal resolution of this frame, relative to the output
	shift:      [2]f32, // of this frame, in pixels right and down
	work:       f64, // share of the work that may vary, see budget.odin
	frame:      u32,
	camera:     Camera, // of the last frame
	step:       f64, // seconds since the last frame
	seconds:    f64, // of real time, for what moves by itself
	gusts:      [3]f64, // how far they have come, in tiles of 512 m
}

init :: proc(r: ^Renderer, settings: Settings, env := environment.DEFAULT, anchor := [3]f64{}) -> bool {
	settings := settings
	settings.scatter &&= settings.terrain && settings.models != nil
	settings.grass &&= settings.terrain && settings.material != nil
	settings.shadows &&= settings.terrain && settings.outdoors
	settings.glare &&= settings.outdoors
	settings.weather &&= settings.outdoors
	settings.occlusion &&= settings.outdoors
	settings.indirect &&= settings.outdoors && settings.terrain
	check_upscaler(&settings)
	if settings.custom == {} do settings.custom = QUALITY[.High]
	validate_quality(&settings.custom)
	r.settings = settings
	r.env = env
	r.anchor = anchor != {} ? anchor : environment.place_direction(env.latitude, env.longitude)
	set_budgets()

	r.sampler = gpu.create_linear_sampler()
	r.tiling = gpu.create_repeating_sampler()
	if settings.weather do weather_init(&r.weather) or_return
	if settings.terrain do terrain_init(&r.terrain, settings) or_return
	if settings.scatter do scatter_init(&r.scatter, settings) or_return
	if with_grass(settings) do grass_init(&r.grass, settings) or_return
	r.grass_look = DEFAULT_GRASS
	if with_things(settings) do things_init(&r.things, settings) or_return
	if with_crowd(settings) do crowd_init(&r.crowd, settings) or_return
	r.crowd_look = DEFAULT_CROWD_LOOK
	if with_history(settings) do temporal_init(&r.temporal, settings) or_return
	light_init(r) or_return
	develop_init(&r.develop) or_return
	r.near = {1.5, 1}
	r.smaa = {.High, true}
	r.reflections.look = DEFAULT_REFLECTIONS
	r.picture, r.shown = NEUTRAL_PICTURE, NEUTRAL_PICTURE
	return true
}

destroy :: proc(r: ^Renderer) {
	gpu.wait_idle()
	light_destroy(r)
	weather_destroy(&r.weather)
	terrain_destroy(&r.terrain)
	scatter_destroy(&r.scatter)
	grass_destroy(&r.grass)
	things_destroy(&r.things)
	crowd_destroy(&r.crowd)
	temporal_destroy(&r.temporal)
	upscaling_destroy(&r.upscaling)
	reflections_destroy(&r.reflections)
	gpu.destroy_texture(&r.scene)
	gpu.destroy_texture(&r.depth)
	develop_destroy(&r.develop)
	smaa_destroy(&r.smaa_state)
	delete(r.volumes)
	gpu.destroy_sampler(&r.sampler)
	gpu.destroy_sampler(&r.tiling)
	r^ = {}
}

// Whether maps of the ground from above are needed.
@(private)
with_relief :: proc(s: Settings) -> bool {
	return s.outdoors && s.terrain && (s.indirect || s.weather)
}

// Everything whose size depends on the quality.
@(private)
light_init :: proc(r: ^Renderer) -> bool {
	s := r.settings
	q := quality_settings(s)
	r.quality = q
	lighting_init(&r.lighting, s) or_return
	exposure_init(&r.exposure, s.outdoors) or_return
	if !s.outdoors do return true
	atmosphere_init(&r.atmosphere, q, s.weather) or_return
	sky_light_init(&r.sky_light, q, s.weather) or_return
	if s.weather do clouds_init(&r.clouds, q) or_return
	if with_relief(s) do indirect_init(&r.indirect, q, s) or_return
	if s.weather {
		fog_init(&r.fog, q) or_return
		precipitation_init(&r.rain) or_return
		lightning_init(&r.lightning) or_return
	}
	if with_pyramid(s) do occlusion_init(&r.occlusion, s) or_return
	if s.shadows do shadows_init(&r.shadows, s, q) or_return
	if s.glare do glare_init(&r.glare) or_return
	return true
}

@(private)
light_destroy :: proc(r: ^Renderer) {
	atmosphere_destroy(&r.atmosphere)
	sky_light_destroy(&r.sky_light)
	shadows_destroy(&r.shadows)
	glare_destroy(&r.glare)
	lighting_destroy(&r.lighting)
	occlusion_destroy(&r.occlusion)
	exposure_destroy(&r.exposure)
	clouds_destroy(&r.clouds)
	indirect_destroy(&r.indirect)
	fog_destroy(&r.fog)
	precipitation_destroy(&r.rain)
	lightning_destroy(&r.lightning)
}

// Changes the quality of light, air and shadows. The world stays loaded.
set_quality :: proc(r: ^Renderer, quality: Quality, custom := Quality_Settings{}) -> bool {
	wanted := r.settings
	wanted.quality = quality
	if custom != {} do wanted.custom = custom
	validate_quality(&wanted.custom)
	if quality_settings(wanted) == r.quality {
		r.settings.quality, r.settings.custom = wanted.quality, wanted.custom
		return true
	}
	gpu.wait_idle()
	light_destroy(r)
	r.settings.quality, r.settings.custom = wanted.quality, wanted.custom
	light_init(r) or_return
	if r.scene.native != nil {
		lighting_resize(&r.lighting, r.scene.desc.width, r.scene.desc.height, r.settings.outdoors)
		if r.settings.weather do clouds_resize(&r.clouds, r.scene.desc.width, r.scene.desc.height)
		if with_pyramid(r.settings) do occlusion_resize(&r.occlusion, r.settings, r.scene.desc.width, r.scene.desc.height)
	}
	return true
}

@(private)
resize_targets :: proc(r: ^Renderer, output: gpu.Texture) {
	w := max(1, int(f32(output.desc.width) * r.scale + 0.5))
	h := max(1, int(f32(output.desc.height) * r.scale + 0.5))
	fits := r.scene.native != nil && r.scene.desc.width == w && r.scene.desc.height == h
	// The depth of the last frame is kept, whatever its size, and the one before it drawn over.
	if with_history(r.settings) do r.depth, r.temporal.depth_before = r.temporal.depth_before, r.depth
	if r.depth.desc.width != w || r.depth.desc.height != h {
		gpu.destroy_texture(&r.depth)
		r.depth = gpu.create_texture({label = "depth", width = w, height = h, format = .D32F, usage = {.Sampled, .Target}})
	}
	if !fits {
		gpu.destroy_texture(&r.scene)
		r.scene = gpu.create_texture({label = "scene", width = w, height = h, format = .RGBA16F, usage = {.Sampled, .Storage, .Target}})
		lighting_resize(&r.lighting, w, h, r.settings.outdoors)
		if r.settings.weather do clouds_resize(&r.clouds, w, h)
		if with_pyramid(r.settings) do occlusion_resize(&r.occlusion, r.settings, w, h)
	}
	if with_history(r.settings) do temporal_resize(&r.temporal, w, h)
}

@(private)
vec4 :: proc(v: [3]f64, w: f64) -> [4]f32 {
	return {f32(v.x), f32(v.y), f32(v.z), f32(w)}
}

// Height of the ground as it is drawn: what lies below zero is a plain.
surface_height :: proc(g: ^planet.Ground, position: [3]f64) -> f64 {
	return max(0, planet.ground_height(g, position))
}

@(private)
casts_shadows :: proc "contextless" (altitude, elevation: f64) -> bool {
	return altitude < SPACE_HEIGHT && elevation > -4
}

// How far the air volume reaches: a little beyond the horizon, and beyond the
// mountains behind it.
@(private)
air_reach :: proc "contextless" (height: f64) -> f64 {
	return 1.1 * math.sqrt(2 * EARTH_RADIUS * max(height, 0)) + 60_000
}

// Records a whole frame into `output`, `dt` seconds after the last one.
render :: proc(r: ^Renderer, camera: Camera, output: gpu.Texture, dt := 1.0 / 60) {
	profile.zone("render")
	budget_update(r)
	upscaling_prepare(r, output)
	resize_targets(r, output)
	r.frame += 1
	r.seconds += dt
	r.step = dt

	altitude := linalg.length(camera.position) - EARTH_RADIUS
	ground := 0.0
	if r.settings.terrain do ground = surface_height(&r.terrain.planet.ground, camera.position)

	sun := environment.sun_state(&r.env, r.anchor)
	r.sun = sun
	r.shown = mix_picture(r.picture, r.volumes[:], camera.position)
	validate_picture(&r.shown)
	above := linalg.normalize(camera.position)
	sun_height := linalg.dot(sun.direction, above)
	elevation := math.to_degrees(math.asin(clamp(sun_height, -1, 1)))

	aspect := f64(r.scene.desc.width) / f64(r.scene.desc.height)
	ty := math.tan(camera.fov_y / 2)
	tx := ty * aspect
	x, y, f := camera.right / tx, camera.up / ty, camera.forward

	// Shift the image by part of a pixel, a different part every frame.
	shift, clip_shift: [2]f32
	history := with_history(r.settings)
	// Our filter in front of a spatial upscaler works at the resolution inside.
	gain := own_filter(r.settings) && upscales(r.settings, .Spatial) ? 1 : r.scale
	if history {
		shift = jitter(r.frame, gain)
		clip_shift = {2 * shift.x / f32(r.scene.desc.width), -2 * shift.y / f32(r.scene.desc.height)}
	}
	r.shift = shift
	r.look_scale = 0.5 / ty
	finer := history ? math.log2(gain) * f32(r.quality.texture_detail) : 0
	// No sunlight worth a shadow reaches the ground once the sun is well below the horizon.
	with_shadows := r.settings.shadows && casts_shadows(altitude, elevation)
	t := &r.temporal
	past := r.past
	cut := view_is_cut(past, camera, altitude - ground)
	// Coming from a debug view, the history holds that instead of the picture.
	if cut || r.debug != r.debug_before do t.restart = true
	r.debug_before = r.debug

	still := matrix[4, 4]f32{
		f32(x.x), f32(x.y), f32(x.z), 0,
		f32(y.x), f32(y.y), f32(y.z), 0,
		0, 0, 0, NEAR,
		f32(f.x), f32(f.y), f32(f.z), 0,
	}
	wind := vec4(r.settings.weather ? r.weather.wind : {}, wrap(r.seconds, 3600))
	// Gusts travel with the wind. Added up, so that they go on from where they are when it changes.
	for k in 0 ..< 3 do r.gusts[k] = wrap(r.gusts[k] + f64(wind[k]) * dt / 512, 1)
	gusts := vec4(r.gusts, 0)
	if cut do past = {view_proj = still, eye = camera.position, wind = wind, gusts = gusts}
	r.past = {still, camera.position, camera.fov_y, wind, gusts, true}
	moved := camera.position - past.eye
	constants := Frame_Constants {
		// Reversed infinite projection; the camera sits at the origin.
		view_proj = still,
		ray_x         = vec4(camera.right * tx, 0),
		ray_y         = vec4(camera.up * ty, 0),
		ray_z         = vec4(camera.forward, 0),
		view          = {f32(altitude), NEAR, f32(EARTH_RADIUS + ground), f32(2 * ty / f64(r.scene.desc.height))},
		size          = {u32(r.scene.desc.width), u32(r.scene.desc.height), history ? r.frame : 0, r.frame},
		previous      = past.view_proj,
		camera_step   = vec4(moved, 0),
		// The filter over time puts back the detail that fewer pixels lose, but only if textures have it.
		// Finer levels cost bandwidth, so the quality says how much of it.
		jitter        = {clip_shift.x, clip_shift.y, finer, math.pow(2, finer)},
		up            = vec4(above, 0),
		sun           = vec4(sun.direction, sun.angular_radius),
		// What the disc shows of the sphere around the camera.
		sun_color     = vec4(sun.illuminance, 1 / (2 * math.PI * (1 - math.cos(sun.angular_radius)))),
		air           = {f32(air_reach(altitude)), altitude > SPACE_HEIGHT ? 1 : 0, f32(r.quality.march_steps), 0},
		debug         = {u32(r.debug), u32(r.debug_layer), !r.settings.outdoors || r.debug in RAW_VIEWS ? 1 : 0, u32(r.quality.mirror_steps)},
		wind          = wind,
		wind_before   = past.wind,
		place         = wrapped(camera.position, 512),
		gusts         = gusts,
		gusts_before  = past.gusts,
	}
	if history {
		for column in 0 ..< 3 {
			constants.view_proj[0, column] += clip_shift.x * still[3, column]
			constants.view_proj[1, column] += clip_shift.y * still[3, column]
		}
		constants.ray_z.xyz -= clip_shift.x * constants.ray_x.xyz + clip_shift.y * constants.ray_y.xyz
	}
	frame := gpu.upload(&constants)

	memory_frame(r)
	view := planet.View{position = camera.position, ground_height = ground, planes = view_planes(camera, tx, ty)}
	if !r.settings.terrain do reflections_plan(r, &view, camera, {tx, ty})
	if r.settings.terrain {
		if m := r.settings.material; m != nil {
			if m.fresh do gpu.generate_mips(m.colors, m.details)
			m.fresh = false
			r.terrain.layers = material_frame(m, &r.terrain.plane, camera.position)
		}
		planet.select(&r.terrain.planet, &view)
		if with_shadows do shadows_plan(&r.shadows, &r.terrain, &view, sun.direction, altitude - ground, r.env.shadow_distance)
		if with_relief(r.settings) && altitude < SPACE_HEIGHT do indirect_plan(&r.indirect, &r.terrain, &view, dt)
		reflections_plan(r, &view, camera, {tx, ty})
		if with_ground_pages(r) do ground_pages_plan(r, &view, camera.position, f64(constants.view.w))
		planet.load(&r.terrain.planet)
		terrain_update(&r.terrain)
		if r.settings.scatter {
			mips_frame(&r.settings.models.mips, r.look_scale, r.scene.desc.height, finer, dt)
			scatter_update(&r.scatter, &r.terrain, camera.position, ground)
			scatter_look(&r.scatter, view.planes, camera.position, r.look_scale)
		}
	}

	if with_grass(r.settings) do grass_make(r, view.planes, frame)

	if with_shadows && (with_things(r.settings) || with_crowd(r.settings)) {
		// Drawn in every frame, but in the same place for as long as it fits: edges would crawl with the sun otherwise.
		c := &r.things.cascade
		if place, light := cascade_fits(c, camera.position, sun.direction, THING_SHADOWS); !place || !light do c^ = place_cascade(camera.position, sun.direction, THING_SHADOWS, c.center)
	}
	for t in textures_in_use(r) do textures_frame(t, r.scene.desc.width, r.scene.desc.height)
	if with_ground_pages(r) do ground_pages_draw(r, frame, camera.position)
	if r.settings.materials != nil && (with_things(r.settings) || with_crowd(r.settings)) do materials_frame(r.settings.materials, r, sun_height)
	if with_crowd(r.settings) {
		crowd_materials(r)
		crowd_update(r, camera.position, past.eye)
		crowd_look(r, view.planes)
	}
	if with_things(r.settings) do things_prepare(r, view.planes, camera.position, past.eye, sun.direction, with_shadows)

	air, shadows: gpu.Buffer_Slice
	if r.settings.outdoors {
		parts := [3]f32{1, 1, 1}
		#partial switch r.debug {
		case .Rayleigh: parts = {1, 0, 0}
		case .Mie:      parts = {0, 1, 0}
		case .Multiple: parts = {0, 0, 1}
		}
		constants_of_air := atmosphere_constants(&r.env.atmosphere, sun.angular_radius, parts)
		air = gpu.upload(&constants_of_air)
		atmosphere_update(&r.atmosphere, constants_of_air, altitude, sun_height, r.sampler)
		if r.settings.weather {
			weather_update(&r.weather, r, camera.position, dt)
			clouds_light(&r.clouds, r, frame)
		}
		sky_light_update(&r.sky_light, r, frame, air, sun.direction, above, altitude)
		if with_shadows do shadows_draw(&r.shadows, r, frame, camera.position)
		if with_shadows && (with_things(r.settings) || with_crowd(r.settings)) do things_draw_shadows(r, frame, camera.position)
		constants_of_shadows := with_shadows ? shadow_constants(&r.shadows, camera.position, sun.angular_radius, &r.things.cascade) : Shadow_Constants{}
		shadows = gpu.upload(&constants_of_shadows)
		if with_relief(r.settings) && altitude < SPACE_HEIGHT do indirect_update(&r.indirect, r, frame, air, shadows, camera.position)
		else do r.indirect.constants = relief_constants(&r.indirect, camera.position, 0)
		if r.settings.weather do fog_update(&r.fog, r, frame, air, shadows)
		air_update(&r.atmosphere, r, frame, air, shadows, with_shadows ? r.shadows.maps : {})
		reflections_draw(r, constants, camera.position, air, shadows)
		exposure_start(&r.exposure, &r.env.exposure, r.shown.f_stop, elevation, r.weather.white, r.scene)
	}

	targets := [2]gpu.Texture{r.lighting.normals, t.moved}
	gpu.begin_render("scene", r.lighting.colors, r.depth, more_colors = targets[:t.moving ? 2 : 1])
	// What the models hide of the ground need not be drawn.
	if with_things(r.settings) do things_draw(r, &r.things.view, t.moving ? .Moving : .Solid, r.things.solid, frame, {})
	if with_crowd(r.settings) do crowd_draw(r, r.crowd.picture, t.moving ? .Crowd_Moving : .Crowd_Solid, r.crowd.solid, r.crowd.fading, frame)
	if r.settings.scatter do scatter_draw(r, r.scatter.view, r.scatter.holes, frame)
	if with_grass(r.settings) do grass_draw(r, frame)
	if r.settings.terrain do terrain_draw(r, frame)
	if r.settings.scatter do scatter_draw(r, r.scatter.view, r.scatter.solid, frame)
	gpu.end_render()
	if crowd_asks_depth(r) do crowd_draw_late(r, view.planes, frame, targets[:t.moving ? 2 : 1])
	r.lighting.special = has_special(r)
	if r.lighting.special {
		// Last, so that hardly anything of it is drawn over. What the others cannot say goes into two more targets.
		l := &r.lighting
		fit(&l.extra, "special surfaces", r.scene.desc.width, r.scene.desc.height, SPECIAL, {.Sampled, .Target})
		fit(&l.glow, "special surfaces", r.scene.desc.width, r.scene.desc.height, SPECIAL, {.Sampled, .Target})
		more := [4]gpu.Texture{l.normals, t.moved, l.extra, l.glow}
		if !t.moving do more = {l.normals, l.extra, l.glow, {}}
		gpu.begin_render("special surfaces", l.colors, r.depth, more_colors = more[:t.moving ? 4 : 3], keep = t.moving ? 3 : 2)
		if with_things(r.settings) do things_draw(r, &r.things.view, t.moving ? .Moving : .Solid, r.things.solid, frame, {}, special = true)
		if with_crowd(r.settings) {
			pass: material.Pass = t.moving ? .Crowd_Moving : .Crowd_Solid
			crowd_draw(r, r.crowd.picture, pass, r.crowd.solid, r.crowd.fading, frame, special = true)
			if crowd_asks_depth(r) do crowd_draw(r, r.crowd.late, pass, r.crowd.solid, r.crowd.fading, frame, special = true)
		}
		gpu.end_render()
	}
	for x in textures_in_use(r) do textures_draw_wishes(r, x, constants, camera, cut)
	if with_things(r.settings) do decals_draw(r, view.planes, frame, camera.position)
	// After the special surfaces, which read what was chosen of the crowd as well.
	if with_crowd(r.settings) do gpu.mark_drawn()
	if r.settings.weather do clouds_draw(&r.clouds, r, frame, air)
	if with_pyramid(r.settings) do occlusion_draw(r, frame)
	// Before the light, because what is mirrored comes from the last picture.
	if history {
		buffers: [dynamic; 2]gpu.Buffer_Slice
		inputs: [dynamic; 7]gpu.Texture
		append(&buffers, frame)
		append(&inputs, r.depth, t.depth_before.native != nil ? t.depth_before : r.depth)
		if r.settings.weather {
			append(&buffers, r.weather.constants)
			append(&inputs, r.clouds.history[r.clouds.current][0], r.clouds.history[r.clouds.current][1])
		}
		if t.moving do append(&inputs, t.moved)
		append(&inputs, t.motion, t.doubt)
		gpu.begin_compute("motion")
		gpu.dispatch(t.build_motion, {buffers[:], inputs[:], {r.sampler}}, {groups(r.scene.desc.width), groups(r.scene.desc.height), 1})
		gpu.end_compute()
	}
	lighting_draw(r, frame, air, shadows, camera.position)
	if with_things(r.settings) && r.settings.materials != nil && r.settings.outdoors && r.debug == .None do things_draw_glass(r, frame)
	if r.settings.weather && r.debug == .None do lightning_draw(&r.lightning, r, frame, camera.position)

	picture := r.scene
	if history {
		if own_filter(r.settings) {
			size := gain == r.scale ? output.desc : r.scene.desc
			picture = temporal_resolve(t, r.scene, r.depth, r.exposure.state, r.sampler, shift, size.width, size.height)
		} else do picture = upscale_scene(r, shift, output)
	}
	if r.settings.outdoors && r.debug == .None do exposure_update(&r.exposure, &r.env.exposure, r.shown.f_stop, dt, elevation, r.weather.white, r.scene)

	Over :: struct {
		frame, air, shadows: gpu.Buffer_Slice,
		camera, moved:       [3]f64,
		altitude, dt:        f64,
		output:              gpu.Texture,
	}
	over := Over{frame, air, shadows, camera.position, camera.position - r.camera.position, altitude, dt, output}
	packed := own_filter(r.settings)
	if shown, there := inspect(r, frame); there do picture, packed = shown, false
	r.light, r.light_packed = picture, packed
	develop_draw(r, picture, packed, camera, output, frame, dt, cut, proc(r: ^Renderer, data: rawptr) {
		o := (^Over)(data)
		if r.settings.weather && r.debug == .None do precipitation_draw(&r.rain, r, o.frame, o.air, o.shadows, o.camera, o.moved, o.altitude, o.dt, o.output)
	}, &over)
	if with_things(r.settings) do things_remember(r)
	r.camera = camera
}

// The four sides of what the camera sees and its near end, pointing inwards.
@(private)
view_planes :: proc(camera: Camera, tx, ty: f64) -> [5][3]f64 {
	f, rx, ry := camera.forward, camera.right * tx, camera.up * ty
	planes := [5][3]f64 {
		linalg.normalize(linalg.cross(f - rx, camera.up)),
		linalg.normalize(linalg.cross(camera.up, f + rx)),
		linalg.normalize(linalg.cross(camera.right, f - ry)),
		linalg.normalize(linalg.cross(f + ry, camera.right)),
		f,
	}
	for &plane in planes do if linalg.dot(plane, f) < 0 do plane = -plane
	return planes
}
