package tests

import "../engine/environment"
import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:testing"

// Light of the sky by brute force: random paths through round air with every order of
// scattering and no tables. Slow and simple, to check the fast way on the GPU.
Reference :: struct {
	air:   environment.Atmosphere,
	color: int, // one wavelength at a time
}

reference_medium :: proc(r: ^Reference, h: f64) -> (rayleigh, mie, extinction: f64) {
	a := &r.air
	rayleigh = a.rayleigh[r.color] * math.exp(-h / a.rayleigh_height)
	m := math.exp(-h / a.mie_height)
	mie = a.mie * m
	ozone := a.ozone[r.color] * max(0, 1 - abs(h - a.ozone_altitude) / a.ozone_width)
	return rayleigh, mie, rayleigh + mie + a.mie_absorption * m + ozone
}

// Distance to where a ray leaves the air or meets the ground.
reference_end :: proc(r: ^Reference, p, d: [3]f64) -> (t: f64, ground: bool) {
	R := r.air.planet_radius
	b := linalg.dot(p, d)
	c := linalg.dot(p, p)
	if g := b * b - c + R * R; g > 0 && b < 0 {
		if t = -b - math.sqrt(g); t > 1e-6 do return t, true
	}
	T := R + r.air.height
	return -b + math.sqrt(max(b * b - c + T * T, 0)), false
}

reference_sun :: proc(r: ^Reference, p, sun: [3]f64) -> f64 {
	t, ground := reference_end(r, p, sun)
	if ground do return 0
	depth := 0.0
	STEPS :: 48
	for i in 0 ..< STEPS {
		a, b := f64(i) / STEPS, f64(i + 1) / STEPS
		a, b = a * a * t, b * b * t
		_, _, e := reference_medium(r, linalg.length(p + sun * ((a + b) / 2)) - r.air.planet_radius)
		depth += e * (b - a)
	}
	return math.exp(-depth)
}

reference_radiance :: proc(r: ^Reference, start, direction, sun: [3]f64) -> (sum: f64) {
	p, d, weight := start, direction, 1.0
	// Never less than the real extinction anywhere (Woodcock tracking).
	_, _, most := reference_medium(r, 0)
	most = max(most, r.air.ozone[r.color] + r.air.rayleigh[r.color] * math.exp(-10_000 / r.air.rayleigh_height))
	g := r.air.mie_anisotropy
	for _ in 0 ..< 60 {
		end, ground := reference_end(r, p, d)
		t := 0.0
		rayleigh, mie, extinction: f64
		hit := false
		for {
			t -= math.ln(1 - rand.float64()) / most
			if t >= end do break
			rayleigh, mie, extinction = reference_medium(r, linalg.length(p + d * t) - r.air.planet_radius)
			if rand.float64() * most < extinction {
				hit = true
				break
			}
		}
		if !hit {
			if !ground do return
			p = linalg.normalize(p + d * end)
			up := p
			p *= r.air.planet_radius + 0.01
			weight *= r.air.ground_albedo[r.color]
			sum += weight / math.PI * max(linalg.dot(up, sun), 0) * reference_sun(r, p, sun)
			// Leave again, evenly in projected angle.
			d = linalg.normalize(up + random_direction())
			continue
		}
		p += d * t
		weight *= (rayleigh + mie) / extinction
		if weight < 1e-5 do return
		nu := linalg.dot(d, sun)
		pr := 3 / (16 * math.PI) * (1 + nu * nu)
		pm := 3 / (8 * math.PI) * (1 - g * g) / (2 + g * g) * (1 + nu * nu) / math.pow(1 + g * g - 2 * g * nu, 1.5)
		sum += weight * (rayleigh * pr + mie * pm) / (rayleigh + mie) * reference_sun(r, p, sun)
		// The next direction: any, weighted by how likely it is.
		next := random_direction()
		if rand.float64() * (rayleigh + mie) < rayleigh {
			for rand.float64() * 2 > 1 + math.pow(linalg.dot(next, d), 2) do next = random_direction()
		} else {
			s := (1 - g * g) / (1 - g + 2 * g * rand.float64())
			c := clamp((1 + g * g - s * s) / (2 * g), -1, 1)
			side := linalg.normalize(linalg.cross(d, next))
			next = d * c + side * math.sqrt(1 - c * c)
			// Henyey-Greenstein is easy to draw from; this corrects for Cornette-Shanks.
			weight *= 1.5 * (1 + c * c) / (2 + g * g)
		}
		d = next
	}
	return
}

random_direction :: proc() -> [3]f64 {
	z := 2 * rand.float64() - 1
	s, c := math.sincos(2 * math.PI * rand.float64())
	k := math.sqrt(1 - z * z)
	return {k * c, k * s, z}
}

