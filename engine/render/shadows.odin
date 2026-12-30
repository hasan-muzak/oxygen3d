package render

import "../gpu"
import "../planet"
import "../profile"
import "core:math"
import "core:math/linalg"

// Shadows of the sun, as maps of square areas around the camera that face the sun.
// Each is a few times wider than the one before. They do not depend on where the
// camera looks, so a map is kept until the camera leaves its middle, the sun has
// moved, or something new stands in it.

@(private)
MAX_CASCADES :: 8 // matches shaders/shadow_common.slang

// How far the box of a map reaches towards the sun, for mountains at sunset, and away from
// it. Under a low sun, the ground in a wide map reaches much farther than the map is wide.
cascade_depth :: proc "contextless" (radius: f64) -> (towards, behind: f64) {
	return max(60_000, 4 * radius), max(30_000, 12 * radius)
}
// Things that cast from farther away than this are filtered in a coarse map.
@(private)
FAR_BLOCKERS :: 400.0

// Must match Cascade and Shadows in shaders/shadow_common.slang.
Cascade_Constants :: struct {
	x, y, z, info: [4]f32,
}

@(private)
Shadow_Constants :: struct {
	cascades: [MAX_CASCADES + 1]Cascade_Constants, // after the last one in use, that of the things that move
	count:    [4]i32,
	filter:   [4]f32,
	contact:  [4]f32,
}

// One map as it was drawn. Each keeps its own sun, so an old one is still right in itself.
Cascade :: struct {
	right, up, sun: [3]f64,
	center:         [3]f64, // planet-centred, 64 bits: exact anywhere on the planet
	radius:         f64,
	drawn:          bool,
	ground:         u64, // signature of the patches in it
	plants:         int, // version of the models in it
	crowd:          int, // and of the crowd
	frame:          u64,
}

@(private)
Shadows :: struct {
	maps:      gpu.Texture,
	cascades:  []Cascade,
	casters:   []planet.Casters,
	wanted:    []Cascade, // where they should be now
	chosen:    [dynamic]int, // maps looked at in this frame: those that must be drawn, then one to check
	must:      int, // how many of `chosen` must be drawn
	calm:      int, // checks in a row that found nothing new
	selection: Selection, // models in one map; reused by one after the other
	terrain:   gpu.Render_Pipeline,
	models:    gpu.Render_Pipeline,
	quality:   Quality_Settings,
	first:     f64, // radius of the finest map; doubles as the camera climbs
	pending:   int, // maps still out of date after this frame
	frame:     u64,
}

@(private)
shadows_init :: proc(s: ^Shadows, settings: Settings, q: Quality_Settings) -> bool {
	s.quality = q
	s.cascades = make([]Cascade, q.cascades)
	s.wanted = make([]Cascade, q.cascades)
	s.casters = make([]planet.Casters, q.cascades)
	s.first = q.first_radius
	s.maps = gpu.create_texture({
		label = "shadow maps", width = q.shadow_size, height = q.shadow_size, layers = q.cascades + (with_things(settings) || with_crowd(settings) ? 1 : 0), format = .D32F, usage = {.Sampled, .Target},
	})
	s.terrain = gpu.create_render_pipeline({
		shader = "terrain_shadow", vertex = "vertex_main", depth = .D32F, depth_write = true, depth_clamp = true,
	}) or_return
	if settings.scatter {
		selection_init(&s.selection, settings.models)
		s.models = gpu.create_render_pipeline({
			shader = "scatter_shadow", vertex = "vertex_main", fragment = "fragment_main", depth = .D32F, depth_write = true, depth_clamp = true,
		}) or_return
	}
	return true
}

@(private)
shadows_destroy :: proc(s: ^Shadows) {
	gpu.destroy_texture(&s.maps)
	selection_destroy(&s.selection)
	gpu.destroy_render_pipeline(&s.terrain)
	gpu.destroy_render_pipeline(&s.models)
	for &c in s.casters do planet.destroy_casters(&c)
	delete(s.casters)
	delete(s.cascades)
	delete(s.wanted)
	delete(s.chosen)
	s^ = {}
}

// Radius of a map. They grow by equal factors up to the shadow distance.
cascade_radius :: proc "contextless" (first, distance: f64, count, i: int) -> f64 {
	last := max(distance, first * math.pow(2, f64(count - 1)))
	return first * math.pow(last / first, f64(i) / f64(count - 1))
}

