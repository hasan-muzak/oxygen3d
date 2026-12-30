package tests

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "../engine/material"

@(private = "file")
parse :: proc(t: ^testing.T, l: ^material.Library, text: string) -> ^material.Graph {
	g, problem := material.parse_graph(l, text, "test")
	testing.expect_value(t, problem, "")
	return g
}

@(private = "file")
code_of :: proc(t: ^testing.T, text: string, level := material.Level.Near) -> string {
	l: material.Library
	defer material.destroy_library(&l)
	g := parse(t, &l, text)
	defer material.destroy_graph(g)
	c, problems := material.compile_graph(g)
	defer material.destroy_compiled(&c)
	for p in problems do testing.expectf(t, false, "%s", p.text)
	return strings.clone(c.code[level].surface, context.temp_allocator)
}

@(private = "file")
problem_of :: proc(t: ^testing.T, text: string) -> string {
	l: material.Library
	defer material.destroy_library(&l)
	g, problem := material.parse_graph(&l, text, "test")
	if problem != "" do return problem
	defer material.destroy_graph(g)
	c, problems := material.compile_graph(g)
	defer material.destroy_compiled(&c)
	return len(problems) > 0 ? problems[0].text : ""
}

SIMPLE :: `{version: 1, nodes: [
	{name: "tint", kind: "Color_Parameter", at: [0, 0], in: {Value: [0.2, 0.4, 0.6]}},
	{name: "own", kind: "Random", at: [0, 100]},
	{name: "mul", kind: "Multiply", at: [200, 0], in: {A: "tint.Out", B: "own.Out"}},
	{name: "out", kind: "Output", at: [400, 0], in: {Base_Color: "mul.Out", Roughness: 0.25}},
]}`

@(test)
graphs_survive_being_written :: proc(t: ^testing.T) {
	l: material.Library
	defer material.destroy_library(&l)
	g := parse(t, &l, SIMPLE)
	defer material.destroy_graph(g)
	once := material.write_graph(g, context.temp_allocator)
	h := parse(t, &l, once)
	defer material.destroy_graph(h)
	testing.expect_value(t, material.write_graph(h, context.temp_allocator), once)
	testing.expect_value(t, len(h.nodes), 4)
}

@(test)
only_what_counts_reaches_the_code :: proc(t: ^testing.T) {
	first := code_of(t, SIMPLE)
	// Other names, places and order, and a node that leads nowhere.
	second := code_of(t, `{version: 1, nodes: [
		{name: "lost", kind: "Noise", at: [9, 9]},
		{name: "end", kind: "Output", at: [7, 7], in: {Base_Color: "times.Out", Roughness: 0.25}},
		{name: "times", kind: "Multiply", at: [1, 1], in: {A: "tint.Out", B: "r.Out"}},
		{name: "r", kind: "Random", at: [3, 100]},
		{name: "tint", kind: "Color_Parameter", at: [5, 0], in: {Value: [0.9, 0.1, 0.1]}},
	]}`)
	testing.expect_value(t, second, first)
	testing.expect(t, !strings.contains(second, "noise"))
}

@(test)
constants_are_worked_out_beforehand :: proc(t: ^testing.T) {
	code := code_of(t, `{version: 1, nodes: [
		{name: "a", kind: "Add", at: [0, 0], in: {A: 0.25, B: 0.5}},
		{name: "b", kind: "Multiply", at: [0, 0], in: {A: "a.Out", B: 0.5}},
		{name: "r", kind: "Random", at: [0, 0]},
		{name: "none", kind: "Multiply", at: [0, 0], in: {A: "r.Out", B: 0}},
		{name: "same", kind: "Add", at: [0, 0], in: {A: "r.Out", B: "none.Out"}},
		{name: "out", kind: "Output", at: [0, 0], in: {Roughness: "b.Out", Metallic: "none.Out", Occlusion: "same.Out"}},
	]}`)
	testing.expectf(t, strings.contains(code, "o.roughness = 0.375;"), "%s", code)
	testing.expectf(t, !strings.contains(code, "o.metallic"), "%s", code)
	testing.expectf(t, strings.contains(code, "o.occlusion = m.random;"), "%s", code)
}

