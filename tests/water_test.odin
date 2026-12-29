package tests

import "../engine/gpu"
import "../engine/planet"
import "../engine/render"
import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:testing"

// A bowl 20 km wide in high ground, with a lake 100 m deep in it.
@(private)
make_lake :: proc() -> (maps: render.Maps, center: [3]f64, problem: string) {
	N :: 256
	ground, level := make([]u16, N * N), make([]u16, N * N)
	defer delete(ground)
	defer delete(level)
	for y in 0 ..< N do for x in 0 ..< N {
		r := linalg.length([2]f64{f64(x) - 127.5, f64(y) - 127.5}) / 128
		h := 300 + 500 * r * r // m
		ground[y * N + x] = u16(h / 1000 * 65535)
		level[y * N + x] = u16((h < 400 ? 400 : h - 30) / 1000 * 65535)
	}
	_ = os.make_directory("build/lake")
	_ = os.write_entire_file("build/lake/height.r16", slice.to_bytes(ground))
	_ = os.write_entire_file("build/lake/level.r16", slice.to_bytes(level))
	center = linalg.normalize([3]f64{0.6, 0.5, 0.62})
	maps, problem = render.load_maps({{
		path = "build/lake/height.r16",
		placement = {center = center, size = 20_000, high = 1000, fade = 0.05, detail = 1},
		layers = {.Level = "build/lake/level.r16", .Cover = "", .Flow = ""},
	}})
	return
}

@(test)
lakes_are_found_and_carry_the_camera :: proc(t: ^testing.T) {
	gpu.autorelease_scope()
	if !testing.expect(t, start_gpu()) do return
	context.allocator = runtime.default_allocator()
	maps, center, problem := make_lake()
	if !testing.expect(t, problem == "", problem) do return
	defer render.destroy_maps(&maps)
	ground := render.make_ground({maps = &maps, water = true})

	testing.expectf(t, abs(render.surface_height(&ground, center) - 400) < 0.1, "lake at %.2f m", render.surface_height(&ground, center))
	dry := linalg.normalize(center + {0, 0, 0.0011})
	testing.expect(t, render.surface_height(&ground, dry) == planet.ground_height(&ground, dry))
	sea := linalg.normalize(center + {0, 0, 0.01})
	testing.expect(t, render.surface_height(&ground, sea) == 0)

	// Every patch in view that has water on it must be drawn with its water.
	p := new(planet.Planet)
	defer free(p)
	planet.init(p, ground)
	defer planet.destroy(p)
	view := planet.View{position = center * (RADIUS + 1500), ground_height = 400}
	for &plane in view.planes do plane = -center
	for _ in 0 ..< 400 {
		planet.update(p, &view)
		if p.pending == 0 && len(p.new_tiles) == 0 do break
	}
	testing.expectf(t, p.pending == 0, "%d tiles in use, %d waiting", p.in_use, p.pending)
	found, missing := 0, 0
	for patch in p.draws {
		dir := [3]f64{f64(patch.dir.x), f64(patch.dir.y), f64(patch.dir.z)}
		if planet.water_level(&ground, dir) < planet.ground_height(&ground, dir) + 1 do continue
		found += 1
		drawn := false
		for w in p.waters do drawn ||= w.info.y == patch.info.y
		missing += int(!drawn)
	}
	testing.expectf(t, found > 50 && missing == 0, "%d wet patches, %d without water", found, missing)
	testing.expectf(t, len(p.waters) < len(p.draws), "all %d patches count as wet", len(p.draws))
}

// Height of the highest third of the waves: 0.0016 sqrt(g F) U / g while the wind
// raises them over F metres (JONSWAP), at most 0.24 U^2 / g.
@(test)
waves_have_the_height_the_wind_gives_them :: proc(t: ^testing.T) {
	spectrum := make([][4]f32, 256 * 256 * 3)
	defer delete(spectrum)
	for wind in ([?]f64{6, 9, 14}) {
		heights := render.make_spectrum(spectrum, wind)
		total := math.sqrt(f64(linalg.dot(heights, heights)))
		expected := min(0.0016 * math.sqrt(9.81 * 200_000) * wind / 9.81, 0.24 * wind * wind / 9.81)
		testing.expectf(t, abs(total / expected - 1) < 0.02, "wind %.0f m/s: %.2f m, expected %.2f m", wind, total, expected)
	}
}