// Where a map should lie. The middle moves in steps of an eighth of the width, which
// are whole texels, so edges of shadows fall on the same texels again. The steps count from the middle of the `last` map
// in this place. From the middle of the planet, the least turn of the sun would shift them by metres.
place_cascade :: proc "contextless" (camera, sun: [3]f64, radius: f64, last := [3]f64{}) -> (c: Cascade) {
	c.sun = sun
	c.right = linalg.normalize(linalg.cross(abs(sun.z) < 0.99 ? [3]f64{0, 0, 1} : [3]f64{1, 0, 0}, sun))
	c.up = linalg.cross(sun, c.right)
	c.radius = radius
	step := radius / 4
	d := camera - last
	x := math.round(linalg.dot(d, c.right) / step) * step
	y := math.round(linalg.dot(d, c.up) / step) * step
	c.center = last + c.right * x + c.up * y + sun * linalg.dot(d, sun)
	return
}

// Whether a map still lies around the camera and matches the sun.
cascade_fits :: proc "contextless" (c: ^Cascade, camera, sun: [3]f64, radius: f64) -> (place, light: bool) {
	d := camera - c.center
	// Farther than half a step, or maps would flip between two places.
	reach := c.radius / 4 * 0.7
	_, behind := cascade_depth(c.radius)
	place = c.drawn && abs(c.radius - radius) < radius * 1e-6 && abs(linalg.dot(d, c.right)) < reach && abs(linalg.dot(d, c.up)) < reach &&
	        abs(linalg.dot(d, c.sun)) < behind / 4
	light = linalg.length(c.sun - sun) < math.to_radians(0.04) // a thirteenth of its width
	return
}

// Decides which maps to draw and collects the ground in them. Between planet.select
// and planet.load. Maps that still fit are looked through in turn for new content.
@(private)
shadows_plan :: proc(s: ^Shadows, t: ^Terrain, view: ^planet.View, sun: [3]f64, above_ground, distance: f64) {
	profile.zone("shadow plan")
	s.frame += 1
	// From high up, nothing is near enough for the finest maps. Steps of two, with some slack.
	fit := max(s.quality.first_radius, above_ground * 0.5)
	if fit > s.first * 2.2 || fit < s.first * 0.9 {
		s.first = s.quality.first_radius * math.pow(2, math.floor(math.log2(fit / s.quality.first_radius)))
	}

	count := len(s.cascades)
	urgency := make([]f64, count, context.temp_allocator)
	s.pending = 0
	for &c, i in s.cascades {
		s.wanted[i] = c
		radius := cascade_radius(s.first, distance, count, i)
		place, light := cascade_fits(&c, view.position, sun, radius)
		age := f64(s.frame - c.frame)
		switch {
		case !c.drawn: urgency[i] = 1e6 - f64(i)
		case !place:   urgency[i] = 1000 + age - f64(i)
		case !light:   urgency[i] = 10 + age
		}
		if urgency[i] == 0 do continue
		s.pending += 1
		s.wanted[i] = place_cascade(view.position, sun, radius, c.center)
	}
	clear(&s.chosen)
	for len(s.chosen) < s.quality.shadow_updates {
		best := 0
		for u, i in urgency do if u > urgency[best] do best = i
		if urgency[best] <= 0 do break
		urgency[best] = 0
		append(&s.chosen, best)
	}
	s.must = len(s.chosen)
	s.pending -= s.must
	if check := int(s.frame % u64(count)); s.must < s.quality.shadow_updates && s.wanted[check] == s.cascades[check] do append(&s.chosen, check)

	for i in s.chosen {
		w := &s.wanted[i]
		towards, behind := cascade_depth(w.radius)
		box := planet.Caster_View {
			center = w.center, right = w.right, up = w.up, sun = w.sun, radius = w.radius, towards_sun = towards, behind = behind,
		}
		planet.collect_casters(&t.planet, view, &box, &s.casters[i])
	}
}

@(private)
shadows_draw :: proc(s: ^Shadows, r: ^Renderer, frame: gpu.Buffer_Slice, camera: [3]f64) {
	profile.zone("shadow draw")
	for i, k in s.chosen {
		c := &s.cascades[i]
		if k >= s.must {
			texel := 2 * c.radius / f64(s.quality.shadow_size)
			if c.ground == s.casters[i].signature && (!casts_models(s, r, texel) || c.plants == r.scatter.version) && (!with_crowd(r.settings) || c.crowd == r.settings.crowd.version) {
				s.calm += 1
				continue
			}
		}
		s.calm = 0
		draw_cascade(s, r, frame, i, camera)
	}
}

// Maps with texels wider than this show no single trees.
@(private)
casts_models :: proc "contextless" (s: ^Shadows, r: ^Renderer, texel: f64) -> bool {
	return r.settings.scatter && s.models.native != nil && texel < 2.5
}

