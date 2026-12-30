package render

import "../profile"
import "core:encoding/json"
import "core:fmt"
import "core:os"

// How much work goes into light, air and shadows. The formulas are the same at
// every level; only sizes, sample counts and how often things are renewed differ.
Quality :: enum {
	Low,
	Medium,
	High,
	Ultra,
	Cinematic,
	Custom, // Settings.custom says what
}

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
	color_table:     int,    // colours along each side of the table for grading: 16, 32 or 64
	defocus_rings:   int,    // of samples in a blurred point
	blur_samples:    int,    // along the way of what moves
	occlusion_planes: int,   // of near occlusion, through each pixel
	occlusion_steps: int,    // on both sides of each
	texture_detail:  f64,    // 0: textures as fine as the pixels inside, 1: as fine as those of the output, more: sharper still
	mirror_steps:    int,    // of a ray that is reflected through the picture; 0 for only the maps and the sky
}

@(private)
QUALITY := #partial [Quality]Quality_Settings {
	.Low = {
		transmittance = {128, 32}, multiple = 32, irradiance = {64, 16}, sky_view = {128, 80}, sky_steps = 16,
		air = {32, 18, 16}, march_steps = 12, mirror = 32, mirror_samples = 32,
		shadow_size = 1024, cascades = 5, first_radius = 28, shadow_updates = 1, shadow_search = 3, shadow_filter = 4,
		cloud_share = 2, cloud_steps = 28, cloud_near = 0, light_width = 64, light_slices = 16,
		probes = 24, probe_rays = 24,
		fog = {64, 36, 40}, drops = 4000,
		color_table = 32, defocus_rings = 3, blur_samples = 7,
		occlusion_planes = 1, occlusion_steps = 3, mirror_steps = 24, texture_detail = 0,
	},
	.Medium = {
		transmittance = {256, 64}, multiple = 32, irradiance = {64, 16}, sky_view = {192, 108}, sky_steps = 24,
		air = {48, 27, 24}, march_steps = 16, mirror = 48, mirror_samples = 48,
		shadow_size = 1536, cascades = 5, first_radius = 20, shadow_updates = 1, shadow_search = 5, shadow_filter = 6, contact_steps = 8,
		cloud_share = 2, cloud_steps = 40, cloud_near = 1, light_width = 96, light_slices = 24,
		probes = 32, probe_rays = 32,
		fog = {96, 54, 48}, drops = 9000,
		color_table = 32, defocus_rings = 4, blur_samples = 9,
		occlusion_planes = 1, occlusion_steps = 4, mirror_steps = 32, texture_detail = 0.5,
	},
	.High = {
		transmittance = {256, 64}, multiple = 32, irradiance = {64, 16}, sky_view = {256, 144}, sky_steps = 32,
		air = {64, 36, 32}, shafts = true, march_steps = 24, mirror = 64, mirror_samples = 96,
		shadow_size = 2048, cascades = 6, first_radius = 14, shadow_updates = 2, shadow_search = 6, shadow_filter = 8, contact_steps = 12,
		cloud_share = 1, cloud_steps = 64, cloud_near = 2, light_width = 128, light_slices = 32,
		probes = 32, probe_rays = 48,
		fog = {128, 72, 64}, drops = 18000,
		color_table = 32, defocus_rings = 5, blur_samples = 13,
		occlusion_planes = 2, occlusion_steps = 4, mirror_steps = 48, texture_detail = 0.5,
	},
	.Ultra = {
		transmittance = {256, 64}, multiple = 48, irradiance = {96, 24}, sky_view = {320, 180}, sky_steps = 40,
		air = {96, 54, 48}, shafts = true, march_steps = 32, mirror = 96, mirror_samples = 128,
		shadow_size = 2048, cascades = 7, first_radius = 10, shadow_updates = 3, shadow_search = 10, shadow_filter = 14, contact_steps = 16,
		cloud_share = 1, cloud_steps = 64, cloud_near = 3, light_width = 160, light_slices = 40,
		probes = 48, probe_rays = 64,
		fog = {160, 90, 80}, drops = 32000,
		color_table = 64, defocus_rings = 6, blur_samples = 17,
		occlusion_planes = 3, occlusion_steps = 5, mirror_steps = 64, texture_detail = 1,
	},
	.Cinematic = {
		transmittance = {512, 128}, multiple = 64, irradiance = {128, 32}, sky_view = {512, 288}, sky_steps = 64,
		air = {160, 90, 64}, shafts = true, march_steps = 64, mirror = 128, mirror_samples = 256,
		shadow_size = 4096, cascades = 7, first_radius = 12, shadow_updates = 7, shadow_search = 24, shadow_filter = 32, contact_steps = 32,
		cloud_share = 1, cloud_steps = 128, cloud_near = 5, light_width = 256, light_slices = 64,
		probes = 64, probe_rays = 128,
		fog = {240, 135, 128}, drops = 64000,
		color_table = 64, defocus_rings = 8, blur_samples = 31,
		occlusion_planes = 6, occlusion_steps = 8, mirror_steps = 128, texture_detail = 1.8,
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
	profile.set_budget("lightning", 0.2)
	profile.set_budget("relief", 1)
	profile.set_budget("indirect light", 1)
	profile.set_budget("exposure", 0.2)
	profile.set_budget("glare", 0.5)
	profile.set_budget("post", 1.5)
	profile.set_budget("upscale", 3.5)
	profile.set_budget("resolve", 2)
}

