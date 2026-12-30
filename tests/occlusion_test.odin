package tests

import "../engine/render"
import "base:runtime"
import "core:log"
import "core:math"
import "core:testing"

// What a debug view shows once it has settled.
@(private)
stage_view :: proc(s: ^Stage, view: render.Debug_View, layer := 0) -> [][4]u8 {
	s.r.debug, s.r.debug_layer = view, layer
	stage_draw(s, 40, 0)
	out := stage_picture(s)
	s.r.debug = .None
	return out
}

@(private)
part_of :: proc(p: [][4]u8, width: int, x0, y0, x1, y1: int) -> f64 {
	sum := 0.0
	for y in y0 ..< y1 do for x in x0 ..< x1 do sum += f64(p[y * width + x][1])
	return sum / f64((x1 - x0) * (y1 - y0)) / 255
}

// Occlusion takes light from all around away where things stand close, and nothing else: not from open ground, not
// from sunlight, not from the sky.
@(test)
near_occlusion_only_darkens_corners :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	plants, problem := make_plants()
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_models(&plants)
	W, H :: 960, 540
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.weather = .High, false
	{ // bare ground
		s: Stage
		if !testing.expect(t, stage_start(&s, settings, W, H, .Clear)) do return
		defer stage_end(&s)
		stage_settle(&s)
		open := stage_view(&s, .Near_Occlusion)
		defer delete(open)
		save_ppm(&s, open, "ao_bare")
		share := part_of(open, W, W / 2, H * 2 / 3, W, H)
		log.infof("bare ground is %.3f open", share)
		testing.expect(t, share > 0.96, "open ground hides itself")
	}
	settings.models = &plants
	pictures: [2][3][][4]u8
	for &set, i in pictures {
		settings.occlusion = i == 1
		s: Stage
		if !testing.expect(t, stage_start(&s, settings, W, H, .Clear)) do return
		defer stage_end(&s)
		stage_settle(&s)
		set[0], set[1], set[2] = stage_view(&s, .None), stage_view(&s, .Sunlight), stage_view(&s, .Skylight)
		if i == 1 {
			for v in ([?]render.Debug_View{.Near_Occlusion, .Bent_Normals, .Depth_Pyramid, .Motion, .Trust}) {
				p := stage_view(&s, v, v == .Depth_Pyramid ? 3 : 0)
				defer delete(p)
				save_ppm(&s, p, log_name(v))
			}
			testing.expect(t, memory_of("occlusion") > 0)
		} else do testing.expect(t, memory_of("occlusion", "depth pyramid") == 0, "occlusion is off but owns memory")
		save_ppm(&s, set[0], i == 1 ? "ao_on" : "ao_off")
		save_ppm(&s, set[2], i == 1 ? "ao_sky_on" : "ao_sky_off")
	}
	defer for set in pictures do for p in set do delete(p)
	off, on := pictures[0], pictures[1]
	log.infof("picture %.4f to %.4f, light of the sky %.4f to %.4f, sunlight %.1f dB alike", brightness(off[0]), brightness(on[0]), brightness(off[2]), brightness(on[2]), likeness(off[1], on[1]))
	testing.expect(t, likeness(off[1], on[1]) > 40, "sunlight changed")
	testing.expect(t, brightness(on[2]) < brightness(off[2]) - 0.002, "nothing got darker")
	testing.expect(t, brightness(on[0]) > brightness(off[0]) * 0.9, "far too dark")
	testing.expect(t, abs(part_of(on[0], W, 0, 0, W, 40) - part_of(off[0], W, 0, 0, W, 40)) < 0.01, "the sky changed")
}

@(private)
log_name :: proc(v: render.Debug_View) -> string {
	#partial switch v {
	case .Near_Occlusion: return "view_occlusion"
	case .Bent_Normals:   return "view_bent"
	case .Depth_Pyramid:  return "view_pyramid"
	case .Motion:         return "view_motion"
	}
	return "view_trust"
}

