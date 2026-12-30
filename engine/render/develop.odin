package render

import "../environment"
import "../gpu"
import "../texture"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"

// From the light of the scene to the picture on the display: focus, movement, local exposure, grading and film. Each
// effect is loaded when a number first asks for it, and gives its textures back when none does.

// Must match Grade in shaders/grade.slang.
@(private)
Grade_Constants :: struct {
	white, basic:                [4]f32,
	lift, gamma, gain:           [4]f32,
	shadows, middle, lights:     [4]f32,
	mix_red, mix_green, mix_blue: [4]f32,
	film, look:                  [4]f32,
}

// Must match Post in shaders/post_common.slang.
@(private)
Post_Constants :: struct {
	glare, local, lens, vignette, more, sun: [4]f32,
}

// Must match Lens in shaders/post_common.slang.
Lens_State :: struct {
	sun:                            [4]f32,
	focus, wanted, started, unused: f32,
}

@(private)
AREAS :: [3]int{48, 27, 20}

@(private)
Develop :: struct {
	bake:       gpu.Compute_Pipeline,
	table:      gpu.Texture,
	baked:      Grade_Constants, // what the table was made from
	bakes:      int, // how often it was made, for tests
	look:       gpu.Buffer, // colours from a .cube file
	look_side:  int,

	post:       [2][2]gpu.Render_Pipeline, // [any extra effect][glare]
	inspect:    gpu.Compute_Pipeline, // only for debug views
	fxaa:       gpu.Render_Pipeline,
	before_aa:  gpu.Texture,

	lens:       gpu.Buffer, // Lens_State, written by the GPU
	watch:      gpu.Compute_Pipeline,

	areas:      [2]gpu.Texture,
	collect:    gpu.Compute_Pipeline,
	spread:     gpu.Compute_Pipeline,

	prepare, widest, gather, combine: gpu.Compute_Pipeline, // depth of field
	halves:     [3]gpu.Texture, // the picture, behind the focus, before it
	radii:      gpu.Texture,
	focused:    gpu.Texture,

	fastest, smear: gpu.Compute_Pipeline, // motion blur
	speeds:     gpu.Texture,
	blurred:    gpu.Texture,
}

@(private)
develop_init :: proc(d: ^Develop) -> bool {
	d.bake = gpu.create_compute_pipeline("grade", "bake", {4, 4, 4}) or_return
	d.lens = gpu.create_buffer("lens", size_of(Lens_State), true)
	(^Lens_State)(d.lens.mapped)^ = {}
	d.look = gpu.create_buffer("look", 16, true)
	return true
}

@(private)
develop_destroy :: proc(d: ^Develop) {
	for p in ([]^gpu.Compute_Pipeline{&d.bake, &d.inspect, &d.watch, &d.collect, &d.spread, &d.prepare, &d.widest, &d.gather, &d.combine, &d.fastest, &d.smear}) do gpu.destroy_compute_pipeline(p)
	for &some in d.post do for &p in some do gpu.destroy_render_pipeline(&p)
	gpu.destroy_render_pipeline(&d.fxaa)
	for t in ([]^gpu.Texture{&d.table, &d.before_aa, &d.areas[0], &d.areas[1]}) do gpu.destroy_texture(t)
	defocus_free(d)
	blur_free(d)
	gpu.destroy_buffer(&d.lens)
	gpu.destroy_buffer(&d.look)
	d^ = {}
}

@(private)
defocus_free :: proc(d: ^Develop) {
	for &t in d.halves do gpu.destroy_texture(&t)
	gpu.destroy_texture(&d.radii)
	gpu.destroy_texture(&d.focused)
}

@(private)
blur_free :: proc(d: ^Develop) {
	gpu.destroy_texture(&d.speeds)
	gpu.destroy_texture(&d.blurred)
}

// Loads a pipeline the first time it is used. A shader that does not load is a broken build, not a state to go on in.
@(private)
need :: proc(p: ^gpu.Compute_Pipeline, shader, entry: string, group := [3]int{8, 8, 1}) -> gpu.Compute_Pipeline {
	if p.native == nil {
		ok: bool
		if p^, ok = gpu.create_compute_pipeline(shader, entry, group); !ok do fmt.panicf("cannot load %s from the shader %s", entry, shader)
	}
	return p^
}

