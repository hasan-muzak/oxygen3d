package tests

import "../engine/render"
import "base:runtime"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"
import "core:time"

// The tables hold what follows from the geometry, whoever makes them.
@(test)
smaa_tables_make_sense :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	start := time.now()
	areas, ends := render.smaa_areas(), render.smaa_ends()
	log.infof("made in %.1f ms", time.duration_milliseconds(time.since(start)))
	defer delete(areas)
	defer delete(ends)
	at :: proc(areas: []byte, x, y: int) -> [2]int { return {int(areas[(y * 160 + x) * 2]), int(areas[(y * 160 + x) * 2 + 1])} }
	testing.expect(t, at(areas, 5, 5) == 0, "a line without ends stays as it is")
	// An edge that leaves downwards at the left end, 1 + 1 + 1 pixels long: the line falls from the middle of the edge
	// to half a pixel at the corner, so 1/3 of the first pixel is on the wrong side.
	testing.expect(t, abs(f64(at(areas, 3 * 16, 0 * 16 + 1).x) / 255 - 0.125) < 0.13)
	for right in 0 ..< 5 do for left in 0 ..< 5 do for y in 0 ..< 16 do for x in 0 ..< 16 {
		// Seen in a mirror, nothing changes.
		testing.expect(t, linalg.max(linalg.abs(at(areas, left * 16 + x, right * 16 + y) - at(areas, right * 16 + y, left * 16 + x))) <= 1)
	}
	_ = os.make_directory("build")
	testing.expect(t, os.write_entire_file("build/smaa_areas.bin", areas) == nil && os.write_entire_file("build/smaa_ends.bin", ends) == nil)
}

// Boxes turned by many angles before the sky, once with every kind of anti-aliasing for a single picture. SMAA has to
// come closest to sixteen samples for every pixel, and more work must not make it worse.
@(test)
smaa_beats_fxaa :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	things: render.Things
	defer render.destroy_things(&things)
	settings := plain_settings(&things)
	settings.weather, settings.shadows, settings.glare, settings.occlusion, settings.indirect = false, false, false, false, false
	settings.anti_aliasing, settings.render_scale = .Off, 1
	s, fine: Stage
	if !testing.expect(t, stage_start(&s, settings, 960, 540, .Clear)) do return
	defer stage_end(&s)
	stage_look(&s, 0, 25)
	if !testing.expect(t, stage_start(&fine, settings, 960 * 4, 540 * 4, .Clear)) do return
	defer stage_end(&fine)
	box := render.add_box(&things, {1.5, 1.5, 0.1})
	c := s.camera
	for i in 0 ..< 40 {
		x, y := f64(i % 8) - 3.5, f64(i / 8) - 2
		b := render.make_body(box, c.position + c.forward * 18 + c.right * x * 2.4 + c.up * y * 2.4, i % 2 == 0 ? {0.02, 0.02, 0.02} : {0.9, 0.9, 0.9})
		m := linalg.matrix3_from_quaternion(linalg.quaternion_angle_axis_f64(math.to_radians(f64(i) * 90 / 40), {0, 0, 1}))
		// Flat towards the camera, turned around its view.
		basis := matrix[3, 3]f64{
			c.right.x, c.up.x, -c.forward.x,
			c.right.y, c.up.y, -c.forward.y,
			c.right.z, c.up.z, -c.forward.z,
		}
		b.turn = linalg.quaternion_from_matrix3(basis * m)
		append(&things.bodies, b)
	}
	stage_settle(&s)
	truth := stage_truth(&s, &fine)
	defer delete(truth)
	save_ppm(&s, truth, "edges_truth")
	measure :: proc(s: ^Stage, truth: [][4]u8, aa: render.Anti_Aliasing, look: render.Smaa_Look, name: string) -> f64 {
		_ = render.set_sharpness(s.r, aa, "", 1)
		s.r.smaa = look
		stage_draw(s, 2, 0)
		p := stage_picture(s)
		defer delete(p)
		save_ppm(s, p, name)
		return likeness(p, truth)
	}
	off, fxaa := measure(&s, truth, .Off, {}, "edges_off"), measure(&s, truth, .FXAA, {}, "edges_fxaa")
	smaa: [render.Smaa_Quality]f64
	for &v, q in smaa do v = measure(&s, truth, .SMAA, {q, false}, "edges_smaa")
	deep := measure(&s, truth, .SMAA, {.High, true}, "edges_smaa_depth")
	log.infof("off %.1f, FXAA %.1f, SMAA %.1f, with edges of the depth %.1f dB", off, fxaa, smaa, deep)
	testing.expect(t, smaa[.High] > fxaa + 1 && smaa[.High] > off + 5)
	testing.expect(t, smaa[.Low] > off + 3 && smaa[.Medium] >= smaa[.Low] - 0.1 && smaa[.High] >= smaa[.Medium] - 0.1 && smaa[.Ultra] >= smaa[.High] - 0.1)
	testing.expect(t, deep > smaa[.High] - 0.5)
}
