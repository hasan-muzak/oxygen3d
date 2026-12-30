package render

import "../gpu"
import "core:encoding/endian"
import "core:fmt"
import "core:os"

// The size of the picture has nothing to do with that of the display. A picture is drawn into a texture of any size; this file
// tells which sizes work, shows a picture on a display of another size, and saves its light in full.

Size :: struct {
	name: string,
	size: [2]int,
}

SIZES := [?]Size{{"720p", {1280, 720}}, {"1080p", {1920, 1080}}, {"1440p", {2560, 1440}}, {"4K", {3840, 2160}}, {"5K", {5120, 2880}}, {"8K", {7680, 4320}}}

// Share of the memory the system advises that the engine takes at most; the rest is for other programs and for frames in which old
// and new textures exist together.
MEMORY_SHARE :: 0.8

// What Metal would hold with a picture of `size`, when it is now drawn at the size `now`: every texture with the shape of the picture grows
// with it, the rest stays. Mirrors, halves and the insides of an upscaler are found that way, too.
memory_at :: proc(r: ^Renderer, now, size: [2]int) -> int {
	total := f64(gpu.allocated())
	more := f64(size.x * size.y) / f64(now.x * now.y) - 1
	known := 0
	for m in gpu.memory() do known += m.bytes
	if r.settings.upscaler != "" do total += f64(max(0, gpu.allocated() - known)) * more
	for t in gpu.textures() {
		// Halves and thirds are rounded, so the shape may be off by a pixel.
		if t.flat && abs(t.width * now.y - t.height * now.x) <= now.x + now.y do total += f64(t.bytes) * more
	}
	return int(total)
}

// Why a picture cannot have this size; empty when it can. Never a smaller size instead. `limit` in bytes, 0 for the usual one.
size_problem :: proc(r: ^Renderer, now, size: [2]int, limit := 0) -> string {
	if largest := gpu.largest_texture(); max(size.x, size.y) > largest do return fmt.tprintf("%dx%d is more than the %d pixels this GPU allows", size.x, size.y, largest)
	limit := limit > 0 ? limit : memory_limit()
	need := memory_at(r, now, size)
	if need > limit do return fmt.tprintf("%dx%d needs about %.1f GB, the limit is %.1f GB", size.x, size.y, f64(need) / 1e9, f64(limit) / 1e9)
	return ""
}

memory_limit :: proc() -> int {
	d := gpu.device_info(context.temp_allocator)
	return int(f64(d.working_set) * MEMORY_SHARE)
}

// ---------------------------------------------------------------- showing it

// Holds a picture of any size and draws it to a display.
Preview :: struct {
	picture:      gpu.Texture, // to render into
	across:       gpu.Texture, // already as wide as on the display
	first, second: gpu.Render_Pipeline,
}

preview_picture :: proc(p: ^Preview, size: [2]int) -> gpu.Texture {
	fit(&p.picture, "output", size.x, size.y, .BGRA8, {.Sampled, .Target})
	return p.picture
}

// The picture as large as fits, in the middle, with black around it.
preview_draw :: proc(p: ^Preview, display: gpu.Texture) {
	from, to := [2]f64{f64(p.picture.desc.width), f64(p.picture.desc.height)}, [2]f64{f64(display.desc.width), f64(display.desc.height)}
	share := min(to.x / from.x, to.y / from.y)
	size := [2]int{max(1, int(from.x * share + 0.5)), max(1, int(from.y * share + 0.5))}
	corner := [2]int{(display.desc.width - size.x) / 2, (display.desc.height - size.y) / 2}
	fit(&p.across, "preview", size.x, p.picture.desc.height, .RGBA16F, {.Sampled, .Target})
	k := [2][4]f32{{0, 0, f32(size.x), f32(p.picture.desc.height)}, {}}
	gpu.begin_render("preview", p.across, load = .Discard)
	gpu.draw(need_draw(&p.first, "preview", .RGBA16F), {{gpu.upload(&k)}, {p.picture}, {}}, 3)
	gpu.end_render()
	k = {{f32(corner.x), f32(corner.y), f32(size.x), f32(size.y)}, {1, 0, 0, 0}}
	gpu.begin_render("preview", display, load = .Discard)
	gpu.draw(need_draw(&p.second, "preview", .BGRA8), {{gpu.upload(&k)}, {p.across}, {}}, 3)
	gpu.end_render()
}

