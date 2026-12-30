package render

import "../gpu"

// Depth at half size and coarser, and from it how much each place sees of its surroundings. Reflections walk through
// the same pyramid.

@(private)
PYRAMID_LEVELS :: 7

// How far near occlusion reaches, in metres, and how strong it is. May change from frame to frame.
Near_Look :: struct {
	reach, strength: f64,
}

@(private)
Occlusion :: struct {
	pyramid:  gpu.Texture, // nearest depth
	levels:   [PYRAMID_LEVELS]gpu.Texture, // views of it
	count:    int,
	raw, out: gpu.Texture, // only with Settings.occlusion
	shrink, find, smooth: gpu.Compute_Pipeline,
}

@(private)
with_pyramid :: proc(s: Settings) -> bool {
	return s.outdoors && (s.occlusion || s.weather)
}

@(private)
occlusion_init :: proc(o: ^Occlusion, s: Settings) -> bool {
	o.shrink = gpu.create_compute_pipeline("occlusion", "shrink", {8, 8, 1}) or_return
	if !s.occlusion do return true
	o.find = gpu.create_compute_pipeline("occlusion", "find", {8, 8, 1}) or_return
	o.smooth = gpu.create_compute_pipeline("occlusion", "smooth", {8, 8, 1}) or_return
	return true
}

@(private)
occlusion_free_targets :: proc(o: ^Occlusion) {
	for &v in o.levels do gpu.destroy_view(&v)
	gpu.destroy_texture(&o.pyramid)
	gpu.destroy_texture(&o.raw)
	gpu.destroy_texture(&o.out)
}

@(private)
occlusion_destroy :: proc(o: ^Occlusion) {
	occlusion_free_targets(o)
	for p in ([]^gpu.Compute_Pipeline{&o.shrink, &o.find, &o.smooth}) do gpu.destroy_compute_pipeline(p)
	o^ = {}
}

@(private)
occlusion_resize :: proc(o: ^Occlusion, s: Settings, width, height: int) {
	occlusion_free_targets(o)
	w, h := max(1, width / 2), max(1, height / 2)
	o.pyramid = gpu.create_texture({label = "depth pyramid", width = w, height = h, format = .R32F, usage = {.Sampled, .Storage}, mips = true})
	o.count = 0
	for i in 0 ..< PYRAMID_LEVELS {
		if max(w, h) >> uint(i) == 0 do break
		o.levels[i] = gpu.create_mip_view(o.pyramid, i)
		o.count += 1
	}
	if s.occlusion do for t in ([]^gpu.Texture{&o.raw, &o.out}) do t^ = gpu.create_texture({label = "occlusion", width = w, height = h, format = .RGBA8, usage = {.Sampled, .Storage}})
}

@(private)
occlusion_draw :: proc(r: ^Renderer, frame: gpu.Buffer_Slice) {
	o, none := &r.occlusion, gpu.Texture{}
	size := [2]int{r.depth.desc.width, r.depth.desc.height}
	constants :: proc(r: ^Renderer, below: [2]int) -> gpu.Buffer_Slice {
		q := r.quality
		k := [2][4]f32 {
			{f32(r.near.reach), f32(r.near.strength), f32(q.occlusion_planes), f32(q.occlusion_steps)},
			{f32(below.x), f32(below.y), f32(r.occlusion.count), f32(r.occlusion.pyramid.desc.height) * 0.12},
		}
		return gpu.upload(&k)
	}
	gpu.begin_compute("depth pyramid")
	below := r.depth
	for level in o.levels[:o.count] {
		gpu.dispatch(o.shrink, {{frame, constants(r, {below.desc.width, below.desc.height})}, {below, none, none, none, level, none}, {r.sampler}}, {groups(level.desc.width), groups(level.desc.height), 1})
		below = level
	}
	gpu.end_compute()
	if !r.settings.occlusion do return
	b, n := constants(r, size), r.lighting.normals
	count := [3]int{groups(o.out.desc.width), groups(o.out.desc.height), 1}
	gpu.begin_compute("occlusion")
	gpu.dispatch(o.find, {{frame, b}, {r.depth, o.pyramid, n, none, none, o.raw}, {r.sampler}}, count)
	gpu.dispatch(o.smooth, {{frame, b}, {none, o.pyramid, none, o.raw, none, o.out}, {r.sampler}}, count)
	gpu.end_compute()
}
