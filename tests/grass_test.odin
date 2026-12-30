package tests

import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"

@(private = "file")
Meadow :: struct {
	stage:    Stage,
	pictures: render.Textures,
	material: render.Material,
}

@(private = "file")
meadow_start :: proc(t: ^testing.T, m: ^Meadow, wind := 0.0) -> bool {
	settings := render.DEFAULT_TEXTURES
	settings.cache = "build/test_grass"
	render.open_textures(&m.pictures, settings)
	problem: string
	m.material, problem = render.load_material("assets/ground/material.json", &m.pictures)
	if !testing.expect(t, problem == "", problem) do return false
	look := render.DEFAULT_SETTINGS
	look.quality, look.material, look.scatter, look.grass, look.weather = .Low, &m.material, false, true, wind > 0
	if !testing.expect(t, stage_start(&m.stage, look, 480, 270, .Clear, wind = wind)) do return false
	m.stage.camera.position -= linalg.normalize(m.stage.camera.position) * 2.3
	stage_look(&m.stage, 0, -10)
	stage_settle(&m.stage)
	return true
}

@(private = "file")
meadow_end :: proc(m: ^Meadow) {
	stage_end(&m.stage)
	render.destroy_material(&m.material)
	render.close_textures(&m.pictures)
}

// Must match Blade in shaders/grass_common.slang.
@(private = "file")
Blade :: struct {
	foot:                    [3]f32,
	shape, look, land, wind: u32,
}

// Those of one level of detail, by where they stand on the planet, in steps of a centimetre.
@(private = "file")
meadow_blades :: proc(m: ^Meadow, level: int) -> map[[3]i64]Blade {
	s := &m.stage
	n := render.grass_count(s.r)
	bytes := gpu.fetch_buffer(s.r.grass.blades, s.r.grass.blades.size)
	defer delete(bytes)
	all := mem.slice_data_cast([]Blade, bytes)
	starts := [3]int{0, 65_536, 65_536 + 196_608}
	first := starts[level]
	out: map[[3]i64]Blade
	for b in all[first:][:n.blades[level]] do out[grid(s.camera.position + linalg.array_cast(b.foot, f64))] = b
	return out
}

@(private = "file")
grid :: proc(p: [3]f64) -> [3]i64 {
	return {i64(math.round(p.x * 100)), i64(math.round(p.y * 100)), i64(math.round(p.z * 100))}
}

// Whether there is one within a centimetre and a half.
@(private = "file")
stands :: proc(all: map[[3]i64]Blade, at: [3]i64) -> bool {
	for x in i64(-1) ..= 1 do for y in i64(-1) ..= 1 do for z in i64(-1) ..= 1 do if (at + {x, y, z}) in all do return true
	return false
}

@(test)
grass_grows_on_the_ground :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	m: Meadow
	defer meadow_end(&m)
	if !meadow_start(t, &m) do return
	s := &m.stage
	n := render.grass_count(s.r)
	log.infof("%v", n)
	testing.expectf(t, n.blades[0] > 500 && n.blades[1] > 5000 && n.blades[2] > 5000 && n.lost == 0, "%v", n)

	// Their feet are on the ground as it is drawn: triangles of 1.2 m, so not everywhere at its exact height.
	near := meadow_blades(&m, 0)
	defer delete(near)
	sum, worst := 0.0, 0.0
	for _, b in near {
		p := s.camera.position + linalg.array_cast(b.foot, f64)
		off := abs(linalg.length(p) - render.EARTH_RADIUS - render.surface_height(&s.r.terrain.planet.ground, p))
		sum += off
		worst = max(worst, off)
	}
	mean := sum / f64(max(len(near), 1))
	log.infof("feet are off by %.3f m on average, %.3f m at most", mean, worst)
	testing.expect(t, mean < 0.08 && worst < 0.6)

	// Whoever takes a step sees the same blades, and nothing slides over the ground.
	s.camera.position += s.camera.forward * 1.5 + s.camera.right * 0.7
	stage_settle(s)
	again := meadow_blades(&m, 0)
	defer delete(again)
	both, kept := 0, 0
	for at, b in near {
		p := s.camera.position - (s.camera.forward * 1.5 + s.camera.right * 0.7)
		to := p + linalg.array_cast(b.foot, f64) - s.camera.position
		d := linalg.length(to)
		if d > 5 || linalg.dot(to / d, s.camera.forward) < 0.9 do continue
		both += 1
		kept += int(stands(again, at))
	}
	log.infof("%d of %d blades seen before are still there", kept, both)
	testing.expect(t, both > 80 && f64(kept) > 0.99 * f64(both))

	// Without density nothing grows, and nothing is drawn.
	s.r.grass_look.density = 0
	stage_draw(s, 1)
	testing.expect_value(t, render.grass_count(s.r).triangles, 0)
}

