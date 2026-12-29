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
	atmosphere:   bool,
	shadows:      bool,
	render_scale: f32, // internal resolution relative to the output
	exposure:     f32,
}

DEFAULT_SETTINGS :: Settings {
	terrain      = true,
	atmosphere   = true,
	shadows      = true,
	render_scale = 1,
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
	frame:      u32,
}

init :: proc(r: ^Renderer, settings: Settings) -> bool {
	r.settings = settings
	// Shares of a 60 FPS frame on an M1 Pro; the overlay marks what goes over.
	profile.set_budget("scene", 4)
	profile.set_budget("post", 1.5)
	profile.set_budget("atmosphere view", 0.5)
	profile.set_budget("terrain tiles", 1)
	profile.set_budget("shadow range", 0.5)
	for name in CASCADE_NAMES do profile.set_budget(name, 1)

	r.sampler = gpu.create_linear_sampler()
	if settings.atmosphere do atmosphere_init(&r.atmosphere) or_return
	if settings.terrain do terrain_init(&r.terrain, EARTH_RADIUS, settings) or_return
	if settings.shadows do shadows_init(&r.shadows) or_return
	r.post = gpu.create_render_pipeline({
		shader   = settings.atmosphere ? "post" : "post_plain",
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
	if r.scene.native != nil && r.scene.desc.width == w && r.scene.desc.height == h do return
	gpu.destroy_texture(&r.scene)
	gpu.destroy_texture(&r.depth)
	r.scene = gpu.create_texture({label = "scene", width = w, height = h, format = .RGBA16F, usage = {.Sampled, .Target}})
	r.depth = gpu.create_texture({label = "depth", width = w, height = h, format = .D32F, usage = {.Sampled, .Target}})
}

@(private)
vec4 :: proc(v: [3]f64, w: f64) -> [4]f32 {
	return {f32(v.x), f32(v.y), f32(v.z), f32(w)}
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
	if r.settings.terrain do ground = max(0, planet.ground_height(EARTH_RADIUS, camera.position))

	aspect := f64(r.scene.desc.width) / f64(r.scene.desc.height)
	ty := math.tan(camera.fov_y / 2)
	tx := ty * aspect
	x, y, f := camera.right / tx, camera.up / ty, camera.forward

	horizon := math.sqrt(max(0, altitude * (2 * EARTH_RADIUS + altitude)))
	constants := Frame_Constants {
		// Reversed infinite projection; the camera sits at the origin.
		view_proj = {
			f32(x.x), f32(x.y), f32(x.z), 0,
			f32(y.x), f32(y.y), f32(y.z), 0,
			0, 0, 0, NEAR,
			f32(f.x), f32(f.y), f32(f.z), 0,
		},
		ray_x         = vec4(camera.right * tx, 0),
		ray_y         = vec4(camera.up * ty, 0),
		ray_z         = vec4(camera.forward, 0),
		up            = vec4(up, altitude),
		sun_dir       = vec4(linalg.normalize(sun), math.cos(0.004675)),
		sun_color     = {1, 0.98, 0.95, r.settings.exposure},
		planet        = {EARTH_RADIUS, ATMOSPHERE_TOP, f32(max(60_000, horizon * 1.4)), NEAR},
		ground_center = vec4(-camera.position, EARTH_RADIUS + ground),
		size          = {u32(r.scene.desc.width), u32(r.scene.desc.height), 0, r.frame},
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
		terrain_update(&r.terrain, &view)
		if r.settings.shadows do shadows_draw(r, frame, camera.position)
	}

	gpu.begin_render("scene", r.scene, r.depth)
	if r.settings.terrain do terrain_draw(r, frame)
	gpu.end_render()

	gpu.begin_render("post", output, load = .Discard)
	textures := [6]gpu.Texture{r.scene, r.depth, r.atmosphere.transmittance, r.atmosphere.multi, r.atmosphere.sky, r.atmosphere.froxels}
	gpu.draw(r.post, {
		buffers  = {frame},
		textures = textures[:r.settings.atmosphere ? 6 : 1],
		samplers = {r.sampler},
	}, 3)
	gpu.end_render()
}
