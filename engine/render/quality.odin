package render

import "../profile"

// How much work goes into light, air and shadows. The formulas are the same at
// every level; only sizes, sample counts and how often things are renewed differ.
Quality :: enum {
	Low,
	Medium,
	High,
	Ultra,
	Cinematic,
}

@(private)
Quality_Settings :: struct {
	transmittance:   [2]int,
	multiple:        int,
	irradiance:      [2]int,
	sky_view:        [2]int,
	sky_steps:       int,
	air:             [3]int, // the volume in front of the camera
	shafts:          bool,   // shadows in the air
	march_steps:     int,    // per pixel, seen from space
	mirror:          int,    // width of the sky for reflections
	mirror_samples:  int,
	shadow_size:     int,    // texels across a map
	cascades:        int,
	first_radius:    f64,    // half the width of the finest map, metres
	shadow_updates:  int,    // maps drawn per frame at most
	shadow_search:   int,    // samples for the width of the penumbra
	shadow_filter:   int,
	contact_steps:   int,
	cloud_share:     int,    // marches one of n x n pixels of the half-size picture per frame
	cloud_steps:     int,    // of a ray
	cloud_near:      int,    // samples towards the sun for the shapes close to each point
	light_width:     int,    // columns of the light in the clouds
	light_slices:    int,
	probes:          int,    // of indirect light, along each side of a grid
	probe_rays:      int,
	fog:             [3]int, // cells of the fog volume
	drops:           int,    // of rain or snow close to the camera, at most
}

@(private)
QUALITY := [Quality]Quality_Settings {
	.Low = {
		transmittance = {128, 32}, multiple = 32, irradiance = {64, 16}, sky_view = {128, 80}, sky_steps = 16,
		air = {32, 18, 16}, march_steps = 12, mirror = 32, mirror_samples = 32,
		shadow_size = 1024, cascades = 5, first_radius = 28, shadow_updates = 1, shadow_search = 3, shadow_filter = 4,
		cloud_share = 2, cloud_steps = 28, cloud_near = 0, light_width = 64, light_slices = 16,
		probes = 24, probe_rays = 24,
		fog = {64, 36, 40}, drops = 4000,
	},
	.Medium = {
		transmittance = {256, 64}, multiple = 32, irradiance = {64, 16}, sky_view = {192, 108}, sky_steps = 24,
		air = {48, 27, 24}, march_steps = 16, mirror = 48, mirror_samples = 48,
		shadow_size = 1536, cascades = 5, first_radius = 20, shadow_updates = 1, shadow_search = 5, shadow_filter = 6, contact_steps = 8,
		cloud_share = 2, cloud_steps = 40, cloud_near = 1, light_width = 96, light_slices = 24,
		probes = 32, probe_rays = 32,
		fog = {96, 54, 48}, drops = 9000,
	},
	.High = {
		transmittance = {256, 64}, multiple = 32, irradiance = {64, 16}, sky_view = {256, 144}, sky_steps = 32,
		air = {64, 36, 32}, shafts = true, march_steps = 24, mirror = 64, mirror_samples = 96,
		shadow_size = 2048, cascades = 6, first_radius = 14, shadow_updates = 2, shadow_search = 6, shadow_filter = 8, contact_steps = 12,
		cloud_share = 1, cloud_steps = 64, cloud_near = 2, light_width = 128, light_slices = 32,
		probes = 32, probe_rays = 48,
		fog = {128, 72, 64}, drops = 18000,
	},
	.Ultra = {
		transmittance = {256, 64}, multiple = 48, irradiance = {96, 24}, sky_view = {320, 180}, sky_steps = 40,
		air = {96, 54, 48}, shafts = true, march_steps = 32, mirror = 96, mirror_samples = 128,
		shadow_size = 2048, cascades = 7, first_radius = 10, shadow_updates = 3, shadow_search = 10, shadow_filter = 14, contact_steps = 16,
		cloud_share = 1, cloud_steps = 64, cloud_near = 3, light_width = 160, light_slices = 40,
		probes = 48, probe_rays = 64,
		fog = {160, 90, 80}, drops = 32000,
	},
	.Cinematic = {
		transmittance = {512, 128}, multiple = 64, irradiance = {128, 32}, sky_view = {512, 288}, sky_steps = 64,
		air = {160, 90, 64}, shafts = true, march_steps = 64, mirror = 128, mirror_samples = 256,
		shadow_size = 4096, cascades = 7, first_radius = 12, shadow_updates = 7, shadow_search = 24, shadow_filter = 32, contact_steps = 32,
		cloud_share = 1, cloud_steps = 128, cloud_near = 5, light_width = 256, light_slices = 64,
		probes = 64, probe_rays = 128,
		fog = {240, 135, 128}, drops = 64000,
	},
}

// Shares of a 60 FPS frame on an M1 Pro with High; the overlay marks what goes over.
@(private)
set_budgets :: proc() {
	profile.set_budget("scene", 5)
	profile.set_budget("terrain tiles", 1)
	profile.set_budget("atmosphere tables", 5)
	profile.set_budget("sky view", 0.3)
	profile.set_budget("sky light", 0.3)
	profile.set_budget("shadow maps", 3)
	profile.set_budget("air", 2.5) // 0.3 by itself, but it shares the GPU with the vertices of the scene
	profile.set_budget("sun shadows", 2)
	profile.set_budget("lighting", 1.2)
	profile.set_budget("weather map", 0.2)
	profile.set_budget("cloud light", 0.5)
	profile.set_budget("clouds", 1.5)
	profile.set_budget("cloud history", 0.4)
	profile.set_budget("fog", 0.8)
	profile.set_budget("fog sum", 0.2)
	profile.set_budget("rain and snow", 0.4)
	profile.set_budget("lightning", 0.2)
	profile.set_budget("relief", 1)
	profile.set_budget("indirect light", 1)
	profile.set_budget("exposure", 0.2)
	profile.set_budget("glare", 0.5)
	profile.set_budget("post", 1.5)
	profile.set_budget("upscale", 3.5)
	profile.set_budget("resolve", 2)
}