// The same for one that draws a triangle over the whole picture.
@(private)
need_draw :: proc(p: ^gpu.Render_Pipeline, shader: string, color: gpu.Format) -> gpu.Render_Pipeline {
	if p.native == nil {
		ok: bool
		if p^, ok = gpu.create_render_pipeline({shader = shader, vertex = "vertex_main", fragment = "fragment_main", color = color}); !ok do fmt.panicf("cannot load the shader %s", shader)
	}
	return p^
}

@(private)
fit :: proc(t: ^gpu.Texture, label: string, w, h: int, format: gpu.Format, usage := bit_set[gpu.Usage]{.Sampled, .Storage}) {
	if t.native != nil && t.desc.width == w && t.desc.height == h && t.desc.format == format do return
	gpu.destroy_texture(t)
	t^ = gpu.create_texture({label = label, width = w, height = h, format = format, usage = usage})
}

// Whether anything needs the variant of the last step that can do everything.
@(private)
has_extras :: proc "contextless" (p: Picture) -> bool {
	return p.sharpen > 0 || p.fringe > 0 || p.distortion != 0 || p.vignette > 0 || p.grain > 0 || p.flare > 0 || has_local(p)
}

@(private)
has_local :: proc "contextless" (p: Picture) -> bool {
	return p.open_shadows > 0 || p.hold_lights > 0 || p.local_contrast != 0
}

// Focal length in metres, from what the camera sees and the size of its sensor.
focal_length :: proc "contextless" (p: Picture, fov_y, aspect: f64) -> f64 {
	return p.sensor / 1000 / (2 * math.tan(fov_y / 2) * aspect)
}

// EV at ISO 100 of the settings of a camera; `time` in seconds.
camera_ev :: proc "contextless" (f_stop, time, iso: f64) -> f64 {
	return math.log2(f_stop * f_stop / time * 100 / iso)
}

@(private)
grade_constants :: proc(p: Picture, tone: Tone, white: f64, look_side: int) -> (g: Grade_Constants) {
	three :: proc(v: [3]f64) -> [4]f32 { return {f32(v.x), f32(v.y), f32(v.z), 0} }
	balance := 1 / environment.black_body_color(white)
	tint := [3]f64{math.pow(2, p.tint * 0.25), math.pow(2, -p.tint * 0.5), math.pow(2, p.tint * 0.25)}
	tint /= linalg.dot(tint, [3]f64{0.2126, 0.7152, 0.0722}) // changes the colour, not the brightness
	g.white = three(p.tint == 0 ? balance : balance * tint)
	g.white.w = f32(int(tone))
	g.basic = {f32(math.pow(2, p.stops)), f32(p.contrast), f32(p.saturation), f32(p.vibrance)}
	g.lift, g.gamma, g.gain = three(p.lift), three(p.gamma), three(p.gain)
	g.shadows, g.middle, g.lights = three(p.shadows), three(p.middle), three(p.lights)
	g.shadows.w = f32(p.pale_lights)
	g.mix_red, g.mix_green, g.mix_blue = three(p.mix_red), three(p.mix_green), three(p.mix_blue)
	// The curve x^a / (x^(a d) b + c) through middle grey and white, solved for b and c.
	a, s, grey, most, shown := p.film_contrast, p.film_shoulder, 0.18, 0.18 * p.film_white, 0.214
	ga, gs, ma, ms := math.pow(grey, a), math.pow(grey, a * s), math.pow(most, a), math.pow(most, a * s)
	g.film = {f32(a), f32(s), f32((ma * shown - ga) / ((ms - gs) * shown)), f32((ms * ga - ma * gs * shown) / ((ms - gs) * shown))}
	g.look = {look_side > 1 ? f32(p.look) : 0, f32(look_side), 0, 0}
	return
}

