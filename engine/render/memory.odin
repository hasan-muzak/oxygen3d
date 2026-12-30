package render

import "../gpu"
import "core:fmt"
import "core:os"

// One limit for all that the engine holds on the GPU. What must be there comes first: targets of the picture, the ground,
// meshes. What is left goes to pictures that are streamed; they can do with less by being coarser. When even that is not
// enough it is said aloud, never passed over.

Memory_State :: struct {
	limit:    int, // bytes in all
	total:    int, // held now
	streamed: int, // of that, pictures that can become coarser
	over:     int, // bytes above the limit although everything streamed is as small as it gets
	told:     bool,
	wait:     int, // frames until it looks again
	advised:  int, // by the system, looked up once
}

@(private)
MEMORY_LOOKS :: 12 // frames from one look to the next; what was thrown away is really gone by then

@(private)
memory_frame :: proc(r: ^Renderer) {
	m := &r.memory
	if m.advised == 0 do m.advised = memory_limit()
	m.limit = r.settings.memory_budget > 0 ? r.settings.memory_budget : m.advised
	m.wait -= 1
	if m.wait > 0 do return
	m.wait = MEMORY_LOOKS
	known := 0
	for k in gpu.memory() do known += k.bytes
	m.total = max(gpu.allocated(), known)
	wants: [dynamic; 4]Memory_Want
	all := textures_in_use(r)
	for t in all do append(&wants, textures_want(t))
	if r.settings.scatter do append(&wants, mips_want(&r.settings.models.mips))
	if with_ground_pages(r) do append(&wants, ground_pages_want(&r.terrain.pages))
	shares := share_memory(m.limit, m.total, wants[:])
	m.streamed = 0
	for t, i in all {
		t.allowed = shares[i]
		m.streamed += wants[i].now
	}
	if r.settings.scatter {
		r.settings.models.mips.allowed = shares[len(all)]
		m.streamed += wants[len(all)].now
	}
	if with_ground_pages(r) {
		r.terrain.pages.allowed = shares[len(shares) - 1]
		m.streamed += wants[len(shares) - 1].now
	}
	least := 0
	for w in wants do least += w.least
	m.over = max(0, m.total - m.streamed + least - m.limit)
	if m.over > 0 && !m.told do fmt.fprintfln(os.stderr, "GPU memory: %.0f MB more than the limit of %.0f MB are needed, with every streamed picture as small as it gets", f64(m.over) / 1e6, f64(m.limit) / 1e6)
	m.told = m.over > 0
}

Memory_Want :: struct {
	now, least, wanted: int, // bytes
}

// How much each may hold, in the temporary allocator. Everyone gets the least it needs, and what is left in proportion to
// what is wanted beyond that.
share_memory :: proc(limit, total: int, wants: []Memory_Want) -> (shares: []int) {
	shares = make([]int, len(wants), context.temp_allocator)
	left, more := limit - total, 0
	for w, i in wants {
		shares[i] = w.least
		left += w.now - w.least
		more += max(w.wanted - w.least, 0)
	}
	if left <= 0 || more == 0 do return
	for w, i in wants do shares[i] += int(f64(max(w.wanted - w.least, 0)) * min(f64(left) / f64(more), 1))
	return
}
