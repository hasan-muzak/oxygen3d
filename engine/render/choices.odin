package render

import "core:encoding/json"
import "core:fmt"
import "core:os"

// What a player chose about quality and speed, apart from the look of the picture (Picture_File) and the world. Kept in a
// file from one start of the program to the next.
Choices :: struct {
	anti_aliasing: Anti_Aliasing,
	upscaler:      string, // one that does not work here gives way to our own filter
	render_scale:  f32,
	frame_budget:  f64,
	lowest_scale:  f32,
	quality:       Quality,
	custom:        Quality_Settings,
	smaa:          Smaa_Look,
	reflections:   Reflections_Look,
	white:         f64, // kelvin
}

choices_of :: proc(r: ^Renderer) -> Choices {
	s := &r.settings
	return {
		s.anti_aliasing, s.upscaler, s.render_scale, s.frame_budget, s.lowest_scale, s.quality, s.custom,
		r.smaa, r.reflections.look, r.env.exposure.white,
	}
}

// Before a renderer starts. What only it can hold follows with `apply_choices`.
choose_settings :: proc(s: ^Settings, c: Choices) {
	s.anti_aliasing, s.upscaler, s.render_scale = c.anti_aliasing, c.upscaler, c.render_scale
	s.frame_budget, s.lowest_scale = c.frame_budget, c.lowest_scale
	s.quality, s.custom = c.quality, c.custom
}

apply_choices :: proc(r: ^Renderer, c: Choices) {
	r.smaa, r.reflections.look, r.env.exposure.white = c.smaa, c.reflections, c.white
}

// Reads a file over `out`, which only changes when all of it is fine. `problem` is empty on success and lives in the
// temporary allocator, as does the name of the upscaler.
load_choices :: proc(path: string, out: ^Choices) -> (problem: string) {
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return fmt.tprintf("cannot read %s (%v)", path, err)
	read := out^
	if wrong := json.unmarshal(text, &read, allocator = context.temp_allocator); wrong != nil do return fmt.tprintf("%s: %v", path, wrong)
	// An enum is a number to the file reader, and a file can hold any number.
	if read.anti_aliasing < min(Anti_Aliasing) || read.anti_aliasing > max(Anti_Aliasing) do return fmt.tprintf("%s: \"anti_aliasing\" is unknown", path)
	if read.quality < min(Quality) || read.quality > max(Quality) do return fmt.tprintf("%s: \"quality\" is unknown", path)
	if read.smaa.quality < min(Smaa_Quality) || read.smaa.quality > max(Smaa_Quality) do return fmt.tprintf("%s: the quality of \"smaa\" is unknown", path)
	read.render_scale = clamp(read.render_scale, 0.25, 1)
	read.frame_budget = clamp(read.frame_budget, 0, 1000)
	read.lowest_scale = clamp(read.lowest_scale, 0, 1)
	read.white = clamp(read.white, 2000, 12_000)
	k := &read.reflections
	k.mirror_scale, k.mirror_every, k.mirror_least = clamp(k.mirror_scale, 0.1, 1), clamp(k.mirror_every, 1, 8), clamp(k.mirror_least, 0, 1)
	size := 32
	for size < min(k.probe_size, 512) do size *= 2
	k.probe_size, k.probe_memory = size, clamp(k.probe_memory, 1, 64)
	if changed := validate_quality(&read.custom); len(changed) > 0 do return fmt.tprintf("%s: %s", path, changed[0])
	out^ = read
	return ""
}

save_choices :: proc(path: string, c: Choices) -> (problem: string) {
	text, wrong := json.marshal(c, {pretty = true, use_enum_names = true}, context.temp_allocator)
	if wrong != nil do return fmt.tprintf("cannot write %s (%v)", path, wrong)
	if err := os.write_entire_file(path, text); err != nil do return fmt.tprintf("cannot write %s (%v)", path, err)
	return ""
}