@(test)
the_same_is_worked_out_once :: proc(t: ^testing.T) {
	code := code_of(t, `{version: 1, nodes: [
		{name: "a", kind: "Noise", at: [0, 0], in: {Scale: 3}},
		{name: "b", kind: "Noise", at: [0, 0], in: {Scale: 3}},
		{name: "out", kind: "Output", at: [0, 0], in: {Roughness: "a.Out", Occlusion: "b.Out"}},
	]}`)
	testing.expectf(t, strings.count(code, "noise(") == 1, "%s", code)
}

// Two colours in pins that take any type are colours, also after they were written to a file.
@(test)
numbers_keep_their_count :: proc(t: ^testing.T) {
	TEXT :: `{version: 1, nodes: [
		{name: "r", kind: "Random", at: [0, 0]},
		{name: "mix", kind: "Lerp", at: [0, 0], in: {A: [0.1, 0.2, 0.3], B: [0.4, 0.5, 0.6], Share: "r.Out"}},
		{name: "out", kind: "Output", at: [0, 0], in: {Base_Color: "mix.Out"}},
	]}`
	code := code_of(t, TEXT)
	testing.expectf(t, strings.contains(code, "float3(0.1, 0.2, 0.3)") && strings.contains(code, "float3(0.4, 0.5, 0.6)"), "%s", code)
	l: material.Library
	defer material.destroy_library(&l)
	g := parse(t, &l, TEXT)
	defer material.destroy_graph(g)
	testing.expect_value(t, code_of(t, material.write_graph(g, context.temp_allocator)), code)
}

@(test)
mistakes_in_graphs_are_told :: proc(t: ^testing.T) {
	circle := problem_of(t, `{version: 1, nodes: [
		{name: "a", kind: "Add", at: [0, 0], in: {A: "b.Out"}},
		{name: "b", kind: "Add", at: [0, 0], in: {A: "a.Out"}},
		{name: "out", kind: "Output", at: [0, 0], in: {Roughness: 1}},
	]}`)
	testing.expectf(t, strings.contains(circle, "circle"), "circle: \"%s\"", circle)
	wrong := problem_of(t, `{version: 1, nodes: [
		{name: "a", kind: "Hexagon_Look", at: [0, 0]},
		{name: "out", kind: "Output", at: [0, 0], in: {Roughness: "a.Look"}},
	]}`)
	testing.expect(t, wrong != "", "a look is no roughness")
	refused := []string{
		`{version: 1, nodes: [{name: "a", kind: "Nonsense", at: [0, 0]}]}`,
		`{version: 1, nodes: [{name: "out", kind: "Output", at: [0, 0], in: {Roughness: "gone.Out"}}]}`,
		`{version: 1, nodes: [{name: "out", kind: "Output", at: [0, 0], in: {Rufness: 1}}]}`,
		`{version: 99, nodes: []}`,
		`{version: 1, nodes: []}`,
	}
	for text in refused do testing.expectf(t, problem_of(t, text) != "", "accepted: %s", text)
	l: material.Library
	defer material.destroy_library(&l)
	g := parse(t, &l, SIMPLE)
	defer material.destroy_graph(g)
	mul, own := material.find_node(g, "mul"), material.add_node(g, "Add")
	testing.expect_value(t, material.connect(g, mul, 0, own, 0), "")
	testing.expect(t, material.connect(g, own, 0, mul, 0) != "", "closed a circle")
}

// Feeds every input of a node with something that is not constant, and adds up what comes out.
@(private = "file")
feed :: proc(g: ^material.Graph, type: material.Type) -> (node, output: int) {
	switch type {
	case .None, .Number, .Bool: return material.add_node(g, "Random"), 0
	case .Vec2:    return material.add_node(g, "UV"), 0
	case .Vec3:    return material.add_node(g, "Body_Color"), 0
	case .Vec4:    return material.add_node(g, "Own"), 0
	case .Bump, .Detail:
		node = material.add_node(g, "Bump_From_Height")
		material.connect(g, material.add_node(g, "Random"), 0, node, 0)
		return node, 0
	case .Look:    return material.add_node(g, "Hexagon_Look"), 0
	case .Surface:
		node = material.add_node(g, "Surface")
		material.connect(g, material.add_node(g, "Body_Color"), 0, node, 0)
		return node, 0
	}
	return
}