// What a preset stands for, or the custom values.
quality_settings :: proc(s: Settings) -> Quality_Settings {
	return s.quality == .Custom ? s.custom : QUALITY[s.quality]
}

// Brings every number into the range that works. Returns what it changed, in the temporary allocator.
validate_quality :: proc(q: ^Quality_Settings) -> (changed: []string) {
	out := make([dynamic]string, context.temp_allocator)
	fix :: proc(out: ^[dynamic]string, name: string, v: ^int, low, high: int, step := 1) {
		old := v^
		v^ = clamp((v^ + step / 2) / step * step, low, high)
		if v^ != old do append(out, fmt.tprintf("%s: %d has to be from %d to %d in steps of %d", name, old, low, high, step))
	}
	fix(&out, "transmittance.x", &q.transmittance.x, 64, 1024, 8)
	fix(&out, "transmittance.y", &q.transmittance.y, 16, 256, 8)
	fix(&out, "multiple", &q.multiple, 16, 128, 8)
	fix(&out, "irradiance.x", &q.irradiance.x, 32, 256, 8)
	fix(&out, "irradiance.y", &q.irradiance.y, 8, 64, 8)
	fix(&out, "sky_view.x", &q.sky_view.x, 64, 1024, 4)
	fix(&out, "sky_view.y", &q.sky_view.y, 32, 576, 4)
	fix(&out, "sky_steps", &q.sky_steps, 8, 128)
	fix(&out, "air.x", &q.air.x, 16, 320)
	fix(&out, "air.y", &q.air.y, 9, 180)
	fix(&out, "air.z", &q.air.z, 8, 128)
	fix(&out, "march_steps", &q.march_steps, 6, 128)
	fix(&out, "mirror", &q.mirror, 16, 256, 8)
	fix(&out, "mirror_samples", &q.mirror_samples, 8, 512)
	fix(&out, "shadow_size", &q.shadow_size, 512, 8192, 256)
	fix(&out, "cascades", &q.cascades, 2, 8)
	fix(&out, "shadow_updates", &q.shadow_updates, 1, 8)
	fix(&out, "shadow_search", &q.shadow_search, 1, 32)
	fix(&out, "shadow_filter", &q.shadow_filter, 1, 64)
	fix(&out, "contact_steps", &q.contact_steps, 0, 64)
	fix(&out, "cloud_share", &q.cloud_share, 1, 2)
	fix(&out, "cloud_steps", &q.cloud_steps, 12, 256)
	fix(&out, "cloud_near", &q.cloud_near, 0, 8)
	fix(&out, "light_width", &q.light_width, 32, 256, 32)
	fix(&out, "light_slices", &q.light_slices, 8, 64, 8)
	fix(&out, "probes", &q.probes, 16, 64, 8)
	fix(&out, "probe_rays", &q.probe_rays, 8, 256)
	fix(&out, "fog.x", &q.fog.x, 32, 320, 4)
	fix(&out, "fog.y", &q.fog.y, 18, 180)
	fix(&out, "fog.z", &q.fog.z, 16, 128, 4)
	fix(&out, "drops", &q.drops, 0, 200_000)
	fix(&out, "color_table", &q.color_table, 16, 64, 16)
	fix(&out, "defocus_rings", &q.defocus_rings, 2, 10)
	fix(&out, "blur_samples", &q.blur_samples, 3, 63)
	fix(&out, "occlusion_planes", &q.occlusion_planes, 1, 16)
	fix(&out, "occlusion_steps", &q.occlusion_steps, 1, 16)
	fix(&out, "mirror_steps", &q.mirror_steps, 0, 256)
	if !(q.first_radius >= 4 && q.first_radius <= 200) {
		append(&out, fmt.tprintf("first_radius: %v has to be from 4 to 200", q.first_radius))
		q.first_radius = clamp(q.first_radius, 4, 200)
	}
	if !(q.texture_detail >= 0 && q.texture_detail <= 2) {
		append(&out, fmt.tprintf("texture_detail: %v has to be from 0 to 2", q.texture_detail))
		q.texture_detail = clamp(q.texture_detail, 0, 2)
	}
	return out[:]
}

// Reads a file over `q`; what the file leaves out keeps its value. `problem` is empty on success and lives in
// the temporary allocator.
load_quality :: proc(path: string, q: ^Quality_Settings) -> (problem: string) {
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return fmt.tprintf("cannot read %s (%v)", path, err)
	read := q^
	if wrong := json.unmarshal(text, &read, allocator = context.temp_allocator); wrong != nil do return fmt.tprintf("%s: %v", path, wrong)
	if changed := validate_quality(&read); len(changed) > 0 do return fmt.tprintf("%s: %s", path, changed[0])
	q^ = read
	return ""
}

save_quality :: proc(path: string, q: Quality_Settings) -> (problem: string) {
	text, wrong := json.marshal(q, {pretty = true}, context.temp_allocator)
	if wrong != nil do return fmt.tprintf("cannot write %s (%v)", path, wrong)
	if err := os.write_entire_file(path, text); err != nil do return fmt.tprintf("cannot write %s (%v)", path, err)
	return ""
}
