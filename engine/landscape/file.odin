package landscape

import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem"
import "core:os"

// A landscape in a file: the ground, then the layers with the tiles that something was done to. Little endian.
// A file that was cut off or damaged is refused as a whole.

@(private)
MAGIC :: u32(0x444e_4c4f) // "OLND"
@(private)
VERSION :: u32(1)

@(private)
Head :: struct #packed {
	magic, version: u32,
	size, layers:   u32,
	spacing:        f64,
	check:          u32, // of all that follows
	unused:         u32,
	climate:        Climate,
}

@(private)
Layer_Head :: struct #packed {
	name, tiles:     u32, // bytes, count
	opacity:         f32,
	visible, locked: b8,
	unused:          [2]u8,
}

@(private)
Tile_Head :: struct #packed {
	at:      [2]i32,
	painted: u32,
}

save :: proc(l: ^Landscape, path: string) -> (problem: string) {
	out := make([dynamic]byte, 0, size_of(Head) + len(l.base) * 4 + layer_bytes(l) + 4096)
	defer delete(out)
	put :: proc(out: ^[dynamic]byte, p: rawptr, n: int) { append(out, ..mem.byte_slice(p, n)) }
	head := Head{magic = MAGIC, version = VERSION, size = u32(l.size), layers = u32(len(l.layers)), spacing = l.spacing, climate = l.climate}
	put(&out, &head, size_of(head))
	put(&out, raw_data(l.base), len(l.base) * 4)
	for layer in l.layers {
		h := Layer_Head{name = u32(len(layer.name)), tiles = u32(len(layer.tiles)), opacity = layer.opacity, visible = b8(layer.visible), locked = b8(layer.locked)}
		put(&out, &h, size_of(h))
		append(&out, layer.name)
		for at, t in layer.tiles {
			th := Tile_Head{at, t.paint != nil ? 1 : 0}
			put(&out, &th, size_of(th))
			put(&out, &t.add, size_of(t.add))
			if t.paint != nil do put(&out, t.paint, size_of(t.paint^))
		}
	}
	(^Head)(raw_data(out)).check = hash.crc32(out[size_of(Head):])
	// The old file stays until the new one is complete.
	fresh := fmt.tprintf("%s.new", path)
	if err := os.write_entire_file(fresh, out[:]); err != nil do return fmt.tprintf("cannot write %s (%v)", fresh, err)
	if err := os.rename(fresh, path); err != nil do return fmt.tprintf("cannot replace %s (%v)", path, err)
	return
}

load :: proc(path: string) -> (l: ^Landscape, problem: string) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return nil, fmt.tprintf("cannot read %s (%v)", path, err)
	defer delete(data)
	rest := data
	take :: proc(rest: ^[]byte, to: rawptr, n: int) -> bool {
		if len(rest) < n do return false
		mem.copy(to, raw_data(rest^), n)
		rest^ = rest[n:]
		return true
	}
	head: Head
	if !take(&rest, &head, size_of(head)) || head.magic != MAGIC do return nil, fmt.tprintf("%s is no landscape", path)
	if head.version != VERSION do return nil, fmt.tprintf("%s has version %d, this program reads %d", path, head.version, VERSION)
	if head.size < 64 || head.size > 16384 || head.size % 2 != 0 || !(head.spacing > 0) || math.is_inf(head.spacing) || hash.crc32(rest) != head.check {
		return nil, fmt.tprintf("%s is damaged", path)
	}
	l = make_landscape(int(head.size), head.spacing)
	l.climate = head.climate
	ok := false
	defer if !ok {
		destroy(l)
		l, problem = nil, fmt.tprintf("%s is damaged", path)
	}
	if !take(&rest, raw_data(l.base), len(l.base) * 4) do return
	for _ in 0 ..< head.layers {
		h: Layer_Head
		if !take(&rest, &h, size_of(h)) || int(h.name) > len(rest) do return
		layer := add_layer(l, string(rest[:h.name]))
		rest = rest[h.name:]
		layer.opacity, layer.visible, layer.locked = h.opacity, bool(h.visible), bool(h.locked)
		for _ in 0 ..< h.tiles {
			th: Tile_Head
			if !take(&rest, &th, size_of(th)) do return
			if th.at in layer.tiles || is_empty(tile_region(l, th.at)) || min(th.at.x, th.at.y) < 0 do return
			t := new(Tile)
			layer.tiles[th.at] = t
			if !take(&rest, &t.add, size_of(t.add)) do return
			if th.painted == 0 do continue
			t.paint = new([TILE * TILE]Paint)
			if !take(&rest, t.paint, size_of(t.paint^)) do return
		}
	}
	if len(rest) != 0 do return
	compose(l, whole(l))
	ok = true
	return
}

// How wide the landscape in a file is, in metres, without reading all of it. 0 when it is none.
width_in_file :: proc(path: string) -> f64 {
	f, err := os.open(path)
	if err != nil do return 0
	defer os.close(f)
	// Both kinds of files begin alike: a sign, a version, the size, one more number, the spacing.
	head: struct #packed {
		magic, version, size, more: u32,
		spacing:                    f64,
	}
	#assert(offset_of(Head, spacing) == 16 && offset_of(Store_Head, spacing) == 16)
	n, _ := os.read_at(f, mem.ptr_to_bytes(&head), 0)
	if n != size_of(head) || head.magic != MAGIC && head.magic != STORE_MAGIC do return 0
	width := f64(head.size) * head.spacing
	return width > 0 && width < 1e7 ? width : 0
}
