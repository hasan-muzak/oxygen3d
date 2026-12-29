package render

import "../gpu"

@(private)
Atmosphere :: struct {
	transmittance, multi: gpu.Texture, // built once
	sky, froxels:         gpu.Texture, // rebuilt every frame
	build_transmittance:  gpu.Compute_Pipeline,
	build_multi:          gpu.Compute_Pipeline,
	build_sky:            gpu.Compute_Pipeline,
	build_froxels:        gpu.Compute_Pipeline,
	built:                bool,
}

@(private)
atmosphere_init :: proc(a: ^Atmosphere) -> bool {
	table :: proc(label: string, w, h: int, d := 1) -> gpu.Texture {
		return gpu.create_texture({label = label, width = w, height = h, depth = d, format = .RGBA16F, usage = {.Sampled, .Storage}})
	}
	a.transmittance = table("transmittance", 256, 64)
	a.multi = table("multiple scattering", 32, 32)
	a.sky = table("sky view", 256, 144)
	a.froxels = table("aerial perspective", 32, 32, 32)
	a.build_transmittance = gpu.create_compute_pipeline("atmosphere_static", "build_transmittance", {8, 8, 1}) or_return
	a.build_multi = gpu.create_compute_pipeline("atmosphere_static", "build_multi_scatter", {8, 8, 1}) or_return
	a.build_sky = gpu.create_compute_pipeline("atmosphere_view", "build_sky", {8, 8, 1}) or_return
	a.build_froxels = gpu.create_compute_pipeline("atmosphere_view", "build_froxels", {4, 4, 1}) or_return
	return true
}

@(private)
atmosphere_destroy :: proc(a: ^Atmosphere) {
	gpu.destroy_texture(&a.transmittance)
	gpu.destroy_texture(&a.multi)
	gpu.destroy_texture(&a.sky)
	gpu.destroy_texture(&a.froxels)
	gpu.destroy_compute_pipeline(&a.build_transmittance)
	gpu.destroy_compute_pipeline(&a.build_multi)
	gpu.destroy_compute_pipeline(&a.build_sky)
	gpu.destroy_compute_pipeline(&a.build_froxels)
	a^ = {}
}

@(private)
atmosphere_update :: proc(a: ^Atmosphere, frame: gpu.Buffer_Slice, sampler: gpu.Sampler, inside: bool) {
	if !a.built {
		a.built = true
		gpu.begin_compute("atmosphere tables")
		gpu.dispatch(a.build_transmittance, {{frame}, {a.transmittance}, {sampler}}, {32, 8, 1})
		gpu.dispatch(a.build_multi, {{frame}, {a.multi, a.transmittance}, {sampler}}, {4, 4, 1})
		gpu.end_compute()
	}
	if !inside do return // from space the post pass marches the few pixels it needs

	b := gpu.Bindings{{frame}, {a.transmittance, a.multi, a.sky, a.froxels}, {sampler}}
	gpu.begin_compute("atmosphere view")
	gpu.dispatch(a.build_sky, b, {32, 18, 1})
	gpu.dispatch(a.build_froxels, b, {8, 8, 1})
	gpu.end_compute()
}