// Light of the sky on level ground for sunlight of 1 lux.
reference_irradiance :: proc(r: ^Reference, elevation: f64, paths: int) -> f64 {
	se, ce := math.sincos(math.to_radians(elevation))
	p := [3]f64{0, 0, r.air.planet_radius + 1}
	sum := 0.0
	for _ in 0 ..< paths do sum += reference_radiance(r, p, linalg.normalize([3]f64{0, 0, 1} + random_direction()), {ce, 0, se})
	return sum * math.PI / f64(paths)
}

half_float :: proc(v: f16) -> f64 { return f64(v) }

// Reads one spot of a table that holds square roots, blending like the GPU.
read_table :: proc(t: gpu.Texture, x, y: f64, row_bytes: []byte) -> (c: [3]f64) {
	w, h := t.desc.width, t.desc.height
	texels := ([^][4]f16)(raw_data(row_bytes))
	u, v := x * f64(w - 1), y * f64(h - 1)
	x0, y0 := clamp(int(u), 0, w - 2), clamp(int(v), 0, h - 2)
	fx, fy := u - f64(x0), v - f64(y0)
	for j in 0 ..< 2 do for i in 0 ..< 2 {
		k := texels[(y0 + j) * w + x0 + i]
		c += [3]f64{half_float(k.r), half_float(k.g), half_float(k.b)} * ((i == 0 ? 1 - fx : fx) * (j == 0 ? 1 - fy : fy))
	}
	return c
}

@(test)
sky_agrees_with_brute_force :: proc(t: ^testing.T) {
	gpu.autorelease_scope()
	if !testing.expect(t, start_gpu()) do return
	context.allocator = runtime.default_allocator()
	air := environment.DEFAULT.atmosphere
	constants := render.atmosphere_constants(&air, math.to_radians(0.2666), {1, 1, 1})
	view := render.Table_View{steps = 32}
	table :: proc(w, h: int) -> gpu.Texture {
		return gpu.create_texture({label = "test table", width = w, height = h, format = .RGBA16F, usage = {.Sampled, .Storage}, cpu_read = true})
	}
	transmittance, multiple, irradiance := table(256, 64), table(32, 32), table(64, 16)
	defer for x in ([]^gpu.Texture{&transmittance, &multiple, &irradiance}) do gpu.destroy_texture(x)
	sampler := gpu.create_linear_sampler()
	defer gpu.destroy_sampler(&sampler)

	gpu.begin_frame()
	gpu.begin_compute("test")
	for entry, i in ([?]string{"gen_transmittance", "gen_multiple", "gen_irradiance"}) {
		p, ok := gpu.create_compute_pipeline("atmosphere_tables", entry, {8, 8, 1})
		if !testing.expect(t, ok) do return
		out := i == 0 ? transmittance : i == 1 ? multiple : irradiance
		gpu.dispatch(p, {{gpu.upload(&constants), gpu.upload(&view)}, {transmittance, i == 2 ? multiple : irradiance, out}, {sampler}}, {(out.desc.width + 7) / 8, (out.desc.height + 7) / 8, 1})
	}
	gpu.end_compute()
	gpu.end_frame()
	gpu.wait_idle()
	bytes := make([]byte, 64 * 16 * 8)
	defer delete(bytes)
	gpu.read_texture(irradiance, bytes, 8)

	r := Reference{air = air}
	rand.reset(1) // the same paths in every run
	// The limit is what the approximation of Hillaire 2020 is known to miss, plus noise.
	for c in ([?][3]f64{{90, 0.08, 20_000}, {30, 0.08, 20_000}, {5, 0.10, 20_000}, {0, 0.15, 20_000}, {-4, 0.35, 20_000}}) {
		mu := math.sin(math.to_radians(c.x))
		root := read_table(irradiance, 0.5 + 0.5 * math.sign(mu) * math.sqrt(abs(mu)), 0, bytes)
		fast := root * root
		slow: [3]f64
		for i in 0 ..< 3 {
			r.color = i
			slow[i] = reference_irradiance(&r, c.x, int(c.z * #config(PATHS, 1)))
		}
		log.infof("sun at %3.0f degrees: tables %v, brute force %v, ratio %.2v", c.x, fast, slow, fast / slow)
		// Dusk is blue, not purple; see DEFAULT.
		if c.x < 0 do testing.expect(t, fast.b > 1.3 * fast.g && fast.r < 1.2 * fast.g)
		for i in 0 ..< 3 do testing.expectf(t, abs(fast[i] / slow[i] - 1) < c.y, "sun at %v degrees, channel %d: %v instead of %v", c.x, i, fast[i], slow[i])
	}
}
