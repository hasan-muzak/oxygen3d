package texture

import "core:hash"
import "core:mem"
import "core:os"
import "core:fmt"

// One file for each picture: a header, a checksum for every page, then the pages. All pages have the same size, so where
// one lies follows from its number, and one read brings all planes of it.

MAGIC   :: 0x4c54584f // "OXTL"
VERSION :: 2
ALIGN   :: 4096

// Around every page lies a border of the pixels next to it, for filters that look over the edge. 4 pixels are enough for 8
// samples along a slanted surface, and keep blocks of 4 x 4 whole.
BORDER     :: 4
MAX_PLANES :: 4

Kind :: enum u32 {
	Folder,  // color, normal, arm and height
	Picture, // one file with colours
	Data,    // one file with numbers
}

Header :: struct {
	magic, version: u32,
	kind:           Kind,
	width, height:  u32,
	page:           u32, // pixels of a page without its border
	planes:         u32,
	formats:        [MAX_PLANES]Block_Format,
	pages:          u32,
	page_bytes:     u32,
	start:          u32, // of the pages in the file
	mean:           [MAX_PLANES][4]f32, // of each plane, 0 to 1
	light:          [3][256]u32, // of a folder: how many pixels have each value of the first plane, for red, green and blue
	source:         u64, // hash of the files it was made from and of how
	check:          u32, // of the header itself with this 0, and of the checksums
}

Layout :: struct {
	grids: [][2]int, // pages of each mip that fills at least one
	first: []int,    // number of the first page of each
	pages: int,
}

make_layout :: proc(width, height, page: int, allocator := context.allocator) -> (l: Layout) {
	grids := make([dynamic][2]int, allocator)
	first := make([dynamic]int, allocator)
	w, h := width, height
	for {
		grid := [2]int{(w + page - 1) / page, (h + page - 1) / page}
		append(&grids, grid)
		append(&first, l.pages)
		l.pages += grid.x * grid.y
		if w <= page && h <= page do break
		w, h = max(w / 2, 1), max(h / 2, 1)
	}
	l.grids, l.first = grids[:], first[:]
	l.pages += 1 // the small mips
	return
}

delete_layout :: proc(l: Layout) {
	delete(l.grids)
	delete(l.first)
}

// `mip` may be the number of grids, which is the page with the small ones.
page_number :: proc(l: Layout, mip, x, y: int) -> int {
	if mip >= len(l.grids) do return l.pages - 1
	return l.first[mip] + y * l.grids[mip].x + x
}

page_place :: proc(l: Layout, page: int) -> (mip, x, y: int) {
	if page == l.pages - 1 do return len(l.grids), 0, 0
	for mip = len(l.grids) - 1; l.first[mip] > page; mip -= 1 {}
	at := page - l.first[mip]
	return mip, at % l.grids[mip].x, at / l.grids[mip].x
}

parent_page :: proc(l: Layout, mip, x, y: int) -> int {
	if mip + 1 >= len(l.grids) do return l.pages - 1
	a, b := l.grids[mip], l.grids[mip + 1]
	return page_number(l, mip + 1, x * b.x / a.x, y * b.y / a.y)
}

// Where the small mips lie in the last page: the first on the left, the others below each other on its right. `size` is the
// width of the mip if the picture were square.
small_mip_place :: proc(page, size: int) -> [2]int {
	if size * 2 >= page do return {BORDER, BORDER}
	y := BORDER
	for s := page / 4; s > size; s /= 2 do y += s + 2 * BORDER
	return {page / 2 + 3 * BORDER, y}
}

page_side :: proc(page: int) -> int { return page + 2 * BORDER }

// Every page also holds its next smaller mip, so that the GPU can blend between the two with a single look at the table.
LEVELS :: 2

level_bytes :: proc(f: Block_Format, page, level: int) -> int {
	blocks := page_side(page) / 4 >> uint(level)
	return blocks * blocks * block_bytes(f)
}

plane_bytes :: proc(f: Block_Format, page: int) -> int { return level_bytes(f, page, 0) + level_bytes(f, page, 1) }

