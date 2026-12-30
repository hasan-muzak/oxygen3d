package material

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// Materials as files. A master has a graph; an instance names a parent, which may be an instance itself, and changes
// some of its parameters. All instances with the same switches share one shader.

Change :: struct {
	name:  string,
	value: [4]f32,
	path:  string, // of pictures, or empty
}

Material :: struct {
	name:     string, // of its file, without folder and ending
	parent:   int, // or -1 for a master
	graph:    ^Graph, // of a master
	changes:  [dynamic]Change,
	switches: map[string]bool,
	version:  int, // grows with every change of the numbers
}

// All materials. A number once given stays with its material, so bodies can keep it.
Set :: struct {
	library:   Library,
	folder:    string,
	materials: [dynamic]Material,
	shared:    [dynamic]Parameter, // of shared.json, in the order of their names; their place is their register
}

destroy_set :: proc(s: ^Set) {
	for &m in s.materials do destroy_material(&m)
	delete(s.materials)
	for p in s.shared do delete(p.name)
	delete(s.shared)
	delete(s.folder)
	destroy_library(&s.library)
	s^ = {}
}

@(private)
destroy_material :: proc(m: ^Material) {
	delete(m.name)
	destroy_graph(m.graph)
	for c in m.changes {
		delete(c.name)
		delete(c.path)
	}
	delete(m.changes)
	for name in m.switches do delete(name)
	delete(m.switches)
	m^ = {}
}

// `problem` is empty on success and lives in the temporary allocator.
open_set :: proc(s: ^Set, folder: string) -> (problem: string) {
	s.folder = strings.clone(folder)
	s.library.folder = s.folder
	path := fmt.tprintf("%s/shared.json", folder)
	if !os.exists(path) do return
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return fmt.tprintf("cannot read %s (%v)", path, err)
	value, wrong := json.parse(text, .JSON5, allocator = context.temp_allocator)
	top, ok := value.(json.Object)
	if wrong != nil || !ok do return fmt.tprintf("%s: %v", path, wrong)
	for name, v in top {
		k, fine := read_numbers(v)
		if !fine do return fmt.tprintf("%s: \"%s\" needs one to four numbers", path, name)
		append(&s.shared, Parameter{name = strings.clone(name), kind = .Shared, type = .Vec4, usual = k})
	}
	if len(s.shared) > SHARED_REGISTERS do return fmt.tprintf("%s has more than %d parameters", path, SHARED_REGISTERS)
	slice.sort_by(s.shared[:], proc(a, b: Parameter) -> bool { return a.name < b.name })
	return
}

find_material :: proc(s: ^Set, name: string) -> int {
	for m, i in s.materials do if m.name == name do return i
	return -1
}

material_path :: proc(s: ^Set, name: string) -> string {
	return fmt.tprintf("%s/%s.json", s.folder, name)
}

// The number of a material, which is read from its file the first time, with all its parents.
need_material :: proc(s: ^Set, name: string) -> (number: int, problem: string) {
	return need_child(s, name, 0)
}

@(private)
need_child :: proc(s: ^Set, name: string, depth: int) -> (number: int, problem: string) {
	if at := find_material(s, name); at >= 0 do return at, ""
	if depth > 16 do return -1, fmt.tprintf("the material \"%s\" is its own parent, or has too many", name)
	m: Material
	if m, problem = read_material(s, name, depth); problem != "" do return -1, problem
	append(&s.materials, m)
	return len(s.materials) - 1, ""
}

@(private)
read_material :: proc(s: ^Set, name: string, depth: int) -> (m: Material, problem: string) {
	path := material_path(s, name)
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return {}, fmt.tprintf("cannot read %s (%v)", path, err)
	return parse_material(s, name, path, text, depth)
}

@(private)
parse_material :: proc(s: ^Set, name, path: string, text: []byte, depth: int) -> (m: Material, problem: string) {
	value, wrong := json.parse(text, .JSON5, allocator = context.temp_allocator)
	if wrong != nil do return {}, fmt.tprintf("%s: %v", path, wrong)
	top, ok := value.(json.Object)
	if !ok do return {}, fmt.tprintf("%s holds no material", path)
	m.parent = -1
	defer if problem != "" do destroy_material(&m)
	m.name = strings.clone(name)
	if parent, is_instance := top["parent"].(json.String); is_instance {
		if problem = check_version(top, path); problem != "" do return
		if m.parent, problem = need_child(s, parent, depth + 1); problem != "" do return
	} else if m.graph, problem = read_graph(&s.library, top, path); problem != "" do return
	if changes, there := top["parameters"].(json.Object); there do for key, v in changes {
		c := Change{name = strings.clone(key)}
		fine: bool
		if file, is_path := v.(json.String); is_path do c.path, fine = strings.clone(file), true
		else do c.value, fine = read_numbers(v)
		append(&m.changes, c)
		if !fine do return m, fmt.tprintf("%s: the parameter \"%s\" needs numbers or a path", path, key)
	}
	if switches, there := top["switches"].(json.Object); there do for key, v in switches {
		on, is_flag := v.(json.Boolean)
		if !is_flag do return m, fmt.tprintf("%s: the switch \"%s\" must be true or false", path, key)
		m.switches[strings.clone(key)] = bool(on)
	}
	slice.sort_by(m.changes[:], proc(a, b: Change) -> bool { return a.name < b.name })
	return
}