preview_destroy :: proc(p: ^Preview) {
	gpu.destroy_texture(&p.picture)
	gpu.destroy_texture(&p.across)
	gpu.destroy_render_pipeline(&p.first)
	gpu.destroy_render_pipeline(&p.second)
	p^ = {}
}

// ---------------------------------------------------------------- saving its light

// Saves the light of the last frame as EXR: linear, exposed, before lens, film and grading. It must have the size of the picture, or this
// says why not. Waits for the GPU.
save_light :: proc(r: ^Renderer, path: string, size: [2]int) -> (problem: string) {
	t := r.light
	if t.native == nil do return "there is no picture yet"
	have := [2]int{t.desc.width, t.desc.height}
	if have != size {
		return fmt.tprintf("the light has %dx%d pixels and the picture %dx%d, because it is scaled up after the camera; choose another way to scale up, or save a PNG", have.x, have.y, size.x, size.y)
	}
	pixels := gpu.fetch_texture(t, 8)
	defer delete(pixels)
	light := ([^][4]f16)(raw_data(pixels))[:size.x * size.y]
	if r.light_packed do for &c in light {
		v := [3]f32{f32(c.r), f32(c.g), f32(c.b)}
		v /= max(1 - max(v.r, v.g, v.b), 1.0 / 4000) // expand in common.slang
		c.rgb = {f16(v.r), f16(v.g), f16(v.b)}
	}
	return write_exr(path, size, light) ? "" : fmt.tprintf("could not write %s", path)
}

// 16-bit red, green and blue, not compressed.
write_exr :: proc(path: string, size: [2]int, pixels: [][4]f16) -> bool {
	head := make([dynamic]byte, context.temp_allocator)
	number :: proc(b: ^[dynamic]byte, v: u32) {
		bytes: [4]byte
		endian.put_u32(bytes[:], .Little, v)
		append(b, ..bytes[:])
	}
	text :: proc(b: ^[dynamic]byte, s: string) {
		append(b, s)
		append(b, 0)
	}
	attribute :: proc(b: ^[dynamic]byte, name, kind: string, bytes: int) {
		text(b, name)
		text(b, kind)
		number(b, u32(bytes))
	}
	number(&head, 20000630)
	number(&head, 2)
	attribute(&head, "channels", "chlist", 3 * 18 + 1)
	for name in ([]string{"B", "G", "R"}) { // in the order of the alphabet
		text(&head, name)
		for v in ([]u32{1, 0, 1, 1}) do number(&head, v) // 16 bits, for the eye as it is, every pixel
	}
	append(&head, 0)
	attribute(&head, "compression", "compression", 1)
	append(&head, 0)
	for name in ([]string{"dataWindow", "displayWindow"}) {
		attribute(&head, name, "box2i", 16)
		for v in ([]u32{0, 0, u32(size.x - 1), u32(size.y - 1)}) do number(&head, v)
	}
	attribute(&head, "lineOrder", "lineOrder", 1)
	append(&head, 0)
	one := transmute(u32)f32(1)
	attribute(&head, "pixelAspectRatio", "float", 4)
	number(&head, one)
	attribute(&head, "screenWindowCenter", "v2f", 8)
	number(&head, 0)
	number(&head, 0)
	attribute(&head, "screenWindowWidth", "float", 4)
	number(&head, one)
	append(&head, 0)

	row := 8 + size.x * 6
	start := len(head) + size.y * 8
	out := make([]byte, start + size.y * row)
	defer delete(out)
	copy(out, head[:])
	for y in 0 ..< size.y {
		at := start + y * row
		endian.put_u64(out[len(head) + y * 8:], .Little, u64(at))
		endian.put_u32(out[at:], .Little, u32(y))
		endian.put_u32(out[at + 4:], .Little, u32(size.x * 6))
		line := ([^]f16)(raw_data(out[at + 8:]))
		for c, x in pixels[y * size.x:][:size.x] {
			for channel, k in ([3]int{2, 1, 0}) do line[k * size.x + x] = c[channel]
		}
	}
	return os.write_entire_file(path, out) == nil
}