// ---------------------------------------------------------------- reading

File :: struct {
	handle:    ^os.File,
	header:    Header,
	checks:    []u32,
}

// Refuses whatever does not add up, so that nothing later has to doubt the numbers.
open_file :: proc(path: string) -> (f: File, problem: string) {
	defer if problem != "" do close_file(&f)
	err: os.Error
	f.handle, err = os.open(path)
	if err != nil do return f, fmt.tprintf("cannot open %s (%v)", path, err)
	h := &f.header
	if !read_all(f.handle, mem.ptr_to_bytes(h), 0) do return f, fmt.tprintf("%s is too short", path)
	if h.magic != MAGIC do return f, fmt.tprintf("%s is no file of pages", path)
	if h.version != VERSION do return f, fmt.tprintf("%s was made by version %d, not %d; cook it again", path, h.version, VERSION)
	if !good_page(int(h.page)) || h.planes < 1 || h.planes > MAX_PLANES || h.width < 1 || h.height < 1 || h.width > MAX_SIZE || h.height > MAX_SIZE {
		return f, fmt.tprintf("the header of %s is damaged", path)
	}
	l := make_layout(int(h.width), int(h.height), int(h.page), context.temp_allocator)
	bytes := 0
	for format in h.formats[:h.planes] {
		if format < min(Block_Format) || format > max(Block_Format) do return f, fmt.tprintf("the header of %s is damaged", path)
		bytes += plane_bytes(format, int(h.page))
	}
	if int(h.pages) != l.pages || int(h.page_bytes) != bytes || int(h.start) < size_of(Header) + l.pages * 4 do return f, fmt.tprintf("the header of %s is damaged", path)
	f.checks = make([]u32, h.pages)
	if !read_all(f.handle, mem.slice_to_bytes(f.checks), size_of(Header)) do return f, fmt.tprintf("%s is too short", path)
	if header_check(h^, f.checks) != h.check do return f, fmt.tprintf("the header of %s is damaged", path)
	size, wrong := os.file_size(f.handle)
	if wrong != nil || int(size) < int(h.start) + l.pages * bytes do return f, fmt.tprintf("%s is too short", path)
	return
}

// Mean light of a folder's colours when each is multiplied by `tint` and none gets brighter than 1.
mean_light :: proc(h: ^Header, tint: [3]f32) -> (mean: [3]f32) {
	for k in 0 ..< 3 {
		sum, count: f64
		for n, v in h.light[k] {
			c := f64(v) / 255
			sum += min(c * c * f64(tint[k]), 1) * f64(n)
			count += f64(n)
		}
		mean[k] = f32(sum / max(count, 1))
	}
	return
}

close_file :: proc(f: ^File) {
	if f.handle != nil do os.close(f.handle)
	delete(f.checks)
	f^ = {}
}

// May be called by several threads at once.
read_page :: proc(f: ^File, page: int, out: []byte) -> (problem: string) {
	h := &f.header
	if page < 0 || page >= int(h.pages) || len(out) < int(h.page_bytes) do return "no such page"
	data := out[:h.page_bytes]
	if !read_all(f.handle, data, i64(h.start) + i64(page) * i64(h.page_bytes)) do return "a page cannot be read"
	if hash.crc32(data) != f.checks[page] do return "a page is damaged"
	return
}

@(private)
read_all :: proc(f: ^os.File, out: []byte, at: i64) -> bool {
	done := 0
	for done < len(out) {
		n, err := os.read_at(f, out[done:], at + i64(done))
		if n <= 0 || err != nil && done + n < len(out) do return false
		done += n
	}
	return true
}

@(private)
header_check :: proc(h: Header, checks: []u32) -> u32 {
	h := h
	h.check = 0
	return hash.crc32(mem.slice_to_bytes(checks), hash.crc32(mem.ptr_to_bytes(&h)))
}

good_page :: proc(page: int) -> bool { return page == 64 || page == 128 || page == 256 }

MAX_SIZE :: 32_768
