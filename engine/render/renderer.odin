// Turns a camera and a set of enabled features into a frame.
//
// Every feature is optional. A feature that is off owns no GPU memory, records
// no passes and is compiled out of the shaders of the features that are on.
package render

import "../gpu"
import "../planet"
import "../profile"
import "core:math"
import "core:math/linalg"

EARTH_RADIUS   :: 6_371_000.0
ATMOSPHERE_TOP :: 100_000.0
NEAR           :: 0.1

Settings :: struct {
	terrain:      bool,
	procedural:   bool,  // off leaves the height maps alone in an endless sea
	maps:         ^Maps, // height maps on the terrain; may be nil
	material:     ^Material, // textures of the ground; nil for plain colours
	models:       ^Models, // what stands on the ground; nil for nothing
	scatter:      bool,  // draw the models; needs the terrain
	atmosphere:   bool,
	shadows:      bool,
	water:        bool,  // needs the terrain; without it the sea is flat and rivers are dry
	wind:         f64,   // m/s, raises the waves
	anti_aliasing: Anti_Aliasing, // also upscales when render_scale is below 1
	render_scale: f32, // internal resolution relative to the output
	exposure:     f32,
}

DEFAULT_SETTINGS :: Settings {
	terrain      = true,
	procedural   = true,
	atmosphere   = true,
	shadows      = true,
	water        = true,
	scatter      = true,
	wind         = 9,
	anti_aliasing = .Temporal,
	render_scale = 0.67,
	exposure     = 9,
}

Camera :: struct {
	position:             [3]f64, // planet-centred, metres
	forward, right, up:   [3]f64, // orthonormal
	fov_y:                f64,    // radians
}

// Must match Frame in shaders/common.slang.
Frame_Constants :: struct {
	view_proj:     matrix[4, 4]f32,
	ray_x:         [4]f32,
	ray_y:         [4]f32,
	ray_z:         [4]f32,
	up:            [4]f32,
	sun_dir:       [4]f32,
	sun_color:     [4]f32,
	planet:        [4]f32,
	ground_center: [4]f32,
	size:          [4]u32,
	previous:      matrix[4, 4]f32,
	camera_step:   [4]f32,
	jitter:        [4]f32,
}

Renderer :: struct {
	settings:   Settings,
	sampler:    gpu.Sampler,
	post:       gpu.Render_Pipeline,
	scene:      gpu.Texture,
	depth:      gpu.Texture,
	atmosphere: Atmosphere, // empty when off
	terrain:    Terrain,    // empty when off
	shadows:    Shadows,    // empty when off
	water:      Water,      // empty when off
	scatter:    Scatter,    // empty when off
	temporal:   Temporal,   // empty when off
	time:       f64,        // seconds, set by the caller; moves the water
	frame:      u32,
}

init :: proc(r: ^Renderer, settings: Settings) -> bool {
	settings := settings
	settings.water &&= settings.terrain
	settings.scatter &&= settings.terrain && settings.models != nil
	r.settings = settings
	// Shares of a 60 FPS frame on an M1 Pro; the overlay marks what goes over.
	profile.set_budget("scene", 4)
	profile.set_budget("post", 1.5)
	profile.set_budget("composite", 1.5)
	profile.set_budget("upscale", 3.5)
	profile.set_budget("resolve", 2)
	profile.set_budget("atmosphere view", 0.5)
	profile.set_budget("terrain tiles", 1)
	profile.set_budget("shadow range", 0.5)
	profile.set_budget("waves", 0.7)
	for name in CASCADE_NAMES do profile.set_budget(name, 1)

	r.sampler = gpu.create_linear_sampler()
	if settings.atmosphere do atmosphere_init(&r.atmosphere) or_return
	if settings.terrain do terrain_init(&r.terrain, settings) or_return
	if settings.water do water_init(&r.water, settings) or_return
	if settings.shadows do shadows_init(&r.shadows) or_return
	if settings.scatter do scatter_init(&r.scatter, settings) or_return
	if settings.anti_aliasing != .Off do temporal_init(&r.temporal, settings.anti_aliasing, settings.atmosphere) or_return
	shader: string
	switch settings.anti_aliasing {
	case .Off:      shader = settings.atmosphere ? "post" : "post_plain"
	case .Temporal: shader = "tonemap_compressed"
	case .Vendor:   shader = "tonemap"
	}
	r.post = gpu.create_render_pipeline({
		shader   = shader,
		vertex   = "vertex_main",
		fragment = "fragment_main",
		color    = .BGRA8,
	}) or_return
	return true
}

