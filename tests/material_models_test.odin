package tests

import "../engine/gpu"
import "base:runtime"
import "core:log"
import "core:testing"

// Must match Case in shaders/test_material_models.slang.
@(private = "file")
Case :: struct {
	model:            u32,
	roughness, slope: f32,
	white:            f32,
	extra:            [4]f32,
}

// In light that is the same from everywhere, no way to reflect it gives back more than it got.
@(test)
models_make_no_light :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	p, ok := gpu.create_compute_pipeline("test_material_models", "add_up", {1, 1, 1})
	if !testing.expect(t, ok) do return
	defer gpu.destroy_compute_pipeline(&p)
	Kind :: struct {
		name:  string,
		model: u32,
		extra: [4]f32,
		least: f32, // a white one that swallows more is wrong as well
	}
	kinds := [?]Kind {
		{"standard", 0, {}, 0.85},
		{"varnish", 2, {1, 0.2, 0, 0}, 0.8},
		{"brushed", 3, {0.8, 0.3, 0, 0}, 0.8},
		{"cloth, fuzz 0.15", 4, {1, 1, 1, 0.15}, 0.8},
		{"cloth, fuzz 0.4", 4, {1, 1, 1, 0.4}, 0.8},
		{"cloth, fuzz 0.7", 4, {1, 1, 1, 0.7}, 0.8},
		{"cloth, fuzz 1", 4, {1, 1, 1, 1}, 0.8},
		{"cloth, thin fuzz", 4, {0.3, 0.3, 0.3, 0.6}, 0.8},
		{"skin, thick", 5, {1, 0.4, 0.2, 1}, 0.85},
		{"skin, thin", 5, {1, 0.4, 0.2, 0}, 0.85},
	}
	cases: [dynamic]Case
	defer delete(cases)
	for k in kinds do for rough in ([?]f32{0.3, 0.5, 0.75, 1}) do for slope in ([?]f32{0.1, 0.4, 0.7, 1}) do append(&cases, Case{k.model, rough, slope, 1, k.extra})
	input := gpu.create_buffer("checks", len(cases) * size_of(Case), true)
	output := gpu.create_buffer("checks", len(cases) * 4, true)
	defer gpu.destroy_buffer(&input)
	defer gpu.destroy_buffer(&output)
	copy(([^]Case)(input.mapped)[:len(cases)], cases[:])
	gpu.autorelease_scope()
	gpu.begin_frame()
	gpu.begin_compute("checks")
	gpu.dispatch(p, {buffers = {{buffer = input}, {buffer = output}}}, {len(cases), 1, 1})
	gpu.end_compute()
	gpu.end_frame()
	gpu.wait_idle()
	sums := ([^]f32)(output.mapped)[:len(cases)]
	for k, i in kinds {
		low, high: f32 = 1e9, 0
		for j in 0 ..< 16 {
			s, c := sums[i * 16 + j], cases[i * 16 + j]
			low, high = min(low, s), max(high, s)
			testing.expectf(t, s <= 1.03 && s >= k.least, "%s, roughness %.2f, slope %.1f gives back %.3f", k.name, c.roughness, c.slope, s)
		}
		log.infof("%s gives back %.3f to %.3f", k.name, low, high)
	}
}
