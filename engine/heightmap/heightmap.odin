// Reads height maps written by terrain tools such as Gaea: PNG, TIFF, EXR and
// headerless RAW. Only the first channel counts.
package heightmap

import "core:fmt"
import "core:image/png"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// One of the two is set. Row 0 is the top of the picture.
Image :: struct {
	width, height: int,
	whole:         []u16, // integer files: 0 to 65535 stand for 0 to 1
	real:          []f32, // everything else, as stored
	bits:          int,   // per pixel in the file; 8 is too coarse for smooth ground
}

MAX_SIDE :: 32768

destroy :: proc(m: ^Image, allocator := context.allocator) {
	delete(m.whole, allocator)
	delete(m.real, allocator)
	m^ = {}
}

// `problem` is empty on success, otherwise it says what is wrong with the file.
// It lives in the temporary allocator.
load :: proc(path: string, allocator := context.allocator) -> (m: Image, problem: string) {
	kind := strings.to_lower(filepath.ext(path), context.temp_allocator)
	if kind == ".exr" {
		m, problem = load_exr(path, allocator)
	} else {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil do return {}, fmt.tprintf("cannot read %s: %v", path, err)
		defer delete(data)
		switch kind {
		case ".png":                  m, problem = read_png(data, allocator)
		case ".tif", ".tiff":         m, problem = read_tiff(data, allocator)
		case ".raw", ".r16", ".r32":  m, problem = read_raw(data, kind == ".r32", allocator)
		case: problem = "unknown type; use PNG, TIFF, EXR, RAW, R16 or R32"
		}
	}
	if problem == "" {
		for h in m.real do if math.is_nan(h) || math.is_inf(h) {
			problem = "holds heights that are not numbers"
			break
		}
	}
	if problem != "" {
		destroy(&m, allocator)
		return {}, fmt.tprintf("%s: %s", path, problem)
	}
	return
}

@(private)
valid_size :: proc(width, height: int) -> bool {
	return width >= 4 && height >= 4 && width <= MAX_SIDE && height <= MAX_SIDE
}

BAD_SIZE :: "sides must be between 4 and 32768 pixels"

read_png :: proc(data: []byte, allocator := context.allocator) -> (m: Image, problem: string) {
	img, err := png.load_from_bytes(data, {.do_not_expand_grayscale})
	if err != nil do return {}, fmt.tprintf("not a valid PNG (%v)", err)
	defer png.destroy(img)
	if !valid_size(img.width, img.height) do return {}, BAD_SIZE
	m = {width = img.width, height = img.height, bits = img.depth}
	m.whole = make([]u16, img.width * img.height, allocator)
	if img.depth == 16 {
		pixels := slice.reinterpret([]u16, img.pixels[:])
		for &h, i in m.whole do h = pixels[i * img.channels]
	} else {
		for &h, i in m.whole do h = u16(img.pixels[i * img.channels]) * 257
	}
	return
}

// No header at all: square, little-endian, 16-bit whole or 32-bit real numbers.
read_raw :: proc(data: []byte, real: bool, allocator := context.allocator) -> (m: Image, problem: string) {
	size := real ? 4 : 2
	side := int(math.round(math.sqrt(f64(len(data) / size))))
	if side * side * size != len(data) do return {}, fmt.tprintf("%d bytes are not a square of %d-bit heights", len(data), size * 8)
	if !valid_size(side, side) do return {}, BAD_SIZE
	m = {width = side, height = side, bits = size * 8}
	if real {
		m.real = make([]f32, side * side, allocator)
		copy(slice.to_bytes(m.real), data)
	} else {
		m.whole = make([]u16, side * side, allocator)
		copy(slice.to_bytes(m.whole), data)
	}
	return
}