destroy :: proc(r: ^Renderer) {
	gpu.wait_idle()
	atmosphere_destroy(&r.atmosphere)
	terrain_destroy(&r.terrain)
	shadows_destroy(&r.shadows)
	water_destroy(&r.water)
	scatter_destroy(&r.scatter)
	temporal_destroy(&r.temporal)
	gpu.destroy_texture(&r.scene)
	gpu.destroy_texture(&r.depth)
	gpu.destroy_render_pipeline(&r.post)
	gpu.destroy_sampler(&r.sampler)
	r^ = {}
}

@(private)
resize_targets :: proc(r: ^Renderer, output: gpu.Texture) {
	w := max(1, int(f32(output.desc.width) * r.settings.render_scale + 0.5))
	h := max(1, int(f32(output.desc.height) * r.settings.render_scale + 0.5))
	fits := r.scene.native != nil && r.scene.desc.width == w && r.scene.desc.height == h
	if r.settings.anti_aliasing != .Off {
		out := r.temporal.resolved[0].desc
		if !fits || out.width != output.desc.width || out.height != output.desc.height {
			if !temporal_resize(&r.temporal, w, h, output.desc.width, output.desc.height) do panic("cannot create the upscaler")
		}
	}
	if fits do return
	gpu.destroy_texture(&r.scene)
	gpu.destroy_texture(&r.depth)
	r.scene = gpu.create_texture({label = "scene", width = w, height = h, format = .RGBA16F, usage = {.Sampled, .Target}})
	r.depth = gpu.create_texture({label = "depth", width = w, height = h, format = .D32F, usage = {.Sampled, .Target}})
}

@(private)
vec4 :: proc(v: [3]f64, w: f64) -> [4]f32 {
	return {f32(v.x), f32(v.y), f32(v.z), f32(w)}
}

// Height of the ground or of the water on it, whichever is higher.
surface_height :: proc(g: ^planet.Ground, position: [3]f64) -> f64 {
	height := max(0, planet.ground_height(g, position))
	return g.water ? max(height, planet.water_level(g, position)) : height
}

