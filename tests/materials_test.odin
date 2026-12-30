package tests

import "../engine/gpu"
import "../engine/material"
import "../engine/render"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

@(private = "file")
Bench :: struct {
	stage:     Stage,
	things:    render.Things,
	materials: render.Materials,
}

// Balls with materials side by side in front of the camera.
@(private = "file")
bench_start :: proc(t: ^testing.T, b: ^Bench, folder: string, names: []string) -> bool {
	if !testing.expect(t, start_gpu()) do return false
	if problem := render.open_materials(&b.materials, folder); problem != "" {
		testing.expectf(t, false, "%s", problem)
		return false
	}
	settings := render.DEFAULT_SETTINGS
	settings.quality, settings.things, settings.materials = .Low, &b.things, &b.materials
	settings.anti_aliasing, settings.render_scale = .Off, 1
	ball := render.add_ball(&b.things)
	if !testing.expect(t, stage_start(&b.stage, settings, 640, 360, .Clear)) do return false
	for name, i in names {
		number, problem := render.use_material(&b.materials, name)
		testing.expectf(t, problem == "", "%s", problem)
		c := &b.stage.camera
		body := render.make_body(ball, c.position + c.forward * 6 + c.right * (f64(i) - f64(len(names) - 1) / 2) * 2.2, {0, 0, 1})
		body.material = number
		append(&b.things.bodies, body)
	}
	return true
}

@(private = "file")
bench_end :: proc(b: ^Bench) {
	stage_end(&b.stage)
	render.destroy_things(&b.things)
	render.close_materials(&b.materials)
}

// Draws until everything has arrived.
@(private = "file")
settle :: proc(t: ^testing.T, b: ^Bench) {
	start := time.tick_now()
	for i := 0; i < 8 || render.materials_pending(&b.materials) > 0; i += 1 {
		stage_draw(&b.stage, 1)
		if time.duration_seconds(time.tick_since(start)) > 30 {
			testing.expect(t, false, "materials never arrived")
			break
		}
	}
	stage_draw(&b.stage, 4)
}

@(private = "file")
expect_fine :: proc(t: ^testing.T, m: ^render.Materials) {
	for g in m.groups do testing.expectf(t, g.problem == "", "%s: %s", m.set.materials[g.master].name, g.problem)
	for p in m.pictures do testing.expectf(t, p.problem == "", "%s", p.problem)
}

// What the G-buffer holds in the middle of a ball: albedo and roughness.
@(private = "file")
seen :: proc(b: ^Bench, ball, of: int) -> (color: [3]f32, roughness: f32) {
	l := &b.stage.r.lighting
	w, h := l.colors.desc.width, l.colors.desc.height
	x := w / 2 + int((f32(ball) - f32(of - 1) / 2) * 2.2 / 6 / 0.5463 * f32(h) / 2)
	a, n := gpu.fetch_texture(l.colors, 4), gpu.fetch_texture(l.normals, 4)
	defer delete(a)
	defer delete(n)
	at := (h / 2 * w + x) * 4
	for i in 0 ..< 3 do color[i] = f32(a[at + i]) / 255 * f32(a[at + i]) / 255
	packed := (^u32)(&n[at])^
	return color, f32(packed >> 20 & 1023) / 1023
}

@(test)
materials_reach_the_picture :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	b: Bench
	if !bench_start(t, &b, "assets/materials", {"plain", "rocky_cliff", "ceramic"}) do return
	defer bench_end(&b)
	settle(t, &b)
	expect_fine(t, &b.materials)
	color, roughness := seen(&b, 0, 3)
	testing.expectf(t, abs(color.r - 0.8) < 0.02 && abs(roughness - 0.4) < 0.02, "plain: %v, roughness %v", color, roughness)
	color, _ = seen(&b, 2, 3)
	testing.expectf(t, abs(color.r - 0.78) < 0.02 && abs(color.b - 0.73) < 0.02, "ceramic: %v", color)
	testing.expect(t, b.stage.r.lighting.special)
	_ = os.make_directory("build/pictures")
	save_ppm(b.stage.target, "build/pictures/materials.ppm")

	// Numbers change without a shader being made.
	compiled := b.materials.compiler.compiled + b.materials.compiler.hits
	material.change_parameter(&b.materials.set, b.things.bodies[0].material - 1, "color", {0.1, 0.3, 0.1, 0})
	stage_draw(&b.stage, 5)
	color, _ = seen(&b, 0, 3)
	testing.expectf(t, abs(color.r - 0.1) < 0.02 && abs(color.g - 0.3) < 0.02, "changed: %v", color)
	testing.expect_value(t, b.materials.compiler.compiled + b.materials.compiler.hits, compiled)
}

@(private = "file")
save_ppm :: proc(target: gpu.Texture, path: string) {
	gpu.wait_idle()
	w, h := target.desc.width, target.desc.height
	raw := make([]byte, w * h * 4)
	defer delete(raw)
	gpu.read_texture(target, raw, 4)
	out := make([dynamic]byte)
	defer delete(out)
	append(&out, fmt.tprintf("P6\n%d %d\n255\n", w, h))
	for i in 0 ..< w * h do append(&out, raw[i * 4 + 2], raw[i * 4 + 1], raw[i * 4])
	_ = os.write_entire_file(path, out[:])
}

// Where a material of the glass kind is drawn, and what is seen in its upper and lower half.
@(private = "file")
halves :: proc(b: ^Bench) -> (upper, lower: [3]f32) {
	w, h := b.stage.target.desc.width, b.stage.target.desc.height
	raw := make([]byte, w * h * 4)
	defer delete(raw)
	gpu.wait_idle()
	gpu.read_texture(b.stage.target, raw, 4)
	radius := f32(h) / 2 / 0.5463 / 6
	mean :: proc(raw: []byte, w, x, y: int) -> (sum: [3]f32) {
		for dy in -3 ..= 3 do for dx in -3 ..= 3 {
			at := ((y + dy) * w + x + dx) * 4
			sum += {f32(raw[at + 2]), f32(raw[at + 1]), f32(raw[at])} / 49
		}
		return
	}
	return mean(raw, w, w / 2, h / 2 - int(radius * 0.45)), mean(raw, w, w / 2, h / 2 + int(radius * 0.45))
}

// A ball of glass turns what is behind it upside down: blue sky below, land above.
@(test)
glass_turns_the_world_over :: proc(t: ^testing.T) {
	context.allocator = runtime.default_allocator()
	b: Bench
	if !bench_start(t, &b, "assets/materials", {"clear_glass"}) do return
	defer bench_end(&b)
	settle(t, &b)
	expect_fine(t, &b.materials)
	upper, lower := halves(&b)
	testing.expectf(t, lower.b > lower.r && lower.b - lower.r > upper.b - upper.r + 20, "above %v, below %v", upper, lower)
}
