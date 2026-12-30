package tests

import "../engine/forest"
import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
SMALL_FOREST :: forest.Forest{trees = 3000, grass = 30_000, rocks = 300, tree_reach = 500, triangles = 2000}

@(private = "file")
trees_start :: proc(t: ^testing.T, s: ^Stage, m: ^render.Models, whole: bool) -> bool {
	problem: string
	m^, problem = forest.make_models(SMALL_FOREST, dry_place(9), whole)
	if !testing.expect(t, problem == "", problem) do return false
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.models, settings.weather, settings.render_scale = .Low, m, false, 1
	return testing.expect(t, stage_start(s, settings, 640, 360, .Clear))
}

@(private = "file")
picture_of :: proc(s: ^Stage) -> []byte {
	stage_settle(s)
	stage_draw(s, 40, 0)
	gpu.wait_idle()
	return gpu.fetch_texture(s.target, 4)
}

// Every picture is only as large as it is seen, and nobody can tell. From far away they become small again.
@(test)
trees_have_pictures_as_large_as_they_are_seen :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	taken: [2][]byte
	defer for p in taken do delete(p)
	for whole in 0 ..< 2 {
		s: Stage
		models: render.Models
		if !trees_start(t, &s, &models, whole == 1) do return
		defer render.destroy_models(&models)
		defer stage_end(&s)
		taken[whole] = picture_of(&s)
		n := models.mips.numbers
		if whole == 1 {
			testing.expect_value(t, n.fine[2], models.mips.layers)
			break
		}
		log.infof("from nearby %v pictures of 256, 1024 and 2048 pixels; %.1f ms for the last one", n.fine, n.latency)
		testing.expect(t, n.fine[2] > 0 && n.fine[2] < models.mips.layers && n.failed == 0)
		home := s.camera.position
		s.camera.position *= 1 + 2500 / render.EARTH_RADIUS
		stage_draw(&s, 260, 0)
		testing.expectf(t, models.mips.numbers.fine[2] == 0, "from far away %v pictures of 256, 1024 and 2048 pixels", models.mips.numbers.fine)
		s.camera.position = home
		again := picture_of(&s)
		defer delete(again)
		_, share := difference(again, taken[0], 40)
		testing.expectf(t, share < 0.01, "back again %.2f %% of the pixels are different", share * 100)
	}
	mean, share := difference(taken[0], taken[1], 40)
	log.infof("%.3f of 255 apart, %.3f %% by more than 40", mean, share * 100)
	testing.expectf(t, mean < 2.5 && share < 0.01, "%.3f of 255 apart, %.3f %% by more than 40", mean, share * 100)
}

// With less memory they are coarser, and a file that ends too soon only keeps them coarse.
@(test)
trees_do_with_little :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	s: Stage
	models: render.Models
	if !trees_start(t, &s, &models, false) do return
	defer render.destroy_models(&models)
	defer stage_end(&s)
	stage_settle(&s)
	m := &models.mips
	before := s.r.memory.streamed
	fine := m.numbers.fine
	s.r.settings.memory_budget = s.r.memory.total - before + 9_000_000
	stage_draw(&s, 80, 0)
	log.infof("%d MB of pictures, then %d MB; %v, then %v; %.2f mips coarser", before / 1_000_000, s.r.memory.streamed / 1_000_000, fine, m.numbers.fine, m.numbers.bias)
	testing.expect(t, m.numbers.bias > 0 && s.r.memory.streamed < before && s.r.memory.streamed <= 9_000_000 && s.r.memory.over == 0)
	// Its files get lost, then there is room again.
	kept, _ := os.read_all_directory_by_path("build/models", context.temp_allocator)
	for k in kept do if strings.has_suffix(k.name, ".bc3") {
		f, err := os.open(k.fullpath, {.Write})
		testing.expect(t, err == nil && os.truncate(f, 1000) == nil)
		os.close(f)
	}
	s.r.settings.memory_budget = 0
	stage_settle(&s)
	testing.expectf(t, m.numbers.failed > 0 && render.mips_pending(s.r) == 0, "%v, %d on their way", m.numbers, render.mips_pending(s.r))
	stage_draw(&s, 4, 0)
}

// How far apart two pictures are: on average, and the share of pixels that differ by more than `much` of 255.
@(private)
difference :: proc(a, b: []byte, much: int) -> (mean, share: f64) {
	n := len(a) / 4
	for i in 0 ..< n {
		most := 0
		for k in 0 ..< 3 do most = max(most, abs(int(a[i * 4 + k]) - int(b[i * 4 + k])))
		mean += f64(most) / f64(n)
		if most > much do share += 1 / f64(n)
	}
	return
}
