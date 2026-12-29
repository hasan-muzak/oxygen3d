package render

import "../gpu"

// Light that a lens scatters around bright things, above all the sun.

@(private)
GLARE_STEPS :: 7

@(private)
Glare :: struct {
	down, up:     [GLARE_STEPS]gpu.Texture, // from a quarter of the picture's width
	shrink, grow: gpu.Compute_Pipeline,
}

@(private)
glare_init :: proc(g: ^Glare) -> bool {
	g.shrink = gpu.create_compute_pipeline("glare", "shrink", {8, 8, 1}) or_return
	g.grow = gpu.create_compute_pipeline("glare", "grow", {8, 8, 1}) or_return
	return true
}

@(private)
glare_free_targets :: proc(g: ^Glare) {
	for &t in g.down do gpu.destroy_texture(&t)
	for &t in g.up do gpu.destroy_texture(&t)
}

@(private)
glare_destroy :: proc(g: ^Glare) {
	glare_free_targets(g)
	gpu.destroy_compute_pipeline(&g.shrink)
	gpu.destroy_compute_pipeline(&g.grow)
	g^ = {}
}

// Returns the blurred picture, as luminance times exposure.
@(private)
glare_draw :: proc(g: ^Glare, picture: gpu.Texture, compressed: bool, sampler: gpu.Sampler) -> gpu.Texture {
	w, h := max(1, picture.desc.width / 4), max(1, picture.desc.height / 4)
	if g.down[0].desc.width != w || g.down[0].desc.height != h {
		glare_free_targets(g)
		for i in 0 ..< GLARE_STEPS {
			desc := gpu.Texture_Desc{label = "glare", width = max(1, w >> uint(i)), height = max(1, h >> uint(i)), format = .RGBA16F, usage = {.Sampled, .Storage}}
			g.down[i] = gpu.create_texture(desc)
			if i < GLARE_STEPS - 1 do g.up[i] = gpu.create_texture(desc)
		}
	}
	Constants :: struct { info: [4]f32 }
	gpu.begin_compute("glare")
	for i in 0 ..< GLARE_STEPS {
		c := Constants{{i == 0 && compressed ? 1 : 0, 0, 0, 0}}
		source := i == 0 ? picture : g.down[i - 1]
		gpu.dispatch(g.shrink, {{gpu.upload(&c)}, {source, source, g.down[i]}, {sampler}}, {groups(g.down[i].desc.width), groups(g.down[i].desc.height), 1})
	}
	#reverse for &out, i in g.up[:GLARE_STEPS - 1] {
		// Every step ends up with the same weight: 1/2, then 2/3, 3/4 and so on for all that are coarser.
		n := f32(GLARE_STEPS - i)
		c := Constants{{0, (n - 1) / n, 0, 0}}
		coarse := i == GLARE_STEPS - 2 ? g.down[i + 1] : g.up[i + 1]
		gpu.dispatch(g.grow, {{gpu.upload(&c)}, {g.down[i], coarse, out}, {sampler}}, {groups(out.desc.width), groups(out.desc.height), 1})
	}
	gpu.end_compute()
	return g.up[0]
}