// Fills the table again if any number has changed.
@(private)
develop_table :: proc(r: ^Renderer) {
	d := &r.develop
	n := r.quality.color_table
	g := grade_constants(r.shown, r.tone, r.env.exposure.white, d.look_side)
	if d.table.native != nil && d.table.desc.width == n && g == d.baked do return
	if d.table.desc.width != n {
		gpu.destroy_texture(&d.table)
		d.table = gpu.create_texture({label = "color table", width = n, height = n, depth = n, format = .RGBA16F, usage = {.Sampled, .Storage}})
	}
	d.baked = g
	d.bakes += 1
	gpu.begin_compute("color table")
	gpu.dispatch(d.bake, {{gpu.upload(&g), {buffer = d.look}}, {d.table}, {}}, {(n + 3) / 4, (n + 3) / 4, (n + 3) / 4})
	gpu.end_compute()
}

// Loads a table of display colours in the .cube format; an empty path takes it away. `problem` is empty on success
// and lives in the temporary allocator.
load_look :: proc(r: ^Renderer, path: string) -> (problem: string) {
	d := &r.develop
	side := 0
	colors := make([dynamic][4]f32, context.temp_allocator)
	if path != "" {
		text, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do return fmt.tprintf("cannot read %s (%v)", path, err)
		if side, problem = parse_look(string(text), &colors); problem != "" do return fmt.tprintf("%s: %s", path, problem)
	} else do append(&colors, [4]f32{})
	gpu.wait_idle()
	gpu.destroy_buffer(&d.look)
	d.look = gpu.create_buffer("look", len(colors) * 16, true)
	copy(([^][4]f32)(d.look.mapped)[:len(colors)], colors[:])
	d.look_side = side
	d.baked = {}
	return ""
}

@(private)
parse_look :: proc(text: string, colors: ^[dynamic][4]f32) -> (side: int, problem: string) {
	rest := text
	number := 0
	for line in strings.split_lines_iterator(&rest) {
		number += 1
		s := strings.trim_space(line)
		if s == "" || s[0] == '#' do continue
		if strings.has_prefix(s, "LUT_3D_SIZE") {
			ok: bool
			if side, ok = strconv.parse_int(strings.trim_space(s[len("LUT_3D_SIZE"):]), 10); !ok || side < 2 || side > 128 do return 0, "LUT_3D_SIZE has to be from 2 to 128"
			continue
		}
		if strings.has_prefix(s, "LUT_1D") do return 0, "only 3D tables work"
		words := strings.fields(s, context.temp_allocator)
		if words[0] == "TITLE" do continue
		first := words[0] == "DOMAIN_MIN" || words[0] == "DOMAIN_MAX" ? 1 : 0
		if len(words) - first != 3 do return 0, fmt.tprintf("line %d needs three numbers", number)
		c: [4]f32
		for w, i in words[first:] {
			ok: bool
			if c[i], ok = strconv.parse_f32(w); !ok || math.is_nan(c[i]) || math.is_inf(c[i]) do return 0, fmt.tprintf("line %d needs three numbers", number)
		}
		if first == 1 {
			edge: f32 = words[0] == "DOMAIN_MAX" ? 1 : 0
			if c.xyz != edge do return 0, "only colours from 0 to 1 work"
			continue
		}
		if len(colors) >= 128 * 128 * 128 do return 0, "too many colours"
		append(colors, c)
	}
	if side == 0 do return 0, "LUT_3D_SIZE is missing"
	if len(colors) != side * side * side do return 0, fmt.tprintf("%d colours instead of %d", len(colors), side * side * side)
	return
}

// Where the sun is in the picture, from 0 to 1, and half the size of its disc there.
@(private)
sun_in_picture :: proc(r: ^Renderer, camera: Camera, aspect: f64) -> (at, size: [2]f64, there: bool) {
	ty := math.tan(camera.fov_y / 2)
	tx := ty * aspect
	d := linalg.dot(r.sun.direction, camera.forward)
	if !r.settings.outdoors || d < 0.05 do return
	at = {0.5 + 0.5 * linalg.dot(r.sun.direction, camera.right) / (d * tx), 0.5 - 0.5 * linalg.dot(r.sun.direction, camera.up) / (d * ty)}
	size = 0.5 * math.tan(r.sun.angular_radius) / [2]f64{tx, ty}
	there = at.x > -0.05 && at.x < 1.05 && at.y > -0.05 && at.y < 1.05
	return
}

