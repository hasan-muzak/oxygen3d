package render

import "../gpu"

// Fog, mist, dust and the veil of rain in a volume in front of the camera. Each frame looks
// at one place per cell; the frames before smooth it.

@(private)
FOG_REACH :: 24_000.0

@(private)
Fog :: struct {
	cells:   [2]gpu.Texture,
	sum:     gpu.Texture,
	current: int,
	scatter, add_up: gpu.Compute_Pipeline,
	idle:    bool, // there is none; the volume is empty
}

@(private)
fog_init :: proc(f: ^Fog, q: Quality_Settings) -> bool {
	for t in ([]^gpu.Texture{&f.cells[0], &f.cells[1], &f.sum}) do t^ = gpu.create_texture({
		label = "fog volume", width = q.fog.x, height = q.fog.y, depth = q.fog.z, format = .RGBA16F, usage = {.Sampled, .Storage},
	})
	f.scatter = gpu.create_compute_pipeline("fog_scatter", "scatter", {4, 4, 4}) or_return
	f.add_up = gpu.create_compute_pipeline("fog_sum", "add_up", {8, 8, 1}) or_return
	return true
}

@(private)
fog_destroy :: proc(f: ^Fog) {
	for t in ([]^gpu.Texture{&f.cells[0], &f.cells[1], &f.sum}) do gpu.destroy_texture(t)
	gpu.destroy_compute_pipeline(&f.scatter)
	gpu.destroy_compute_pipeline(&f.add_up)
	f^ = {}
}

@(private)
fog_update :: proc(f: ^Fog, r: ^Renderer, frame, air, shadows: gpu.Buffer_Slice) {
	w, c, a, n, s := &r.weather, &r.clouds, &r.atmosphere, &r.indirect, &r.sky_light
	if !w.foggy {
		f.idle = true
		return
	}
	constants := f.idle ? w.no_history : w.constants
	f.idle = false
	old := f.cells[f.current]
	f.current = 1 - f.current
	new := f.cells[f.current]
	// Where there is no relief or no probe, their constants say so and any texture will do.
	heights, colors, probes := n.heights, n.colors, n.probes
	if heights.native == nil do heights, colors = s.mirror, s.mirror
	if probes[0].native == nil do for &p in probes do p = c.depths
	maps := r.shadows.maps.native != nil ? r.shadows.maps : s.mirror
	gpu.begin_compute("fog")
	size := new.desc
	gpu.dispatch(f.scatter, {
		{frame, air, constants, n.constants, shadows, {buffer = s.harmonics}},
		{w.map_, c.detail, c.depths, a.transmittance, heights, colors, probes[0], probes[1], probes[2], maps, old, new},
		{r.sampler, r.tiling},
	}, {(size.width + 3) / 4, (size.height + 3) / 4, (size.depth + 3) / 4})
	gpu.end_compute()
	gpu.begin_compute("fog sum")
	gpu.dispatch(f.add_up, {{frame, air, constants}, {new, f.sum}, {}}, {groups(size.width), groups(size.height), 1})
	gpu.end_compute()
}
