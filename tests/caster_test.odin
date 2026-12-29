package tests

import "../engine/planet"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:testing"

// Which ground casts shadows must not depend on where the camera looks, or
// shadows jump when it turns.
@(test)
turning_does_not_change_shadow_casters :: proc(t: ^testing.T) {
	p: planet.Planet
	planet.init(&p, RADIUS)
	defer planet.destroy(&p)

	up := linalg.normalize([3]f64{0.3, 0.8, 0.5})
	ground := max(0, planet.ground_height(RADIUS, up))
	east := linalg.normalize(linalg.cross([3]f64{0, 0, 1}, up))
	north := linalg.cross(up, east)
	light := linalg.normalize(east + up * 0.25)
	x := linalg.normalize(linalg.cross(up, light))
	volumes: [3]planet.Volume
	half := 500.0
	for &v in volumes {
		v = {x = x, y = linalg.cross(light, x), light = light, half = half, reach = 40_000, texel = half / 1024}
		half *= 7
	}

	key :: proc(c: planet.Patch) -> [4]i32 { return {c.origin.x, c.origin.y, c.origin.z, c.info.z * 2 + (c.center.w > 1e29 ? 1 : 0)} }
	before: [len(volumes)][dynamic][4]i32
	defer for b in before do delete(b)
	for yaw in 0 ..< 4 {
		s, c := math.sincos(f64(yaw) * math.PI / 2 + 0.3)
		forward, right := east * c + north * s, north * c - east * s
		view := planet.View {
			position      = up * (RADIUS + ground + 370),
			ground_height = ground,
			// Forward, then the four sides of a 90 degree view.
			planes        = {forward, linalg.normalize(forward + right), linalg.normalize(forward - right),
			                 linalg.normalize(forward + up), linalg.normalize(forward - up)},
			volumes       = volumes[:],
		}
		for _ in 0 ..< 300 {
			planet.update(&p, &view)
			if p.pending == 0 && len(p.new_tiles) == 0 do break
		}
		testing.expectf(t, p.pending == 0, "yaw %d: %d tiles still waiting, %d in use", yaw, p.pending, p.in_use)
		for i in 0 ..< len(volumes) {
			now: [dynamic][4]i32
			for patch in p.casters[i] do append(&now, key(patch))
			slice.sort_by(now[:], proc(a, b: [4]i32) -> bool {
				for k in 0 ..< 4 do if a[k] != b[k] do return a[k] < b[k]
				return false
			})
			if yaw == 0 do before[i] = now
			else {
				testing.expectf(t, slice.equal(now[:], before[i][:]), "volume %d changed: %d casters, then %d", i, len(before[i]), len(now))
				delete(now)
			}
		}
	}
}