@(private)
defocus_draw :: proc(r: ^Renderer, picture: gpu.Texture, camera: Camera, aspect: f64, packed: bool) -> gpu.Texture {
	d, p := &r.develop, r.shown
	need(&d.prepare, "defocus", "prepare"); need(&d.widest, "defocus", "widest"); need(&d.gather, "defocus", "gather"); need(&d.combine, "defocus", "combine")
	w, h := picture.desc.width, picture.desc.height
	hw, hh := (w + 1) / 2, (h + 1) / 2
	largest := f64(hh) * 0.03
	tile := max(4, int(math.ceil(largest)))
	for &t in d.halves do fit(&t, "defocus", hw, hh, .RGBA16F)
	fit(&d.radii, "defocus", (hw + tile - 1) / tile, (hh + tile - 1) / tile, .RG16F)
	fit(&d.focused, "defocus", w, h, .RGBA16F)
	f := focal_length(p, camera.fov_y, aspect)
	k := [3][4]f32 {
		{f32(f), f32(f * f / (2 * p.f_stop * p.sensor / 1000)), f32(largest), NEAR},
		{f32(p.blades), f32(p.blade_curve), f32(1 / p.squeeze), f32(r.quality.defocus_rings)},
		{packed ? 1 : 0, f32(tile), f32(p.defocus), 0.3},
	}
	slice := gpu.upload(&k)
	none: gpu.Texture
	step :: proc(d: ^Develop, p: gpu.Compute_Pipeline, k: gpu.Buffer_Slice, textures: [9]gpu.Texture, sampler: gpu.Sampler, size: [2]int) {
		textures := textures
		gpu.dispatch(p, {{k, {buffer = d.lens}}, textures[:], {sampler}}, {groups(size.x), groups(size.y), 1})
	}
	half, behind, front := d.halves[0], d.halves[1], d.halves[2]
	gpu.begin_compute("defocus")
	step(d, d.prepare, slice, {picture, r.depth, none, none, none, none, half, none, none}, r.sampler, {hw, hh})
	step(d, d.widest, slice, {none, none, half, none, none, none, none, none, d.radii}, r.sampler, {d.radii.desc.width, d.radii.desc.height})
	step(d, d.gather, slice, {none, none, half, d.radii, none, none, behind, front, none}, r.sampler, {hw, hh})
	step(d, d.combine, slice, {picture, r.depth, none, none, behind, front, d.focused, none, none}, r.sampler, {w, h})
	gpu.end_compute()
	return d.focused
}

@(private)
blur_draw :: proc(r: ^Renderer, picture: gpu.Texture, dt: f64, packed: bool) -> gpu.Texture {
	d, p, t := &r.develop, r.shown, &r.temporal
	need(&d.fastest, "motion_blur", "fastest"); need(&d.smear, "motion_blur", "smear")
	w, h := picture.desc.width, picture.desc.height
	longest := f64(h) * p.longest_blur * 0.5
	tile := max(8, int(math.ceil(longest)))
	fit(&d.speeds, "motion blur", (w + tile - 1) / tile, (h + tile - 1) / tile, .RG16F)
	fit(&d.blurred, "motion blur", w, h, .RGBA16F)
	// A frame that took long shows a long way; the shutter is not open for longer than at 24 frames per second.
	open := p.shutter / 360 * min(1, 1.0 / 24 / max(dt, 1e-4))
	k: struct {
		share, info: [4]f32,
		step:        [4]u32,
	}
	k.share = {f32(p.camera_blur * open), f32(p.object_blur * open), f32(longest), NEAR}
	k.info = {packed ? 1 : 0, f32(tile), f32(r.quality.blur_samples), t.moving ? 1 : 0}
	k.step = {r.frame, 0, 0, 0}
	slice := gpu.upload(&k)
	none: gpu.Texture
	moved := t.moving ? t.moved : t.motion
	gpu.begin_compute("motion blur")
	gpu.dispatch(d.fastest, {{slice}, {picture, r.depth, t.motion, moved, none, none, d.speeds}, {r.sampler}}, {groups(d.speeds.desc.width), groups(d.speeds.desc.height), 1})
	gpu.dispatch(d.smear, {{slice}, {picture, r.depth, t.motion, moved, d.speeds, d.blurred, none}, {r.sampler}}, {groups(w), groups(h), 1})
	gpu.end_compute()
	return d.blurred
}

