package landscape

import "core:os"
import "core:sync"
import "core:thread"

// Runs `work` for 0 ..< count on all processors and waits. Each number must be independent of the others; then the result does
// not depend on how many processors there are.
share_work :: proc(count: int, data: ^$T, work: proc(data: ^T, i: int)) {
	Job :: struct {
		data:  ^T,
		work:  proc(data: ^T, i: int),
		next:  int,
		count: int,
	}
	job := Job{data, work, 0, count}
	run :: proc(j: ^Job) {
		for {
			i := sync.atomic_add(&j.next, 1)
			if i >= j.count do return
			j.work(j.data, i)
		}
	}
	helpers: [dynamic; 15]^thread.Thread
	for _ in 0 ..< min(os.get_processor_core_count() - 1, count - 1, 15) do append(&helpers, thread.create_and_start_with_poly_data(&job, run))
	run(&job)
	for h in helpers {
		thread.join(h)
		thread.destroy(h)
	}
}
