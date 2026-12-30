package tests

import "../engine/gpu"
import "../engine/heightmap"
import "../engine/overlay"
import "../engine/render"
import "base:runtime"
import "core:math"
import "core:os"
import "core:testing"

// Every target that follows the size of the picture is as large as the picture, on whatever display.
@(test)
native_4k_is_4k_everywhere :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.render_scale, settings.anti_aliasing = .Low, 1, .Temporal
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 1280, 720, .Broken)) do return
	defer stage_end(&s)
	stage_draw(&s, 4)
	gpu.wait_idle()
	forecast := render.memory_at(s.r, {1280, 720}, {3840, 2160})
	gpu.destroy_texture(&s.target)
	s.target = gpu.create_texture({label = "output", width = 3840, height = 2160, format = .BGRA8, usage = {.Target}, cpu_read = true})
	stage_draw(&s, 4)
	gpu.wait_idle()
	held := gpu.allocated()
	testing.expectf(t, abs(f64(forecast) / f64(held) - 1) < 0.1, "4K was told to take %d bytes and took %d", forecast, held)
	r := s.r
	for k in ([]gpu.Texture{r.scene, r.depth, r.temporal.depth_before, r.lighting.normals, r.lighting.colors, r.temporal.motion, r.temporal.doubt, r.light}) {
		testing.expectf(t, k.desc.width == 3840 && k.desc.height == 2160, "%s has %dx%d", k.desc.label, k.desc.width, k.desc.height)
	}
	// Nothing smaller than that of the shape of the picture is left from before, but what is meant to be a half or less.
	for k in gpu.textures() do testing.expectf(t, !(k.flat && k.width == 1280 && k.height == 720), "%s kept its old size", k.label)
}

@(test)
sizes_are_refused_and_not_reduced :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	settings := render.DEFAULT_SETTINGS
	settings.quality = .Low
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 640, 360)) do return
	defer stage_end(&s)
	stage_draw(&s, 3)
	now := [2]int{640, 360}
	testing.expect(t, render.size_problem(s.r, now, {1920, 1080}) == "")
	testing.expect(t, render.size_problem(s.r, now, {gpu.largest_texture() + 1, 64}) != "")
	testing.expect(t, render.size_problem(s.r, now, {7680, 4320}, gpu.allocated() + 1_000_000) != "")
}

// Shows a picture on displays of other sizes: its light stays the same, nothing is skipped, and the shape is kept.
@(test)
previews_keep_the_light :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	shown :: proc(pixel: proc(x, y: int) -> u8, from, to: [2]int) -> []byte {
		source := gpu.create_texture({label = "output", width = from.x, height = from.y, format = .BGRA8, usage = {.Sampled, .Target}, cpu_read = true})
		data := make([]byte, from.x * from.y * 4)
		defer delete(data)
		for y in 0 ..< from.y do for x in 0 ..< from.x do for k in 0 ..< 4 do data[(y * from.x + x) * 4 + k] = pixel(x, y)
		gpu.write_texture(source, data, 4)
		p := render.Preview{picture = source}
		defer render.preview_destroy(&p)
		display := gpu.create_texture({label = "display", width = to.x, height = to.y, format = .BGRA8, usage = {.Target}, cpu_read = true})
		defer gpu.destroy_texture(&display)
		gpu.autorelease_scope()
		gpu.begin_frame()
		render.preview_draw(&p, display)
		gpu.end_frame()
		gpu.wait_idle()
		return gpu.fetch_texture(display, 4)
	}
	// Lines of one pixel, black and white, have half the light of white: 188 on the display and not 128.
	lines := shown(proc(x, y: int) -> u8 { return u8(x % 2 * 255) }, {1280, 720}, {320, 180})
	defer delete(lines)
	for x in 8 ..< 312 do testing.expectf(t, abs(int(lines[(90 * 320 + x) * 4]) - 188) <= 2, "lines became %d", lines[(90 * 320 + x) * 4])
	// The same size changes nothing.
	same := shown(proc(x, y: int) -> u8 { return u8((x * 7 + y * 13) % 256) }, {128, 128}, {128, 128})
	defer delete(same)
	for y in 0 ..< 128 do for x in 0 ..< 128 do if v := int(same[(y * 128 + x) * 4]); abs(v - (x * 7 + y * 13) % 256) > 1 {
		testing.expectf(t, false, "%d, %d became %d", x, y, v)
		return
	}
	// Another shape gets black beside it.
	wide := shown(proc(x, y: int) -> u8 { return 200 }, {512, 128}, {256, 256})
	defer delete(wide)
	testing.expect(t, wide[(10 * 256 + 128) * 4] == 0 && abs(int(wide[(128 * 256 + 128) * 4]) - 200) <= 1 && wide[(250 * 256 + 128) * 4] == 0)
}

// Written by us, read by the library of OpenEXR.
@(test)
light_survives_the_way_through_exr :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	when heightmap.EXR {
		_ = os.make_directory("build")
		size := [2]int{37, 21}
		pixels := make([][4]f16, size.x * size.y)
		defer delete(pixels)
		for &c, i in pixels do c = {f16(math.pow(2, f32(i % 20) - 8)), 1, 2, 1}
		testing.expect(t, render.write_exr("build/light.exr", size, pixels))
		m, problem := heightmap.load("build/light.exr")
		defer delete(m.real)
		if !testing.expect_value(t, problem, "") do return
		testing.expect(t, m.width == size.x && m.height == size.y)
		for c, i in pixels do if m.real[i] != f32(c.r) {
			testing.expectf(t, false, "%d: %v became %v", i, c.r, m.real[i])
			return
		}
	}
}

// The panel only asks for things; the program does them between two frames.
@(test)
panel_asks_for_sizes_and_pictures :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, start_gpu()) do return
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.weather = .Low, false
	s: Stage
	if !testing.expect(t, stage_start(&s, settings, 1280, 720, .Clear)) do return
	defer stage_end(&s)
	stage_draw(&s, 3)
	o := new(overlay.Overlay)
	defer free(o)
	if !testing.expect(t, overlay.init(o, 1)) do return
	h := Hand{&s, o}
	o.picture.visible = true
	for _ in 0 ..< 3 do hand_frame(&h)
	testing.expect(t, click(&h, "Size, saving and measuring"))
	for name, i in ([]string{"as the window", "720p, 1280 x 720", "1080p, 1920 x 1080", "1440p, 2560 x 1440", "4K, 3840 x 2160"}) {
		testing.expectf(t, click(&h, name, 180), "cannot click beside %s", name)
		testing.expect_value(t, o.picture.size, render.SIZES[i].size)
	}
	testing.expect(t, click(&h, "4K, 3840 x 2160" if o.picture.size == {3840, 2160} else "5K, 5120 x 2880", -20)) // the arrow back
	testing.expect_value(t, o.picture.size, [2]int{3840, 2160})
	for name, i in ([]string{"Save PNG", "Save EXR", "Measure 120 frames, without the display"}) {
		testing.expect(t, click(&h, name))
		testing.expect_value(t, o.picture.wish, overlay.Picture_Wish(i + 1))
	}
}