// Records a whole frame into `output`. `sun` points towards the sun.
render :: proc(r: ^Renderer, camera: Camera, sun: [3]f64, output: gpu.Texture) {
	profile.zone("render")
	resize_targets(r, output)
	r.frame += 1

	distance := linalg.length(camera.position)
	altitude := distance - EARTH_RADIUS
	up := camera.position / distance
	ground := 0.0
	if r.settings.terrain do ground = surface_height(&r.terrain.planet.ground, camera.position)

	aspect := f64(r.scene.desc.width) / f64(r.scene.desc.height)
	ty := math.tan(camera.fov_y / 2)
	tx := ty * aspect
	x, y, f := camera.right / tx, camera.up / ty, camera.forward

	// Shift the image by part of a pixel, a different part every frame.
	shift, clip_shift: [2]f32
	if r.settings.anti_aliasing != .Off {
		shift = jitter(r.frame, r.settings.render_scale)
		clip_shift = {2 * shift.x / f32(r.scene.desc.width), -2 * shift.y / f32(r.scene.desc.height)}
	}
	t := &r.temporal
	moved := camera.position - t.previous_eye
	if linalg.length(moved) > max(100, (altitude - ground) * 0.5) do t.restart = true

	horizon := math.sqrt(max(0, altitude * (2 * EARTH_RADIUS + altitude)))
	still := matrix[4, 4]f32{
		f32(x.x), f32(x.y), f32(x.z), 0,
		f32(y.x), f32(y.y), f32(y.z), 0,
		0, 0, 0, NEAR,
		f32(f.x), f32(f.y), f32(f.z), 0,
	}
	constants := Frame_Constants {
		// Reversed infinite projection; the camera sits at the origin.
		view_proj = still,
		ray_x         = vec4(camera.right * tx, 0),
		ray_y         = vec4(camera.up * ty, 0),
		ray_z         = vec4(camera.forward, 0),
		up            = vec4(up, altitude),
		sun_dir       = vec4(linalg.normalize(sun), math.cos(0.004675)),
		sun_color     = {1, 0.98, 0.95, r.settings.exposure},
		planet        = {EARTH_RADIUS, ATMOSPHERE_TOP, f32(max(60_000, horizon * 1.4)), NEAR},
		ground_center = vec4(-camera.position, EARTH_RADIUS + ground),
		size          = {u32(r.scene.desc.width), u32(r.scene.desc.height), r.settings.anti_aliasing != .Off ? r.frame : 0, r.frame},
		previous      = t.previous,
		camera_step   = vec4(moved, 0),
		jitter        = {clip_shift.x, clip_shift.y, 0, 0},
	}
	if r.settings.anti_aliasing != .Off {
		for column in 0 ..< 3 {
			constants.view_proj[0, column] += clip_shift.x * still[3, column]
			constants.view_proj[1, column] += clip_shift.y * still[3, column]
		}
		constants.ray_z.xyz -= clip_shift.x * constants.ray_x.xyz + clip_shift.y * constants.ray_y.xyz
		if t.restart {
			constants.previous = still
			constants.camera_step = 0
		}
		t.previous, t.previous_eye = still, camera.position
	}
	frame := gpu.upload(&constants)

	if r.settings.atmosphere do atmosphere_update(&r.atmosphere, frame, r.sampler, altitude < ATMOSPHERE_TOP)

	if r.settings.terrain {
		rx, ry := camera.right * tx, camera.up * ty
		view := planet.View {
			position      = camera.position,
			ground_height = ground,
			planes        = {
				linalg.normalize(linalg.cross(f - rx, camera.up)),
				linalg.normalize(linalg.cross(camera.up, f + rx)),
				linalg.normalize(linalg.cross(camera.right, f - ry)),
				linalg.normalize(linalg.cross(f + ry, camera.right)),
				f,
			},
		}
		// Make every side plane point at the view axis.
		for &plane in view.planes {
			if linalg.dot(plane, f) < 0 do plane = -plane
		}
		if r.settings.shadows {
			shadows_update(&r.shadows, camera.position, sun, max(0, altitude - ground))
			if r.shadows.on do view.volumes = r.shadows.volumes[:]
		}
		if m := r.settings.material; m != nil {
			if m.fresh do gpu.generate_mips(m.colors, m.details)
			m.fresh = false
			r.terrain.layers = material_frame(m, &r.terrain.plane, camera.position)
		}
		terrain_update(&r.terrain, &r.water, &view)
		size := screen_size(camera.fov_y)
		if r.settings.scatter do scatter_update(&r.scatter, &r.terrain, camera.position, ground)
		if r.settings.shadows do shadows_draw(r, frame, camera.position, size)
		if r.settings.scatter do scatter_look(&r.scatter, view.planes, camera.position, size)
	}

	surface: gpu.Buffer_Slice
	if r.settings.water do surface = water_update(r, camera)

	gpu.begin_render("scene", r.scene, r.depth)
	// What the models hide of the ground need not be lit.
	if r.settings.scatter do scatter_draw(r, frame, holes = true)
	if r.settings.terrain do terrain_draw(r, frame)
	if r.settings.scatter do scatter_draw(r, frame, holes = false)
	gpu.end_render()
	if r.settings.water do water_draw(r, frame, surface, camera)

	// Scene, then everything the atmosphere needs; see shaders/post.slang.
	textures := [6]gpu.Texture{r.scene, r.depth, r.atmosphere.transmittance, r.atmosphere.multi, r.atmosphere.sky, r.atmosphere.froxels}
	compose := gpu.Bindings {
		buffers  = {frame},
		textures = textures[:r.settings.atmosphere ? 6 : 1],
		samplers = {r.sampler},
	}
	if r.settings.anti_aliasing != .Off {
		gpu.begin_render("composite", t.lit, load = .Discard)
		gpu.draw(t.composite, compose, 3)
		gpu.end_render()

		gpu.begin_compute("motion")
		gpu.dispatch(t.build_motion, {{frame}, {r.depth, t.motion}, {}},
			{(r.scene.desc.width + 7) / 8, (r.scene.desc.height + 7) / 8, 1})
		gpu.end_compute()

		textures[0] = temporal_resolve(t, r.depth, r.sampler, shift)
		compose.textures = textures[:1]
	}
	gpu.begin_render("post", output, load = .Discard)
	gpu.draw(r.post, compose, 3)
	gpu.end_render()
}