// Reads the file again and keeps the number. The old material stays when there is a problem.
reload_material :: proc(s: ^Set, number: int) -> (problem: string) {
	text, err := os.read_entire_file(material_path(s, s.materials[number].name), context.temp_allocator)
	if err != nil do return fmt.tprintf("cannot read %s (%v)", material_path(s, s.materials[number].name), err)
	return replace_material(s, number, string(text))
}

// The same with a text instead of the file, as write_material makes it.
replace_material :: proc(s: ^Set, number: int, text: string) -> (problem: string) {
	name := strings.clone(s.materials[number].name, context.temp_allocator)
	m: Material
	if m, problem = parse_material(s, name, material_path(s, name), transmute([]byte)text, 0); problem != "" do return
	for p := m.parent; p >= 0; p = s.materials[p].parent do if p == number {
		destroy_material(&m)
		return fmt.tprintf("the material \"%s\" is its own parent", name)
	}
	m.version = s.materials[number].version + 1
	destroy_material(&s.materials[number])
	s.materials[number] = m
	return
}

// The one with the graph.
master_of :: proc(s: ^Set, number: int) -> int {
	at := number
	for s.materials[at].parent >= 0 do at = s.materials[at].parent
	return at
}

// The switches of a material and its parents; the nearest counts. In the temporary allocator.
all_switches :: proc(s: ^Set, number: int) -> map[string]bool {
	out := make(map[string]bool, context.temp_allocator)
	for at := number; at >= 0; at = s.materials[at].parent {
		for name, on in s.materials[at].switches do if name not_in out do out[name] = on
	}
	return out
}

// What a parameter is for a material: its own, that of its nearest parent, or what the graph says.
parameter_of :: proc(s: ^Set, number: int, p: Parameter) -> (value: [4]f32, path: string) {
	for at := number; at >= 0; at = s.materials[at].parent {
		for c in s.materials[at].changes do if c.name == p.name && (c.path != "") == (p.kind != .Number) do return c.value, c.path
	}
	return p.usual, p.path
}

// Whether `number` gets anything from `other`: itself, or one of its parents.
inherits :: proc(s: ^Set, number, other: int) -> bool {
	for at := number; at >= 0; at = s.materials[at].parent do if at == other do return true
	return false
}

// Changes a parameter of one material. Every one below it that does not have its own follows.
change_parameter :: proc(s: ^Set, number: int, name: string, value: [4]f32, path := "") {
	m := &s.materials[number]
	touched(s, number)
	for &c in m.changes do if c.name == name {
		c.value = value
		if c.path != path {
			delete(c.path)
			c.path = strings.clone(path)
		}
		return
	}
	append(&m.changes, Change{strings.clone(name), value, strings.clone(path)})
	slice.sort_by(m.changes[:], proc(a, b: Change) -> bool { return a.name < b.name })
}

// Goes back to what the parent says.
drop_parameter :: proc(s: ^Set, number: int, name: string) {
	m := &s.materials[number]
	for c, i in m.changes do if c.name == name {
		delete(c.name)
		delete(c.path)
		ordered_remove(&m.changes, i)
		touched(s, number)
		return
	}
}

change_switch :: proc(s: ^Set, number: int, name: string, on: bool) {
	m := &s.materials[number]
	if name in m.switches do m.switches[name] = on
	else do m.switches[strings.clone(name)] = on
	touched(s, number)
}

@(private)
touched :: proc(s: ^Set, number: int) {
	for &m, i in s.materials do if inherits(s, i, number) do m.version += 1
}

// A new instance in memory; save_material writes it.
make_instance :: proc(s: ^Set, parent: int, name: string) -> int {
	unique := name
	for i := 2; find_material(s, unique) >= 0; i += 1 do unique = fmt.tprintf("%s_%d", name, i)
	append(&s.materials, Material{name = strings.clone(unique), parent = parent})
	return len(s.materials) - 1
}

