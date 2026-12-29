package render

import "../gpu"
import "../planet"
import "../profile"
import "core:hash/xxhash"
import "core:math"
import "core:math/linalg"
import "core:mem"

// These match shaders/shadow_common.slang.
CASCADES     :: 6
SHADOW_SIZE  :: 2048
SHADOW_TILES :: 256

// Cascades are wider than needed, so the camera can move without a redraw.
@(private)
MARGIN :: 0.12

@(private)
CASCADE_NAMES := [CASCADES]string{"shadow 0", "shadow 1", "shadow 2", "shadow 3", "shadow 4", "shadow 5"}

@(private)
Cascade :: struct {
	x, y, z, info: [4]f32,
}

// A box around a point near the camera, fixed in the world once drawn.
@(private)
Fit :: struct {
	center:       [3]f64, // planet-centred
	x, y, light:  [3]f64,
	range:        f64,    // distance from the camera it has to cover
	half, reach:  f64,
}

@(private)
Shadows :: struct {
	map_:      gpu.Texture,
	range:     gpu.Texture, // lowest and highest depth near each tile
	tiles:     gpu.Texture,
	reduce:    gpu.Compute_Pipeline,
	widen:     gpu.Compute_Pipeline,
	wanted:    [CASCADES]Fit,
	drawn:     [CASCADES]Fit,
	signature: [CASCADES]u64, // what the drawn cascade contains
	age:       [CASCADES]int, // frames since it was drawn; 0 is never
	cascades:  [CASCADES]Cascade,
	volumes:   [CASCADES]planet.Volume,
	on:        bool, // false at night and far out in space
}

@(private)
shadows_init :: proc(s: ^Shadows) -> bool {
	s.map_ = gpu.create_texture({
		label = "sun shadows", width = SHADOW_SIZE, height = SHADOW_SIZE, layers = CASCADES,
		format = .D32F, usage = {.Sampled, .Target},
	})
	ranges :: proc(label: string) -> gpu.Texture {
		return gpu.create_texture({
			label = label, width = SHADOW_TILES, height = SHADOW_TILES, layers = CASCADES,
			format = .RG32F, usage = {.Sampled, .Storage},
		})
	}
	s.tiles = ranges("shadow tiles")
	s.range = ranges("shadow range")
	s.reduce = gpu.create_compute_pipeline("shadow_range", "reduce", {8, 8, 1}) or_return
	s.widen = gpu.create_compute_pipeline("shadow_range", "widen", {8, 8, 1}) or_return
	return true
}

@(private)
shadows_destroy :: proc(s: ^Shadows) {
	gpu.destroy_texture(&s.map_)
	gpu.destroy_texture(&s.range)
	gpu.destroy_texture(&s.tiles)
	gpu.destroy_compute_pipeline(&s.reduce)
	gpu.destroy_compute_pipeline(&s.widen)
	s^ = {}
}

// Places the cascades around the camera. `clearance` is the height above ground.
@(private)
shadows_update :: proc(s: ^Shadows, position, sun: [3]f64, clearance: f64) {
	light := linalg.normalize(sun)
	elevation := linalg.dot(light, linalg.normalize(position))
	s.on = clearance < 400_000 && elevation > -0.12
	if !s.on do return

	axis := abs(light.z) < 0.9 ? [3]f64{0, 0, 1} : [3]f64{1, 0, 0}
	x := linalg.normalize(linalg.cross(axis, light))
	y := linalg.cross(light, x)

	// Ranges grow with height in fixed steps, so shadows only shift when a step
	// is crossed and stay still in between.
	first := 60.0 * math.pow(2, math.ceil(math.log2(max(1, clearance * 1.5 / 60))))
	last := clamp(first * 420, 25_000, 600_000)
	ratio := math.pow(last / first, 1.0 / (CASCADES - 1))
	range := first
	for i in 0 ..< CASCADES {
		half := range * (1 + MARGIN)
		// Snap to whole texels in world space, in 64 bits, to stop crawling edges.
		texel := 2 * half / SHADOW_SIZE
		sx, sy := linalg.dot(position, x), linalg.dot(position, y)
		center := position + x * (math.floor(sx / texel) * texel - sx) + y * (math.floor(sy / texel) * texel - sy)
		// Long enough for the highest peak to reach in at this sun height.
		reach := min(planet.MAX_HEIGHT / max(elevation, 0.06), 150_000)
		s.wanted[i] = {center = center, x = x, y = y, light = light, range = range, half = half, reach = reach}
		s.volumes[i] = {center = center - position, x = x, y = y, light = light, half = half, reach = reach, texel = texel}
		range *= ratio
	}
}