@(test)
every_node_compiles :: proc(t: ^testing.T) {
	c: material.Compiler
	folder := "build/materials_test"
	os.remove_all(folder)
	testing.expect_value(t, material.start_compiler(&c, "shaders", folder, 4), "")
	defer material.stop_compiler(&c)
	l: material.Library
	defer material.destroy_library(&l)
	Sent :: struct {
		key:     material.Key,
		name:    string,
		first:   int,
		graph:   ^material.Graph,
		origins: []material.Origin,
	}
	sent := make([dynamic]Sent, context.temp_allocator)
	graphs: map[string]^material.Graph
	sums: map[string]int
	defer {
		for _, g in graphs do material.destroy_graph(g)
		delete(graphs)
		delete(sums)
	}
	for &d in material.DEFS {
		if d.kind == "Output" || d.kind == "Comment" || strings.has_prefix(d.kind, "Function") || d.kind == "Shared_Parameter" do continue
		g := graphs[d.group]
		if g == nil {
			g = material.make_graph(d.group)
			graphs[d.group] = g
			material.add_node(g, "Output")
			sums[d.group] = -1
		}
		n := material.add_node(g, d.kind)
		for p, i in material.pins_of(&g.nodes[n]) {
			if p.source != .None do continue
			from, output := feed(g, p.type)
			problem := material.connect(g, from, output, n, i)
			testing.expectf(t, problem == "", "%s.%s: %s", d.kind, p.name, problem)
		}
		for p, i in material.outputs_of(&g.nodes[n]) {
			from, pin := n, i
			#partial switch p.type {
			case .Look:
				from, pin = material.add_node(g, "Pictures"), 0
				testing.expect_value(t, material.connect(g, n, i, from, 0), "")
			case .Surface:
				from, pin = material.add_node(g, "Split_Surface"), 0
				testing.expect_value(t, material.connect(g, n, i, from, 0), "")
			case .Bump:
				from, pin = material.add_node(g, "Normal_From_Bump"), 0
				testing.expect_value(t, material.connect(g, n, i, from, 0), "")
			}
			length := material.add_node(g, "Length")
			problem := material.connect(g, from, pin, length, 0)
			testing.expectf(t, problem == "", "%s.%s: %s", d.kind, p.name, problem)
			sum := material.add_node(g, "Add")
			material.connect(g, length, 0, sum, 0)
			if sums[d.group] >= 0 do material.connect(g, sums[d.group], 0, sum, 1)
			sums[d.group] = sum
		}
	}
	for group, g in graphs {
		for &n, i in g.nodes do for s in n.def.settings do switch s.name {
		case "Folder": material.set_setting(g, i, s.name, "assets/ground/rock")
		case "File":   material.set_setting(g, i, s.name, fmt.tprintf("%s.png", n.def.kind))
		case "Parts":  material.set_setting(g, i, s.name, "x")
		}
		problem := material.connect(g, sums[group], 0, 0, 2)
		testing.expectf(t, problem == "", "%s: %s", group, problem)
		m, problems := material.compile_graph(g)
		for p in problems do testing.expectf(t, false, "%s: %s: %s", group, p.node >= 0 ? g.nodes[p.node].def.kind : "", p.text)
		if len(problems) > 0 do continue
		for level in material.Level {
			text, first := material.shader_text(&m, level, .Solid)
			origins := make([]material.Origin, len(m.code[level].origins), context.temp_allocator)
			copy(origins, m.code[level].origins)
			append(&sent, Sent{material.submit(&c, text, first_line = first), fmt.tprintf("%s %v", group, level), first, g, origins})
			delete(text)
		}
		material.destroy_compiled(&m)
	}
	done := 0
	start := time.tick_now()
	for done < len(sent) && time.duration_seconds(time.tick_since(start)) < 60 {
		job, ok := material.take(&c)
		if !ok {
			time.sleep(5 * time.Millisecond)
			continue
		}
		for s in sent do if s.key == job.key {
			done += 1
			if job.state == .Done do continue
			node := material.node_of_complaint(job.log, s.first, s.origins)
			testing.expectf(t, false, "%s, node %s: %s", s.name, node >= 0 ? s.graph.nodes[node].def.kind : "?", job.log)
		}
		material.destroy_job(job)
	}
	testing.expect_value(t, done, len(sent))
}