// A new master in memory, from a text.
make_master :: proc(s: ^Set, name, text: string) -> (number: int, problem: string) {
	unique := name
	for i := 2; find_material(s, unique) >= 0 || os.exists(material_path(s, unique)); i += 1 do unique = fmt.tprintf("%s_%d", name, i)
	m: Material
	if m, problem = parse_material(s, unique, unique, transmute([]byte)text, 0); problem != "" do return -1, problem
	append(&s.materials, m)
	return len(s.materials) - 1, ""
}

// Those that only the editor knows, to look at single nodes; they have no file.
is_hidden :: proc(m: ^Material) -> bool { return strings.has_prefix(m.name, ".") }

// A hidden material that shows what one output of a node gives, with the numbers of `number`. `bump`: it is seen as a
// tilt of the surface. The same slot is used again for the next one.
show_node :: proc(s: ^Set, number, node, output, slot: int) -> (hidden: int, bump: bool, problem: string) {
	g, wrong := parse_graph(&s.library, write_graph(s.materials[master_of(s, number)].graph, context.temp_allocator), "a preview")
	if wrong != "" do return -1, false, wrong
	defer if problem != "" do destroy_graph(g)
	out := output_node(g)
	if out < 0 do return -1, false, "there is no Output"
	if node == out do return -1, false, "the Output is what the large picture shows"
	outs := outputs_of(&g.nodes[node])
	if output >= len(outs) do return -1, false, "it gives nothing"
	for &p in g.nodes[out].inputs do p = {from = -1}
	for &t in g.nodes[out].settings do t = ""
	bump = outs[output].type == .Bump
	pin := -1
	for p, i in pins_of(&g.nodes[out]) do if p.name == (bump ? "Normal" : "Base_Color") do pin = i
	if problem = connect(g, node, output, out, pin); problem != "" do return -1, false, problem

	name := fmt.tprintf(".node%d", slot)
	hidden = find_material(s, name)
	if hidden < 0 {
		append(&s.materials, Material{name = strings.clone(name), parent = -1})
		hidden = len(s.materials) - 1
	}
	m := Material{name = strings.clone(name), parent = -1, graph = g, version = s.materials[hidden].version + 1}
	for at := number; at >= 0; at = s.materials[at].parent do next: for c in s.materials[at].changes {
		for d in m.changes do if d.name == c.name do continue next
		append(&m.changes, Change{strings.clone(c.name), c.value, strings.clone(c.path)})
	}
	for key, on in all_switches(s, number) do m.switches[strings.clone(key)] = on
	destroy_material(&s.materials[hidden])
	s.materials[hidden] = m
	return
}

save_material :: proc(s: ^Set, number: int) -> (problem: string) {
	m := &s.materials[number]
	path := material_path(s, m.name)
	text := write_material(s, number, context.temp_allocator)
	// Written beside it first, so that a full disk does not cost the old one.
	beside := fmt.tprintf("%s.new", path)
	if err := os.write_entire_file(beside, transmute([]byte)text); err != nil do return fmt.tprintf("cannot write %s (%v)", path, err)
	if err := os.rename(beside, path); err != nil do return fmt.tprintf("cannot write %s (%v)", path, err)
	return
}

write_material :: proc(s: ^Set, number: int, allocator := context.allocator) -> string {
	m := &s.materials[number]
	b := strings.builder_make(allocator)
	if m.graph != nil {
		whole := write_graph(m.graph, context.temp_allocator)
		if len(m.changes) == 0 && len(m.switches) == 0 do return strings.clone(whole, allocator)
		strings.write_string(&b, strings.trim_right(whole, "\n}"))
	} else do fmt.sbprintf(&b, "{{\n\t\"version\": %d,\n\t\"parent\": %q", VERSION, s.materials[m.parent].name)
	if len(m.changes) > 0 {
		strings.write_string(&b, ",\n\t\"parameters\": {")
		for c, i in m.changes {
			fmt.sbprintf(&b, "%s\n\t\t%q: ", i > 0 ? "," : "", c.name)
			if c.path != "" do fmt.sbprintf(&b, "%q", c.path)
			else do fmt.sbprintf(&b, "[%v, %v, %v, %v]", c.value.x, c.value.y, c.value.z, c.value.w)
		}
		strings.write_string(&b, "\n\t}")
	}
	if len(m.switches) > 0 {
		names := make([dynamic]string, context.temp_allocator)
		for name in m.switches do append(&names, name)
		slice.sort(names[:])
		strings.write_string(&b, ",\n\t\"switches\": {")
		for name, i in names do fmt.sbprintf(&b, "%s%q: %v", i > 0 ? ", " : "", name, m.switches[name])
		strings.write_string(&b, "}")
	}
	strings.write_string(&b, "\n}\n")
	return strings.to_string(b)
}
