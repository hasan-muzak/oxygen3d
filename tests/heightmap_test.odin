package tests

import "../engine/heightmap"
import "core:os"
import "core:strings"
import "core:testing"

// The same map in every kind of file must give the same heights.
@(test)
every_file_type_gives_the_same_heights :: proc(t: ^testing.T) {
	expected, problem := heightmap.load("tests/maps/small.r16")
	defer heightmap.destroy(&expected)
	if !testing.expect(t, problem == "", problem) do return
	names := [?]string{"small.png", "small.r32", "raw.tif", "lzw.tif", "deflate.tif", "packbits.tif", "tiled_float.tif",
		"none.exr", "rle.exr", "zip1.exr", "zip16.exr", "piz.exr", "tiled_piz.exr"}
	for name in names {
		m, wrong := heightmap.load(concat({"tests/maps/", name}))
		defer heightmap.destroy(&m)
		if !testing.expectf(t, wrong == "", "%s", wrong) do continue
		if !testing.expectf(t, m.width == 37 && m.height == 37, "%s: %d x %d", name, m.width, m.height) do continue
		worst: f32
		for h, i in expected.whole {
			v := m.whole != nil ? f32(m.whole[i]) : m.real[i] * 65535
			worst = max(worst, abs(v - f32(h)))
		}
		testing.expectf(t, worst < 0.01, "%s: off by %.2f of 65535", name, worst)
	}
}

// Damaged files must be refused, not crash the program.
@(test)
damaged_files_are_refused :: proc(t: ^testing.T) {
	for name in ([?]string{"small.png", "raw.tif", "lzw.tif", "deflate.tif", "packbits.tif", "tiled_float.tif", "zip16.exr", "tiled_piz.exr"}) {
		data, err := os.read_entire_file(concat({"tests/maps/", name}), context.temp_allocator)
		if !testing.expect(t, err == nil) do continue
		path := concat({"build/damaged_", name})
		defer os.remove(path)
		for share in ([?]int{0, 1, 10, 40, 70, 90}) {
			_ = os.write_entire_file(path, data[:len(data) * share / 100])
			m, problem := heightmap.load(path)
			heightmap.destroy(&m)
			testing.expectf(t, problem != "", "%s cut to %d%% was accepted", name, share)
		}
		// Flipped bytes may still give a picture, but must never crash.
		for seed in 1 ..= 60 {
			copied := make([]byte, len(data), context.temp_allocator)
			copy(copied, data)
			for k in 1 ..= 4 do copied[(seed * 7919 * k + k * 31) % min(len(data), 40 * seed)] ~= byte(seed * 37 + k)
			_ = os.write_entire_file(path, copied)
			m, _ := heightmap.load(path)
			heightmap.destroy(&m)
		}
	}
	_, problem := heightmap.load("tests/maps/missing.png")
	testing.expect(t, problem != "")
}

@(private)
concat :: proc(parts: []string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}