// The picture for a debug view that shows a texture between the passes. What a feature that is off would have
// made is black.
@(private)
inspect :: proc(r: ^Renderer, frame: gpu.Buffer_Slice) -> (picture: gpu.Texture, ok: bool) {
	source, other, pages: gpu.Texture
	k := [4]u32{0, u32(clamp(r.debug_layer, 0, max(r.occlusion.count - 1, 0))), 0, 0}
	#partial switch r.debug {
	case .Motion:         source = r.temporal.motion
	case .Trust:          source, k.x = r.temporal.doubt, 6
	case .Near_Occlusion: source, other, k.x = r.occlusion.out, r.occlusion.raw, 2
	case .Bent_Normals:   source, k.x = r.occlusion.out, 3
	case .Depth_Pyramid:  source, k.x = r.occlusion.pyramid, 4
	case .Farthest_Depth: source, k.x, k.y = r.crowd.farthest, 4, u32(clamp(r.debug_layer, 0, max(r.crowd.level_count - 1, 0)))
	case .Focus:          source, k.x = r.develop.halves[0], 5
	case .Picture_Pool:
		if all := textures_in_use(r); len(all) > 0 {
			pages = all[0].pools[0]
			source = r.depth // something has to be there
			k = {7, u32(clamp(r.debug_layer, 0, pages.desc.layers - 1)), u32(texture.page_side(PAGE)), 0}
		}
	case: return
	}
	if source.native == nil {
		gpu.begin_render("inspect", r.scene)
		gpu.end_render()
		return r.scene, true
	}
	gpu.begin_compute("inspect")
	gpu.dispatch(need(&r.develop.inspect, "inspect", "inspect"), {{frame, gpu.upload(&k)}, {source, other, r.depth, r.scene, pages}, {}}, {groups(r.scene.desc.width), groups(r.scene.desc.height), 1})
	gpu.end_compute()
	return r.scene, true
}

