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

// Sizes go up from here in fixed steps; level 7 covers all that is ever in shadow.
@(private)
LAST_FIRST :: 2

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
	// A cascade of some size always uses the same slot in these.
	wanted:    [CASCADES]Fit,
	drawn:     [CASCADES]Fit,
	signature: [CASCADES]u64, // what the drawn cascade contains
	age:       [CASCADES]int, // frames since it was drawn; 0 is never
	first:     int, // size of the smallest cascade in use
	cascades:  [CASCADES]Cascade, // for the shaders, smallest first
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

	// The sizes never change, or every shadow in view would change at once. Higher
	// up, the smallest one is given to the far end instead, once it is too small
	// to hold any ground that can be seen.
	s.first = 0
	for s.first < LAST_FIRST && cascade_range(s.first) < clearance * 0.5 do s.first += 1
	for level in s.first ..< s.first + CASCADES {
		i := level % CASCADES
		range := cascade_range(level)
		half := range * (1 + MARGIN)
		// Snap to whole texels in world space, in 64 bits, to stop crawling edges.
		texel := 2 * half / SHADOW_SIZE
		sx, sy := linalg.dot(position, x), linalg.dot(position, y)
		center := position + x * (math.floor(sx / texel) * texel - sx) + y * (math.floor(sy / texel) * texel - sy)
		// Long enough for the highest peak to reach in at this sun height.
		reach := min(planet.MAX_HEIGHT / max(elevation, 0.06), 150_000)
		s.wanted[i] = {center = center, x = x, y = y, light = light, range = range, half = half, reach = reach}
		s.volumes[i] = {center = center - position, x = x, y = y, light = light, half = half, reach = reach, texel = texel}
	}
}

@(private)
cascade_range :: proc(level: int) -> f64 {
	return 60 * math.pow(4, f64(level))
}

@(private)
place :: proc(f: Fit, position: [3]f64, slot: int) -> Cascade {
	center := f.center - position
	depth := 2 * f.half + f.reach
	return {
		x    = vec4(f.x / (2 * f.half), 0.5 - linalg.dot(f.x, center) / (2 * f.half)),
		y    = vec4(f.y / (2 * f.half), 0.5 - linalg.dot(f.y, center) / (2 * f.half)),
		z    = vec4(f.light / depth, (f.half - linalg.dot(f.light, center)) / depth),
		info = {f32(2 * f.half / SHADOW_SIZE), f32(depth), f32(f.range), f32(slot)},
	}
}

// Position of a slot among the cascades, smallest first.
@(private)
order :: proc(s: ^Shadows, slot: int) -> int {
	return (slot - s.first %% CASCADES + CASCADES) % CASCADES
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
shadows_draw :: proc(r: ^Renderer, frame: gpu.Buffer_Slice, position: [3]f64, size: f64) {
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
		if r.settings.scatter && s.first + order(s, i) < SCATTER_CASCADES do signature[i] += r.scatter.version[s.first + order(s, i)] * 0x9e3779b97f4a7c15
		d := s.drawn[i]
		moved := linalg.length(d.center - position)
		// The map stays fixed in the world, so small steps do not change it. Larger
		// ones do, because the detail of the ground follows the camera.
		if signature[i] == s.signature[i] && d.light == s.wanted[i].light && d.range == s.wanted[i].range &&
		   moved < s.drawn[i].range * 0.015 { continue }
		if s.age[i] == 0 || d.light != s.wanted[i].light && s.age[i] > 8 || moved + d.range > d.half || d.range != s.wanted[i].range {
			redraw += {i}
		} else if score := s.age[i] << uint(CASCADES - order(s, i)); score > best_score {
			best, best_score = i, score
		}
	}
	if redraw == {} && best >= 0 do redraw += {best}

	profile.counter("shadow cascades drawn", f64(card(redraw)))
	for i in redraw {
		s.drawn[i] = s.wanted[i]
		s.signature[i] = signature[i]
		s.age[i] = 1
		level := s.first + order(s, i)
		models := s.on && r.settings.scatter && level < SCATTER_CASCADES
		if models do scatter_look_cascade(&r.scatter, s.drawn[i], position, level, size)
		gpu.begin_render(CASCADE_NAMES[order(s, i)], {}, s.map_, layer = i)
		if s.on do terrain_draw_cascade(&r.terrain, frame, place(s.drawn[i], position, i), i)
		if models do scatter_draw_cascade(&r.scatter, frame, place(s.drawn[i], position, i))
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
	for i in 0 ..< CASCADES do s.cascades[order(s, i)] = place(s.drawn[i], position, i)
}
