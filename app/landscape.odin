package main

import "../engine/landscape"
import "../engine/render"
import "core:fmt"
import "core:time"

with_landscape :: proc(o: Options) -> bool { return o.landscape > 0 || o.landscape_file != "" }

// In metres. That of a file is known only once it is read; until then the usual width finds a place for it.
landscape_width :: proc(o: Options) -> f64 { return o.landscape_size > 0 ? o.landscape_size * 1000 : 8000 }

make_landscape :: proc(o: Options, maps: ^render.Maps) -> (shown: ^render.Shown_Landscape, problem: string) {
	size := landscape_width(o)
	start := time.tick_now()
	center, level := find_plain(size)
	l: ^landscape.Landscape
	if o.landscape_file != "" {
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
	shown, problem = render.show_landscape(maps, l, center)
	fmt.printfln("landscape: %.1f km wide, %d x %d heights, ready in %.1f s", f64(l.size) * l.spacing / 1000, l.size, l.size, time.duration_seconds(time.tick_since(start)))
	return
}
