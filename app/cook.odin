package main

import "../engine/material"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// Makes every shader that any material can ask for, so that a program that is given away finds all of them in its cache
// and needs no compiler. Says what there is, how many shaders each graph takes, and removes what nothing uses any more.
cook_materials :: proc(folder: string, sweep: bool) -> bool {
	start := time.tick_now()
	c: material.Compiler
	if problem := material.start_compiler(&c, "shaders", "build/materials", max(2, os.get_processor_core_count() / 2)); problem != "" {
		fmt.eprintln(problem)
		return false
	}
	defer material.stop_compiler(&c)
	set: material.Set
	defer material.destroy_set(&set)
	if problem := material.open_set(&set, folder); problem != "" {
		fmt.eprintln(problem)
		return false
	}
	fine := true
	wanted: map[material.Key]string
	defer delete(wanted)
	fmt.printfln("%-20s %8s %6s %6s %6s %6s", "material", "shaders", "new", "reads", "work*", "far*")
	for name in all_materials(folder) {
		number, problem := material.need_material(&set, name)
		if problem != "" {
			fmt.eprintln(problem)
			fine = false
			continue
		}
		g := set.materials[material.master_of(&set, number)].graph
		// The quality that the renderer has; a graph with a Quality_Switch needs a cook for each other one.
		m, problems := material.compile_graph(g, set.shared[:], material.all_switches(&set, number))
		defer material.destroy_compiled(&m)
		for p in problems do fmt.eprintfln("%s: %s: %s", name, p.node >= 0 ? g.nodes[p.node].name : "graph", p.text)
		if len(problems) > 0 {
			fine = false
			continue
		}
		all, new_ := 0, 0
		for level in material.Level do for pass in material.Pass do if pass != .Preview && material.needs_shader(&m, pass) {
			text, first := material.shader_text(&m, level, pass)
			defer delete(text)
			key := material.submit(&c, text, first_line = first)
			all += 1
			if key not_in wanted {
				wanted[key] = name
				new_ += 1
			}
		}
		fmt.printfln("%-20s %8d %6d %6d %6d %6d", name, all, new_, m.code[.Near].reads, m.code[.Near].work, m.code[.Far].work)
	}
	for done := 0; done < len(wanted); {
		job, ok := material.take(&c)
		if !ok {
			time.sleep(2 * time.Millisecond)
			continue
		}
		done += 1
		if job.state != .Done {
			fmt.eprintfln("%s: %s", wanted[job.key], job.log)
			fine = false
		}
		material.destroy_job(job)
	}
	fmt.printfln("* a guess in additions, not a measurement")
	bytes: i64
	old := 0
	files, _ := os.read_all_directory_by_path("build/materials", context.temp_allocator)
	used := make(map[string]bool, context.temp_allocator)
	for key in wanted do used[fmt.tprintf("%032x.metal", u128(key))] = true
	for f in files do if strings.has_suffix(f.name, ".metal") {
		if used[f.name] do bytes += f.size
		else {
			old += 1
			// Previews of the editor are made again when they are needed.
			if sweep do os.remove(fmt.tprintf("build/materials/%s", f.name))
		}
	}
	fmt.printfln("%d shaders, %.1f MB; %d compiled and %d found in %.1f s; %d others in the cache%s", len(wanted), f64(bytes) / 1e6, c.compiled, c.hits, time.duration_seconds(time.tick_since(start)), old, sweep ? ", removed" : "")
	return fine
}