@(private)
place :: proc(f: Fit, position: [3]f64) -> Cascade {
	center := f.center - position
	depth := 2 * f.half + f.reach
	return {
		x    = vec4(f.x / (2 * f.half), 0.5 - linalg.dot(f.x, center) / (2 * f.half)),
		y    = vec4(f.y / (2 * f.half), 0.5 - linalg.dot(f.y, center) / (2 * f.half)),
		z    = vec4(f.light / depth, (f.half - linalg.dot(f.light, center)) / depth),
		info = {f32(2 * f.half / SHADOW_SIZE), f32(depth), f32(2 * f.half / depth), 0},
	}
}

// Which ground is drawn at which detail, wherever the camera is.
@(private)
content_hash :: proc(casters: []planet.Patch) -> (h: u64) {
	for &c in casters {
		key := [6]i32{c.origin.x, c.origin.y, c.origin.z, c.info.x, c.info.z, c.center.w > 1e29 ? 1 : 0}
		h += xxhash.XXH3_64_default(mem.ptr_to_bytes(&key))
	}
	return
}

// Redraws cascades whose content changed: one per frame, nearer ones more
// often, plus any that no longer cover the view. Nothing when nothing moved.
@(private)
shadows_draw :: proc(r: ^Renderer, frame: gpu.Buffer_Slice, position: [3]f64) {
	profile.zone("shadows")
	s := &r.shadows
	redraw: bit_set[0 ..< CASCADES]
	signature: [CASCADES]u64
	best, best_score := -1, 0
	for i in 0 ..< CASCADES {
		if s.age[i] > 0 do s.age[i] += 1
		if !s.on {
			// An empty map means full sun; the sky decides what is lit.
			if s.signature[i] != 1 || s.age[i] == 0 do redraw += {i}
			signature[i] = 1
			s.wanted[i] = {half = 1, range = 1}
			continue
		}
		signature[i] = content_hash(r.terrain.planet.casters[i][:])
		d := s.drawn[i]
		moved := linalg.length(d.center - position)
		// The map stays fixed in the world, so small steps do not change it. Larger
		// ones do, because the detail of the ground follows the camera.
		if signature[i] == s.signature[i] && d.light == s.wanted[i].light && d.range == s.wanted[i].range &&
		   moved < s.drawn[i].range * 0.015 { continue }
		if s.age[i] == 0 || d.light != s.wanted[i].light && s.age[i] > 8 || moved + d.range > d.half || d.range != s.wanted[i].range {
			redraw += {i}
		} else if score := s.age[i] << uint(CASCADES - i); score > best_score {
			best, best_score = i, score
		}
	}
	if redraw == {} && best >= 0 do redraw += {best}

	profile.counter("shadow cascades drawn", f64(card(redraw)))
	for i in redraw {
		s.drawn[i] = s.wanted[i]
		s.signature[i] = signature[i]
		s.age[i] = 1
		s.cascades[i] = place(s.drawn[i], position)
		gpu.begin_render(CASCADE_NAMES[i], {}, s.map_, layer = i)
		if s.on do terrain_draw_cascade(&r.terrain, frame, s, i)
		gpu.end_render()
	}
	if redraw != {} {
		gpu.begin_compute("shadow range")
		for i in redraw {
			slice := [4]u32{u32(i), 0, 0, 0}
			index := gpu.upload(&slice)
			gpu.dispatch(s.reduce, {{index}, {s.map_, s.range, s.tiles}, {}}, {SHADOW_TILES / 8, SHADOW_TILES / 8, 1})
			gpu.dispatch(s.widen, {{index}, {s.map_, s.tiles, s.range}, {}}, {SHADOW_TILES / 8, SHADOW_TILES / 8, 1})
		}
		gpu.end_compute()
	}
	for i in 0 ..< CASCADES do s.cascades[i] = place(s.drawn[i], position)
}