// Everything after the filter over time. `finish` draws over the picture in the last pass.
@(private)
develop_draw :: proc(r: ^Renderer, picture: gpu.Texture, packed: bool, camera: Camera, output: gpu.Texture, frame: gpu.Buffer_Slice, dt: f64, cut: bool, finish: proc(r: ^Renderer, data: rawptr), data: rawptr) {
	d, p := &r.develop, r.shown
	picture := picture
	raw := !r.settings.outdoors || r.debug != .None // plain colours and numbers, which nothing may change
	aspect := f64(output.desc.width) / f64(output.desc.height)
	extras := !raw && has_extras(p)
	defocus := (!raw || r.debug == .Focus) && r.settings.outdoors && p.defocus > 0
	blur := !raw && with_history(r.settings) && p.shutter > 0 && p.longest_blur > 0 && (p.camera_blur > 0 || p.object_blur > 0)
	develop_table(r)

	at, size, there := sun_in_picture(r, camera, aspect)
	if defocus || (!raw && p.flare > 0) {
		k := [3][4]f32 {
			{f32(dt), f32(p.focus), f32(p.focus_speed), cut ? 1 : 0},
			{f32(p.focus_near), f32(max(p.focus_far, p.focus_near)), f32(at.x), f32(at.y)},
			{f32(size.x), f32(size.y), there ? 1 : 0, 0},
		}
		gpu.begin_compute("lens")
		gpu.dispatch(need(&d.watch, "lens", "look", {1, 1, 1}), {{frame, gpu.upload(&k), {buffer = d.lens}}, {r.depth, r.scene}, {}}, {1, 1, 1})
		gpu.end_compute()
	}
	if defocus do picture = defocus_draw(r, picture, camera, aspect, packed)
	else do defocus_free(d)
	if blur do picture = blur_draw(r, picture, dt, packed)
	else do blur_free(d)

	local := extras && has_local(p)
	if local {
		for &t in d.areas do if t.native == nil do t = gpu.create_texture({label = "areas", width = AREAS.x, height = AREAS.y, depth = AREAS.z, format = .RG16F, usage = {.Sampled, .Storage}})
		need(&d.collect, "areas", "gather")
		need(&d.spread, "areas", "spread", {4, 4, 4})
		k := [4]f32{packed ? 1 : 0, 0, 0, 0}
		slice := gpu.upload(&k)
		none: gpu.Texture
		gpu.begin_compute("areas")
		gpu.dispatch(d.collect, {{slice}, {picture, none, d.areas[0]}, {r.sampler}}, {groups(AREAS.x), groups(AREAS.y), 1})
		for i in 0 ..< 2 do gpu.dispatch(d.spread, {{slice}, {none, d.areas[i], d.areas[1 - i]}, {r.sampler}}, {(AREAS.x + 3) / 4, (AREAS.y + 3) / 4, (AREAS.z + 3) / 4})
		gpu.end_compute()
	} else do for &t in d.areas do gpu.destroy_texture(&t)

	glare := !raw && r.settings.glare && p.glare > 0
	k := Post_Constants {
		glare    = {f32(p.glare), packed ? 1 : 0, f32(p.flare), f32(aspect)},
		local    = {f32(p.open_shadows), f32(p.hold_lights), f32(p.local_contrast), local ? 1 : 0},
		lens     = {f32(p.sharpen), f32(p.fringe / 1000), f32(p.distortion), f32(wrap(r.seconds, 61))},
		vignette = {f32(p.vignette), f32(p.vignette_size), f32(p.vignette_round), f32(p.grain)},
		more     = {f32(p.vignette_at.x), f32(p.vignette_at.y), f32(p.grain_size), f32(p.grain_color)},
		sun      = {f32(at.x), f32(at.y), there ? 1 : 0, 0},
	}
	buffers: [dynamic; 3]gpu.Buffer_Slice
	textures: [dynamic; 4]gpu.Texture
	append(&buffers, frame, gpu.upload(&k))
	if extras do append(&buffers, gpu.Buffer_Slice{buffer = d.lens})
	append(&textures, picture, d.table)
	if glare do append(&textures, glare_draw(&r.glare, picture, packed, r.sampler))
	if extras do append(&textures, local ? d.areas[0] : d.table)
	post := &d.post[int(extras)][int(glare)]
	if post.native == nil {
		ok: bool
		post^, ok = gpu.create_render_pipeline({
			shader = fmt.tprintf("post%s%s", extras ? "_extra" : "", glare ? "_glare" : ""), vertex = "vertex_main", fragment = "fragment_main", color = .BGRA8,
		})
		if !ok do panic("cannot load the shader of the last step")
	}
	// The picture is finished in the resolution inside if an upscaler for finished pictures comes after it.
	last := output
	small := upscales(r.settings, .Spatial)
	if small do last = upscaling_small(r)
	smooth := (r.settings.anti_aliasing == .FXAA || r.settings.anti_aliasing == .SMAA) && !with_history(r.settings) && !raw
	target := last
	if smooth {
		fit(&d.before_aa, "fxaa", last.desc.width, last.desc.height, .BGRA8, {.Sampled, .Target})
		target = d.before_aa
	} else do gpu.destroy_texture(&d.before_aa)
	gpu.begin_render("post", target, load = .Discard)
	gpu.draw(post^, {buffers[:], textures[:], {r.sampler}}, 3)
	if smooth {
		gpu.end_render()
		if r.settings.anti_aliasing == .SMAA do smaa_draw(r, d.before_aa, last)
		else {
			gpu.begin_render("fxaa", last, load = .Discard)
			gpu.draw(need_draw(&d.fxaa, "fxaa", .BGRA8), {{}, {d.before_aa}, {r.sampler}}, 3)
		}
	}
	if !smooth || r.settings.anti_aliasing != .SMAA do smaa_destroy(&r.smaa_state)
	if small {
		gpu.end_render()
		large := upscale_picture(r, output)
		gpu.begin_render("show", output, load = .Discard)
		gpu.draw(need_draw(&r.upscaling.show, "show", .BGRA8), {{}, {large}, {r.sampler}}, 3)
	}
	finish(r, data)
	gpu.end_render()
}