@(private)
draw_cascade :: proc(s: ^Shadows, r: ^Renderer, frame: gpu.Buffer_Slice, i: int, camera: [3]f64) {
	c := &s.cascades[i]
	c^ = s.wanted[i]
	c.drawn = true
	c.frame = s.frame
	c.ground = s.casters[i].signature
	profile.counter("shadow maps drawn", 1)

	view := shadow_view(cascade_constants(c, camera, s.quality.shadow_size))
	view_slice := gpu.upload(&view)
	texel := 2 * c.radius / f64(s.quality.shadow_size)
	models := casts_models(s, r, texel)
	if models {
		c.plants = r.scatter.version
		// Coarse maps take coarse models: a few texels cannot show more.
		finest := texel < 0.03 ? 0 : texel < 0.12 ? 1 : texel < 0.35 ? 2 : MAX_LEVELS - 1
		scatter_look_from_sun(&r.scatter, &s.selection, c, camera, r.look_scale, finest, texel * 3)
	}

	crowd := with_crowd(r.settings) && r.settings.crowd.count > 0
	if with_crowd(r.settings) do c.crowd = r.settings.crowd.version
	if crowd do crowd_look_from_sun(r, c, camera, texel, false)

	gpu.begin_render("shadow maps", {}, s.maps, layer = i)
	t := &r.terrain
	draw_patches :: proc(s: ^Shadows, t: ^Terrain, frame, view: gpu.Buffer_Slice, patches: []planet.Patch, first, count: int) {
		if len(patches) == 0 do return
		gpu.draw_indexed_u16(s.terrain, {buffers = {frame, view, gpu.upload_slice(patches)}, textures = {t.heights}}, t.indices, count, len(patches), first)
	}
	quarter := t.index_count / 4
	draw_patches(s, t, frame, view_slice, s.casters[i].whole[:], 0, t.index_count)
	for q, k in s.casters[i].quarters do draw_patches(s, t, frame, view_slice, q[:], k * quarter, quarter)
	if models do scatter_draw_shadow(&r.scatter, &s.selection, s.models, frame, view_slice)
	if crowd do crowd_draw(r, r.crowd.sun, .Crowd_Shadow, r.crowd.shadow, {}, frame, view_slice)
	gpu.end_render()
}

cascade_constants :: proc(c: ^Cascade, camera: [3]f64, size: int) -> Cascade_Constants {
	d := camera - c.center
	width := 2 * c.radius
	towards, behind := cascade_depth(c.radius)
	depth := towards + behind
	return {
		x    = vec4(c.right / width, 0.5 + linalg.dot(d, c.right) / width),
		y    = vec4(-c.up / width, 0.5 - linalg.dot(d, c.up) / width),
		z    = vec4(c.sun / depth, (linalg.dot(d, c.sun) + behind) / depth),
		info = {f32(width / f64(size)), f32(depth), c.drawn ? 1 : 0, 0},
	}
}

// From positions relative to the camera to a map.
@(private)
shadow_view :: proc(k: Cascade_Constants) -> matrix[4, 4]f32 {
	x, y, z := k.x, k.y, k.z
	return {
		 2 * x.x,  2 * x.y,  2 * x.z,  2 * x.w - 1,
		-2 * y.x, -2 * y.y, -2 * y.z, 1 - 2 * y.w,
		z.x, z.y, z.z, z.w,
		0, 0, 0, 1,
	}
}

@(private)
shadow_constants :: proc(s: ^Shadows, camera: [3]f64, angular_radius: f64, things: ^Cascade) -> (k: Shadow_Constants) {
	if s.maps.native == nil do return
	coarse := len(s.cascades) - 1
	#reverse for &c, i in s.cascades {
		k.cascades[i] = cascade_constants(&c, camera, s.quality.shadow_size)
		if 2 * c.radius / f64(s.quality.shadow_size) >= 2.5 do coarse = i
	}
	q := s.quality
	k.count = {i32(len(s.cascades)), i32(coarse), i32(q.shadow_size), 1}
	if things.drawn {
		k.cascades[len(s.cascades)] = cascade_constants(things, camera, s.quality.shadow_size)
		k.count.w = 2
	}
	k.filter = {f32(math.tan(angular_radius)), FAR_BLOCKERS, f32(q.shadow_search), f32(q.shadow_filter)}
	k.contact = {f32(q.contact_steps), 0.03, 0, 0}
	return
}

// Maps that are still out of date.
shadows_pending :: proc(r: ^Renderer) -> int {
	s := &r.shadows
	if s.frame == 0 do return 0 // the sun is down, or the camera is out in space
	return s.pending + max(0, len(s.cascades) - s.calm)
}