@(test)
fuzz_never_gives_more_than_it_gets :: proc(t: ^testing.T) {
	// The same formulas as in shaders/material_models.slang, summed over all directions.
	share :: proc(roughness, nv: f64) -> f64 {
		r, x := max(roughness, 0.15), max(nv, 0.03)
		return math.exp(1.3098 - 9.8998 * x - 3.9206 * r + 19.1821 * x * r + 0.2856 * x * x + 2.1049 * r * r - 0.3138 * x * x * r - 10.8756 * x * r * r)
	}
	N :: 96
	for ri in 0 ..= 8 do for vi in 0 ..= 9 {
		r, nv := 0.15 + 0.85 * f64(ri) / 8, 0.04 + 0.96 * f64(vi) / 9
		a, vx, sum := max(r * r, 0.0225), math.sqrt(1 - nv * nv), 0.0
		for i in 0 ..< N do for j in 0 ..< N {
			nl, phi := (f64(i) + 0.5) / N, math.PI * (f64(j) + 0.5) / N
			side := math.sqrt(1 - nl * nl)
			hx, hy, hz := side * math.cos(phi) + vx, side * math.sin(phi), nl + nv
			s := math.sqrt(max(1 - hz * hz / (hx * hx + hy * hy + hz * hz), 0))
			sum += (2 + 1 / a) * math.pow(max(s, 1e-4), 1 / a) / math.TAU / (4 * (nl + nv - nl * nv)) * nl
		}
		sum *= math.TAU / (N * N)
		all_ := sum / max(1, share(r, nv) * 1.12)
		testing.expectf(t, all_ <= 1.03, "roughness %.2f, angle %.2f: %.3f", r, nv, all_)
	}
}

// Every material that comes with the engine is understood, and compiles for every way to draw it.
@(test)
all_materials_compile :: proc(t: ^testing.T) {
	c: material.Compiler
	testing.expect_value(t, material.start_compiler(&c, "shaders", "build/materials", 4), "")
	defer material.stop_compiler(&c)
	set: material.Set
	defer material.destroy_set(&set)
	testing.expect_value(t, material.open_set(&set, "assets/materials"), "")
	files, err := os.read_all_directory_by_path("assets/materials", context.temp_allocator)
	testing.expect(t, err == nil)
	names := make(map[material.Key]string, context.temp_allocator)
	for f in files {
		if !strings.has_suffix(f.name, ".json") || f.name == "shared.json" do continue
		name := f.name[:len(f.name) - 5]
		number, problem := material.need_material(&set, name)
		if problem != "" {
			testing.expectf(t, false, "%s", problem)
			continue
		}
		g := set.materials[material.master_of(&set, number)].graph
		m, problems := material.compile_graph(g, set.shared[:], material.all_switches(&set, number))
		defer material.destroy_compiled(&m)
		for p in problems do testing.expectf(t, false, "%s: %s: %s", name, p.node >= 0 ? g.nodes[p.node].name : "", p.text)
		if len(problems) > 0 do continue
		for change in set.materials[number].changes {
			known := false
			for p in m.parameters do known ||= p.name == change.name
			testing.expectf(t, known, "%s changes \"%s\", which the graph does not use", name, change.name)
		}
		for level in material.Level do for pass in material.Pass {
			if !material.needs_shader(&m, pass) do continue
			text, first := material.shader_text(&m, level, pass)
			names[material.submit(&c, text, first_line = first)] = name
			delete(text)
		}
	}
	for done := 0; done < len(names); {
		job, ok := material.take(&c)
		if !ok {
			time.sleep(2 * time.Millisecond)
			continue
		}
		done += 1
		testing.expectf(t, job.state == .Done, "%s: %s", names[job.key], job.log)
		material.destroy_job(job)
	}
}
