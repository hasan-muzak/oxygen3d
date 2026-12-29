package render

import "../gpu"

// Keeps the GPU below a number of milliseconds per frame, by doing less of the work whose amount may
// change from frame to frame: samples in clouds, rays of probes, drops of rain. Nothing is
// created or thrown away, so a change costs nothing by itself.

@(private)
WORK := [?]f64{1, 0.75, 0.5, 0.35}

Budget :: struct {
	level: int, // of WORK
	over:  int, // frames in a row that took too long
	under: int, // frames in a row with time left
	mean:  f64, // of the last few frames, ms
}

// Going down takes a quarter of a second of slow frames; going up, two seconds with a fifth of
// the time left. Between the two nothing changes, so it cannot swing back and forth.
budget_step :: proc "contextless" (b: ^Budget, ms, target: f64) -> (share: f64) {
	if target <= 0 {
		b^ = {}
		return 1
	}
	b.mean = b.mean == 0 ? ms : b.mean + (ms - b.mean) * 0.2
	b.over = b.mean > target ? b.over + 1 : 0
	b.under = b.mean < target * 0.8 ? b.under + 1 : 0
	if b.over >= 15 && b.level < len(WORK) - 1 do b.level, b.over = b.level + 1, 0
	if b.under >= 120 && b.level > 0 do b.level, b.under = b.level - 1, 0
	return WORK[b.level]
}

@(private)
budget_update :: proc(r: ^Renderer) {
	r.work = budget_step(&r.budget, gpu.gpu_ms(), r.settings.frame_budget)
}