// Wet ground mirrors what stands on it. Walking the pyramid must find what a walk without a limit finds.
@(test)
wet_ground_mirrors_the_picture :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	plants, problem := make_plants()
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_models(&plants)
	settings := render.DEFAULT_SETTINGS
	settings.models = &plants
	settings.quality = .Custom
	settings.custom = render.quality_settings({quality = .High})
	W, H :: 960, 540
	pictures: [3][][4]u8
	defer for p in pictures do delete(p)
	mask: []bool // where puddles are
	defer delete(mask)
	place: render.Camera
	for steps, i in ([3]int{0, 48, 256}) {
		settings.custom.mirror_steps = steps
		s: Stage
		if !testing.expect(t, stage_start(&s, settings, W, H, .Clear, rough = 1)) do return
		defer stage_end(&s)
		s.r.env.weather.fixed_ground, s.r.env.weather.wet = true, 1
		// Smooth ground. The edges of trees against the sky, which has no roughness, look the same but for the sky beside them.
		puddles_of :: proc(p: [][4]u8) -> []bool {
			out := make([]bool, len(p))
			for y in 4 ..< H - 4 do next: for x in 4 ..< W - 4 {
				if p[y * W + x][1] >= 110 do continue
				for v in -4 ..= 4 do for u in -4 ..= 4 do if p[(y + v) * W + x + u][1] == 0 do continue next
				out[y * W + x] = true
			}
			return out
		}
		if i == 0 {
			// Puddles stand in few places. From this one, plants stand behind them, so there is something to mirror. A search for the
			// most puddles found another place whenever plants changed a little, and there they mirrored only the sky.
			ground := render.make_ground(settings)
			up := s.place
			at := s.camera.position + [3]f64{-up.y, up.x, 0} * (9 * 25)
			d := at / math.sqrt(at.x * at.x + at.y * at.y + at.z * at.z)
			s.camera.position = d * (render.EARTH_RADIUS + render.surface_height(&ground, d * render.EARTH_RADIUS) + 1.7)
			stage_look(&s, 9 * 75, -8)
			stage_settle(&s)
			place = s.camera
			seen := stage_view(&s, .Roughness)
			defer delete(seen)
			mask = puddles_of(seen)
			share := 0.0
			for m in mask do share += m ? 1.0 / (W * H) : 0
			log.infof("%.1f%% of the picture is puddles", share * 100)
			testing.expect(t, share > 0.002, "no puddles to look at")
		}
		s.camera = place
		stage_settle(&s)
		stage_draw(&s, 60, 0)
		pictures[i] = stage_picture(&s)
		save_ppm(&s, pictures[i], i == 0 ? "mirror_off" : i == 1 ? "mirror_on" : "mirror_far")
	}
	// How alike they are there, and which share of the pixels anybody can see change. The first alone says little about whether something is
	// mirrored: noise anywhere in it counts, and calm puddles beside a mirroring one hide it.
	in_puddles :: proc(mask: []bool, a, b: [][4]u8) -> (alike, changed: f64) {
		sum, n, many := 0.0, 0, 0
		for m, i in mask do if m {
			most := 0
			for c in 0 ..< 3 {
				d := int(a[i][c]) - int(b[i][c])
				sum += f64(d * d)
				most = max(most, abs(d))
			}
			many += int(most > 8)
			n += 1
		}
		return 10 * math.log10(255 * 255 / max(sum / f64(max(n, 1) * 3), 1e-6)), f64(many) / f64(max(n, 1))
	}
	with, mirrored := in_puddles(mask, pictures[0], pictures[1])
	enough, unlike := in_puddles(mask, pictures[1], pictures[2])
	log.infof("in puddles: %.1f dB against no rays, %.1f%% changed; %.1f dB against 256 steps, %.2f%% changed", with, mirrored * 100, enough, unlike * 100)
	testing.expect(t, mirrored > 0.1 && unlike < 0.01, "nothing is mirrored")
	testing.expect(t, enough > 45, "rays end too early")
}

// Pixels at the border have neighbours on one side only, which must not change their light.
@(test)
the_border_is_lit_like_the_rest :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	W, H :: 960, 540
	settings := render.DEFAULT_SETTINGS
	settings.weather, settings.anti_aliasing, settings.render_scale = false, .Off, 1
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, W, H, .Clear, rough = 1)) do return
	defer stage_end(&s)
	stage_look(&s, 0, -60) // nothing but ground
	stage_settle(&s)
	seen := stage_view(&s, .Sun_Visible)
	defer delete(seen)
	inner := part_of(seen, W, 100, 100, W - 100, H - 100)
	left, right := part_of(seen, W, 0, 0, 1, H), part_of(seen, W, W - 1, 0, W, H)
	top, bottom := part_of(seen, W, 0, 0, W, 1), part_of(seen, W, 0, H - 1, W, H)
	log.infof("sunlight inside %.3f, left %.3f, right %.3f, top %.3f, bottom %.3f", inner, left, right, top, bottom)
	testing.expect(t, inner > 0.9)
	for x in ([?]f64{left, right, top, bottom}) do testing.expect(t, abs(x - inner) < 0.02)
}
