package tests

import "../engine/gpu"
import "../engine/landscape"
import "../engine/render"
import "base:runtime"
import "core:log"
import "core:os"
import "core:testing"

@(private = "file")
Ground_Bench :: struct {
	stage:    Stage,
	pictures: render.Textures,
	material: render.Material,
	maps:     render.Maps,
}

@(private = "file")
ground_start :: proc(t: ^testing.T, b: ^Ground_Bench, pages: bool, land := false) -> bool {
	settings := render.DEFAULT_TEXTURES
	settings.cache = "build/test_ground"
	render.open_textures(&b.pictures, settings)
	problem: string
	b.material, problem = render.load_material("assets/ground/material.json", &b.pictures)
	if !testing.expect(t, problem == "", problem) do return false
	look := render.DEFAULT_SETTINGS
	look.quality, look.material, look.weather, look.scatter, look.render_scale, look.ground_pages = .Low, &b.material, false, false, 1, pages
	if land do look.maps = &b.maps
	if !testing.expect(t, stage_start(&b.stage, look, 640, 360, .Clear)) do return false
	stage_look(&b.stage, 0, -20)
	return true
}

@(private = "file")
ground_end :: proc(b: ^Ground_Bench) {
	stage_end(&b.stage)
	gpu.wait_idle()
	render.destroy_material(&b.material)
	render.close_textures(&b.pictures)
}

@(private = "file")
ground_picture :: proc(b: ^Ground_Bench) -> []byte {
	stage_settle(&b.stage)
	stage_draw(&b.stage, 64, 0)
	gpu.wait_idle()
	return gpu.fetch_texture(b.stage.target, 4)
}

// Mixed once and kept, the ground looks as it does when it is mixed for every pixel, and with little memory it only gets coarser.
@(test)
ground_mixed_before_looks_the_same :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !os.exists("assets/ground/meadow") || !testing.expect(t, start_gpu()) do return
	taken: [2][]byte
	defer for p in taken do delete(p)
	for k in 0 ..< 2 {
		b := new(Ground_Bench)
		defer free(b)
		if !ground_start(t, b, k == 1) do return
		defer ground_end(b)
		taken[k] = ground_picture(b)
		if k == 0 do continue
		g := &b.stage.r.terrain.pages
		n := g.numbers
		testing.expectf(t, n.seen > 20 && n.missing == 0 && n.baked == 0, "it does not come to rest: %v", n)
		render.forget_pages(&b.pictures) // of the pictures: nobody but the pages of the ground needs them
		again := ground_picture(b)
		defer delete(again)
		mean, _ := difference(taken[1], again, 24)
		testing.expectf(t, mean < 0.5, "%.3f apart without the pictures", mean)

		m := &b.stage.r.memory
		b.stage.r.settings.memory_budget = 100_000_000
		stage_draw(&b.stage, 120, 0)
		testing.expectf(t, g.layers == 1 && m.over > 0, "%d layers although there is no memory", g.layers)
	}
	mean, share := difference(taken[0], taken[1], 40)
	log.infof("%.3f of 255 apart, %.3f %% by more than 40", mean, share * 100)
	testing.expectf(t, mean < 6 && share < 0.01, "%.3f of 255 apart, %.3f %% by more than 40", mean, share * 100)
}

// When somebody changes the land, its pages follow by themselves.
@(test)
pages_follow_the_land :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !os.exists("assets/ground/meadow") || !testing.expect(t, start_gpu()) do return
	l := landscape.make_landscape(512, 4)
	defer landscape.destroy(l)
	for &h in l.base do h = 200
	landscape.compose(l, landscape.whole(l))
	taken: [3][]byte // flat; hills made while it runs; hills from the start
	defer for p in taken do delete(p)
	hills :: proc(l: ^landscape.Landscape) {
		for &h, i in l.base do h = 200 + 25 * f32((i % l.size / 16 + i / l.size / 16) % 2)
		landscape.compose(l, landscape.whole(l))
	}
	from: [3]f64
	for k in 0 ..< 2 {
		b := new(Ground_Bench)
		defer free(b)
		land, problem := render.show_landscape(&b.maps, l, dry_place(9))
		if !testing.expect(t, problem == "", problem) do return
		defer render.destroy_maps(&b.maps)
		defer render.hide_landscape(land)
		if !ground_start(t, b, true, land = true) do return
		defer ground_end(b)
		// The stage stands on the ground it finds, which is not the same both times.
		if k == 0 do from = b.stage.camera.position * (1 + 60 / render.EARTH_RADIUS)
		b.stage.camera.position = from
		if k == 1 {
			taken[2] = ground_picture(b)
			break
		}
		taken[0] = ground_picture(b)
		drawn := b.stage.r.terrain.pages.numbers.again_all
		hills(l)
		render.finish_landscape(b.stage.r, land)
		stage_draw(&b.stage, 60, 0)
		taken[1] = ground_picture(b)
		testing.expect(t, b.stage.r.terrain.pages.numbers.again_all > drawn, "no page was drawn again")
	}
	changed, _ := difference(taken[0], taken[1], 24)
	off, _ := difference(taken[1], taken[2], 24)
	log.infof("the hills changed %.2f of 255; %.2f from hills that were there from the start", changed, off)
	testing.expectf(t, changed > 4 && off < changed * 0.25, "changed %.2f, off by %.2f", changed, off)
}
