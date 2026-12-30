package main

import "../engine/landscape"
import "../engine/render"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

with_landscape :: proc(o: Options) -> bool { return o.landscape > 0 || o.landscape_file != "" }

// In metres. It decides which plain of the planet the landscape lies on, so a file has to say it before it is read.
landscape_width :: proc(o: Options) -> f64 {
	if o.landscape_file != "" do if width := landscape.width_in_file(o.landscape_file); width > 0 do return width
	return o.landscape_size > 0 ? o.landscape_size * 1000 : 8000
}

make_landscape :: proc(o: Options, maps: ^render.Maps) -> (shown: ^render.Shown_Landscape, problem: string) {
	size := landscape_width(o)
	start := time.tick_now()
	center, level := find_plain(size)
	l: ^landscape.Landscape
	source: ^landscape.Source
	if strings.has_suffix(o.landscape_file, ".store") {
		if source, problem = landscape.open_source(o.landscape_file); problem != "" do return
		l = source.coarse
	} else if o.landscape_file != "" {
		if l, problem = landscape.load(o.landscape_file); problem != "" do return
	} else {
		samples := o.landscape_samples > 0 ? o.landscape_samples : 1024
		if samples % 2 != 0 || samples < 64 || samples > 8192 do return nil, "--landscape-samples must be an even number from 64 to 8192"
		l = landscape.make_landscape(samples, size / f64(samples))
		recipe := landscape.DEFAULT_RECIPE
		recipe.seed = u32(o.landscape)
		recipe.low += f32(level)
		recipe.width = min(recipe.width, size * 0.65)
		landscape.generate(l, recipe)
	}
	if source == nil && o.landscape_levels > 0 {
		if o.landscape_levels > render.WINDOW_LEVELS do return nil, fmt.tprintf("--landscape-levels must be from 0 to %d", render.WINDOW_LEVELS)
		source = new(landscape.Source)
		source^ = {coarse = l, levels = o.landscape_levels, seed = u32(max(o.landscape, 1))}
	}
	shown, problem = render.show_landscape(maps, l, center, source = source)
	if problem != "" do return
	if source != nil && source.file == nil do source.signs = &shown.signs
	fmt.printfln("landscape: %.1f km wide, %d x %d heights in memory, ready in %.1f s", f64(l.size) * l.spacing / 1000, l.size, l.size, time.duration_seconds(time.tick_since(start)))
	if source != nil do fmt.printfln("landscape: samples down to %.2f m around the eye; all of them would take %.1f GB", landscape.level_spacing(source, source.levels), f64(landscape.level_size(source, source.levels)) * f64(landscape.level_size(source, source.levels)) * 8 / 1e9)
	if o.landscape_store != "" {
		if source == nil do return shown, "--landscape-store needs --landscape-levels"
		bytes := landscape.store_bytes(l.size, source.levels)
		fmt.printfln("landscape: writing %.2f GB to %s", f64(bytes) / 1e9, o.landscape_store)
		start = time.tick_now()
		if problem = landscape.store(source, o.landscape_store); problem != "" do return
		fmt.printfln("landscape: written in %.1f s", time.duration_seconds(time.tick_since(start)))
		os.exit(0)
	}
	return
}