// What a blade is told about the wind of the last frame is what bent it there. Otherwise it would leave a trail.
@(test)
grass_remembers_the_wind :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	m: Meadow
	defer meadow_end(&m)
	if !meadow_start(t, &m, 9) do return
	stage_draw(&m.stage, 3)
	first := meadow_blades(&m, 0)
	defer delete(first)
	stage_draw(&m.stage, 1)
	second := meadow_blades(&m, 0)
	defer delete(second)
	same, moved := 0, 0
	lowest, highest: f32 = 1e9, 0
	for at, b in second {
		a := first[at] or_continue
		same += int(a.wind & 0xffff == b.wind >> 16)
		moved += int(b.wind & 0xffff != b.wind >> 16)
		v := f32(transmute(f16)u16(b.wind))
		lowest, highest = min(lowest, v), max(highest, v)
	}
	log.infof("%d of %d remember; the wind is %.1f to %.1f m/s, changed for %d", same, len(second), lowest, highest, moved)
	testing.expect(t, len(second) > 500 && f64(same) > 0.99 * f64(len(second)) && f64(moved) > 0.5 * f64(len(second)))
	testing.expect(t, highest > lowest * 1.2 && highest < 40)
}

// Leaving out what is behind hills changes nothing that can be seen.
@(test)
hills_hide_only_hidden_grass :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	m: Meadow
	defer meadow_end(&m)
	if !meadow_start(t, &m) do return
	s := &m.stage
	all, left_out := 0, 0
	for yaw in 0 ..< 8 {
		stage_look(s, f64(yaw) * 45, -4)
		stage_settle(s)
		// How far away everything is, all in the same instant and with the same shift of the picture: with all blades, again, and without
		// the hidden ones.
		films: [3][]byte
		counts: [3]render.Grass_Count
		frame := s.r.frame
		for i in 0 ..< 3 {
			s.r.grass_look.hidden = i < 2
			s.r.frame = frame
			stage_draw(s, 1, 0)
			counts[i] = render.grass_count(s.r)
			films[i] = gpu.fetch_texture(s.r.depth, 4)
		}
		defer for f in films do delete(f)
		differ: [2]int
		first := mem.slice_data_cast([]f32, films[0])
		for z, i in first do for j in 0 ..< 2 do differ[j] += int(z != mem.slice_data_cast([]f32, films[j + 1])[i])
		log.infof("%d degrees: %d of %d cells hidden, %v instead of %v blades, %d of %d pixels differ (%d when nothing is left out)", yaw * 45, counts[2].hidden, counts[0].cells, counts[2].blades, counts[0].blades, differ[1], len(first), differ[0])
		testing.expect_value(t, counts[2].hidden + counts[2].cells, counts[0].cells)
		testing.expect_value(t, differ[0], 0)
		testing.expect(t, differ[1] * 10_000 <= len(first))
		all += counts[0].cells
		left_out += counts[2].hidden
	}
	testing.expectf(t, left_out > all / 50, "only %d of %d were hidden", left_out, all)
}
