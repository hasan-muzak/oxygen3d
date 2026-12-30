package main

import "../engine/landscape"
import "../engine/render"
import "core:fmt"
import "core:time"

// In metres.
landscape_width :: proc(o: Options) -> f64 { return o.landscape_size > 0 ? o.landscape_size * 1000 : 8000 }

make_landscape :: proc(o: Options, maps: ^render.Maps) -> (l: ^landscape.Landscape, shown: ^render.Shown_Landscape, problem: string) {
	size := landscape_width(o)
	samples := o.landscape_samples > 0 ? o.landscape_samples : 1024
	if samples % 2 != 0 || samples < 64 || samples > 8192 do return nil, nil, "--landscape-samples must be an even number from 64 to 8192"
	start := time.tick_now()
	center, level := find_plain(size)
	l = landscape.make_landscape(samples, size / f64(samples))
	recipe := landscape.DEFAULT_RECIPE
	recipe.seed = u32(o.landscape)
	recipe.low += f32(level)
	recipe.width = min(recipe.width, size * 0.65)
	landscape.generate(l, recipe)
	shown, problem = render.show_landscape(maps, l, landscape.DEFAULT_CLIMATE, center)
	fmt.printfln("landscape %d: %.1f km wide, %d x %d heights, made in %.1f s", o.landscape, size / 1000, samples, samples, time.duration_seconds(time.tick_since(start)))
	return
}
