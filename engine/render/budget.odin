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

SCALE_STEP :: 0.05

// The resolution inside, which follows the time the GPU takes.
Resolution :: struct {
	scale:       f64, // 0 before the first frame
	mean:        f64, // ms
	over, under: int, // frames in a row
	wait:        int, // frames until times measured since the last change arrive
	changes:     int,
}

// One frame with a new time. Going down takes a tenth of a second, and two steps when it is far too slow; going up takes
// a second in which the next step would have fitted. Only the GPU counts: when the CPU is what is slow, fewer pixels
// would not help. A change creates new textures, so it moves by steps and rests in between.
resolution_step :: proc "contextless" (s: ^Resolution, ms, target, low, high: f64) -> (scale: f64) {
	if s.scale == 0 || target <= 0 || low >= high {
		s^ = {scale = high, changes = s.changes}
		return high
	}
	s.scale = clamp(s.scale, low, high)
	if s.wait > 0 {
		s.wait -= 1
		s.mean = 0
		return s.scale
	}
	s.mean = s.mean == 0 ? ms : s.mean + (ms - s.mean) * 0.25
	// As if all of the time went into pixels, so the guess for more of them is never too low.
	next := min(s.scale + SCALE_STEP, high)
	grown := s.mean * (next / s.scale) * (next / s.scale)
	s.over = s.mean > target ? s.over + 1 : 0
	s.under = grown < target * 0.93 ? s.under + 1 : 0
	to := s.scale
	if s.over >= 6 do to = max(low, s.scale - (s.mean > target * 1.25 ? 2 : 1) * SCALE_STEP)
	else if s.under >= 60 do to = next
	if to != s.scale do s^ = {scale = to, wait = 6, changes = s.changes + 1}
	return s.scale
}

// The resolution gives way first, because it is seen the least; the other work after that, and it also comes back first.
@(private)
budget_update :: proc(r: ^Renderer) {
	ms, s := gpu.gpu_ms(), &r.settings
	low := f64(s.lowest_scale)
	upscaler, vendor := gpu.find_upscaler(s.upscaler)
	if vendor do low = max(low, f64(upscaler.smallest))
	if s.lowest_scale <= 0 || s.frame_budget <= 0 || (s.anti_aliasing != .Temporal && !vendor) {
		r.resolution = {}
		r.scale = s.render_scale
		r.work = budget_step(&r.budget, ms, s.frame_budget)
		return
	}
	low = min(low, f64(s.render_scale))
	lowest := r.resolution.scale > 0 && r.resolution.scale <= low + 1e-6
	if lowest do r.work = budget_step(&r.budget, ms, s.frame_budget)
	if !lowest || (r.budget.level == 0 && r.budget.over == 0) {
		r.scale = f32(resolution_step(&r.resolution, ms, s.frame_budget, low, f64(s.render_scale)))
		if !lowest do r.work, r.budget = 1, {}
	}
}
