package heightmap

import "core:c"
import "core:fmt"
import "core:strings"
import exr "vendor:OpenEXRCore"

// Needs the OpenEXR library (brew install openexr).
EXR :: #config(EXR, true)

when EXR {
	// Odin's own binding wants a static library that not every package of Odin
	// contains, so only its types are used here.
	foreign import openexr "system:OpenEXRCore"

	@(private, link_prefix = "exr_", default_calling_convention = "c")
	foreign openexr {
		start_read :: proc(file: ^exr.context_t, path: cstring, setup: ^exr.context_initializer_t) -> exr.result_t ---
		finish :: proc(file: ^exr.context_t) -> exr.result_t ---
		get_storage :: proc(file: exr.const_context_t, part: c.int, out: ^exr.storage_t) -> exr.result_t ---
		get_data_window :: proc(file: exr.const_context_t, part: c.int, out: ^exr.attr_box2i_t) -> exr.result_t ---
		get_channels :: proc(file: exr.const_context_t, part: c.int, out: ^^exr.attr_chlist_t) -> exr.result_t ---
		get_scanlines_per_chunk :: proc(file: exr.const_context_t, part: c.int, out: ^i32) -> exr.result_t ---
		get_tile_sizes :: proc(file: exr.const_context_t, part, level_x, level_y: c.int, w, h: ^i32) -> exr.result_t ---
		read_scanline_chunk_info :: proc(file: exr.const_context_t, part, y: c.int, out: ^exr.chunk_info_t) -> exr.result_t ---
		read_tile_chunk_info :: proc(file: exr.const_context_t, part, x, y, level_x, level_y: c.int, out: ^exr.chunk_info_t) -> exr.result_t ---
		decoding_initialize :: proc(file: exr.const_context_t, part: c.int, info: ^exr.chunk_info_t, pipe: ^exr.decode_pipeline_t) -> exr.result_t ---
		decoding_update :: proc(file: exr.const_context_t, part: c.int, info: ^exr.chunk_info_t, pipe: ^exr.decode_pipeline_t) -> exr.result_t ---
		decoding_choose_default_routines :: proc(file: exr.const_context_t, part: c.int, pipe: ^exr.decode_pipeline_t) -> exr.result_t ---
		decoding_run :: proc(file: exr.const_context_t, part: c.int, pipe: ^exr.decode_pipeline_t) -> exr.result_t ---
		decoding_destroy :: proc(file: exr.const_context_t, pipe: ^exr.decode_pipeline_t) -> exr.result_t ---
	}

	@(private)
	load_exr :: proc(path: string, allocator := context.allocator) -> (m: Image, problem: string) {
		quiet :: proc "c" (_: exr.const_context_t, _: exr.result_t, _: cstring) {}
		setup := exr.DEFAULT_CONTEXT_INITIALIZER
		setup.error_handler_fn = quiet
		file: exr.context_t
		if start_read(&file, strings.clone_to_cstring(path, context.temp_allocator), &setup) != .SUCCESS {
			return {}, "cannot be read as EXR"
		}
		defer finish(&file)

		storage: exr.storage_t
		window: exr.attr_box2i_t
		channels: ^exr.attr_chlist_t
		if get_storage(file, 0, &storage) != .SUCCESS ||
		   get_data_window(file, 0, &window) != .SUCCESS ||
		   get_channels(file, 0, &channels) != .SUCCESS || channels.num_channels < 1 {
			return {}, "has no picture"
		}
		if storage != .SCANLINE && storage != .TILED do return {}, "deep EXR files are not height maps"
		w, h := int(window.max.x) - int(window.min.x) + 1, int(window.max.y) - int(window.min.y) + 1
		if !valid_size(w, h) do return {}, BAD_SIZE

		// Grey pictures use Y; colour ones hold the same height in all three.
		chosen := channels.entries[0].name.str
		for wanted in ([?]string{"R", "Y"}) {
			for channel in channels.entries[:channels.num_channels] {
				if string(channel.name.str) == wanted do chosen = channel.name.str
			}
		}
		m = {width = w, height = h, bits = 32}
		m.real = make([]f32, w * h, allocator)

		pipe := exr.DECODE_PIPELINE_INITIALIZER
		ready := false
		defer if ready do decoding_destroy(file, &pipe)
		// Decodes one chunk whose first pixel lands at x, y.
		chunk :: proc(file: exr.context_t, pipe: ^exr.decode_pipeline_t, ready: ^bool, info: ^exr.chunk_info_t, chosen: cstring, m: Image, x, y: int) -> bool {
			first := !ready^
			if first {
				if decoding_initialize(file, 0, info, pipe) != .SUCCESS do return false
				ready^ = true
			} else if decoding_update(file, 0, info, pipe) != .SUCCESS do return false
			for &c in pipe.channels[:pipe.channel_count] {
				c.decode_to_ptr = nil
				if c.channel_name != chosen do continue
				if x < 0 || y < 0 || x + int(c.width) > m.width || y + int(c.height) > m.height do return false
				if c.x_samples != 1 || c.y_samples != 1 do return false
				c.user_bytes_per_element = 4
				c.user_data_type = u16(exr.pixel_type_t.FLOAT)
				c.user_pixel_stride = 4
				c.user_line_stride = i32(m.width * 4)
				c.decode_to_ptr = ([^]u8)(raw_data(m.real[y * m.width + x:]))
			}
			if first && decoding_choose_default_routines(file, 0, pipe) != .SUCCESS do return false
			return decoding_run(file, 0, pipe) == .SUCCESS
		}
		info: exr.chunk_info_t
		if storage == .SCANLINE {
			lines: i32
			if get_scanlines_per_chunk(file, 0, &lines) != .SUCCESS || lines < 1 do return m, "is damaged"
			for y := window.min.y; y <= window.max.y; y += lines {
				if read_scanline_chunk_info(file, 0, y, &info) != .SUCCESS ||
				   !chunk(file, &pipe, &ready, &info, chosen, m, 0, int(y - window.min.y)) {
					return m, fmt.tprintf("is damaged at line %d", y)
				}
			}
		} else {
			tw, th: i32
			if get_tile_sizes(file, 0, 0, 0, &tw, &th) != .SUCCESS || tw < 1 || th < 1 do return m, "is damaged"
			for y := 0; y < h; y += int(th) {
				for x := 0; x < w; x += int(tw) {
					if read_tile_chunk_info(file, 0, i32(x) / tw, i32(y) / th, 0, 0, &info) != .SUCCESS ||
					   !chunk(file, &pipe, &ready, &info, chosen, m, x, y) {
						return m, fmt.tprintf("is damaged at %d, %d", x, y)
					}
				}
			}
		}
		return
	}
} else {
	// Imports cannot be conditional.
	_ :: c
	_ :: fmt
	_ :: strings
	_ :: exr

	@(private)
	load_exr :: proc(path: string, allocator := context.allocator) -> (m: Image, problem: string) {
		return {}, "this build cannot read EXR (built with -define:EXR=false)"
	}
}
