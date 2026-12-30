// Materials as graphs of nodes, and the way from a graph to shader code. Knows nothing about the GPU.
//
//   file -> Graph -> values (ir.odin) -> Slang (slang.odin) -> Metal (compile.odin)
//
// A graph is what people edit. A Compiled is what the renderer needs, and holds nothing of the graph.
package material

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// Of the files. An older one is brought up to date by `migrate`, a newer one is refused.
VERSION :: 1

MAX_SETTINGS :: 8

// What a connection carries.
Type :: enum u8 {
	None,
	Bool,
	Number,
	Vec2,
	Vec3,    // colours too, always linear
	Vec4,
	Bump,    // how the surface tilts, as its gradient in the world: these can be added and mixed, normals cannot
	Look,    // where and how to look into pictures: up to three places with their weights
	Surface, // every property of a material at once; only exists while compiling
	Detail,  // bump, roughness and occlusion as read from a picture; never on a pin
}

// What flows into a pin: the output of another node, a number, or nothing, which takes the default of the pin.
Input :: struct {
	from:  int, // node, or -1
	pin:   int, // its output
	given: bool, // `value` counts
	count: int, // numbers in it; a pin that takes any type gets its own from that
	value: [4]f32,
}

Node :: struct {
	name:     string, // unique in its graph
	def:      ^Def,
	inputs:   [dynamic]Input, // as the pins of the node; see pins_of
	settings: [MAX_SETTINGS]string, // as those of the definition; empty for the usual value
	function: ^Graph, // of a Function node
	at, size: [2]f32, // on the canvas; never part of a shader
}

// Everything a graph points to lives in its arena.
Graph :: struct {
	arena: virtual.Arena,
	path:  string,
	nodes: [dynamic]Node,
}

// Something wrong, and where. `node` is -1 for the graph as a whole, `pin` for all of the node.
Problem :: struct {
	node, pin: int,
	text:      string,
}

graph_allocator :: proc(g: ^Graph) -> runtime.Allocator {
	return virtual.arena_allocator(&g.arena)
}

make_graph :: proc(path := "") -> ^Graph {
	g := new(Graph)
	_ = virtual.arena_init_growing(&g.arena)
	g.path = strings.clone(path, graph_allocator(g))
	g.nodes = make([dynamic]Node, graph_allocator(g))
	return g
}

destroy_graph :: proc(g: ^Graph) {
	if g == nil do return
	virtual.arena_destroy(&g.arena)
	free(g)
}

find_node :: proc(g: ^Graph, name: string) -> int {
	for n, i in g.nodes do if n.name == name do return i
	return -1
}

// The node that says what the material is, or -1.
output_node :: proc(g: ^Graph) -> int {
	for n, i in g.nodes do if n.def.kind == "Output" do return i
	return -1
}

// Adds a node with a name of its own.
add_node :: proc(g: ^Graph, kind: string, at := [2]f32{}, name := "") -> int {
	def := find_def(kind)
	if def == nil do return -1
	context.allocator = graph_allocator(g)
	base := name != "" ? name : strings.to_lower(kind, context.temp_allocator)
	unique := base
	for i := 2; find_node(g, unique) >= 0; i += 1 do unique = fmt.tprintf("%s%d", base, i)
	n := Node{name = strings.clone(unique), def = def, at = at}
	n.inputs = make([dynamic]Input, len(def.inputs))
	for &p in n.inputs do p.from = -1
	append(&g.nodes, n)
	return len(g.nodes) - 1
}

// Takes a node and everything that hangs on it away. The numbers of the nodes after it change.
remove_node :: proc(g: ^Graph, node: int) {
	ordered_remove(&g.nodes, node)
	for &n in g.nodes do for &p in n.inputs {
		if p.from == node do p.from, p.pin = -1, 0
		else if p.from > node do p.from -= 1
	}
}

// Whether `node` needs `other` for its result, directly or through others.
depends_on :: proc(g: ^Graph, node, other: int) -> bool {
	seen := make([]bool, len(g.nodes), context.temp_allocator)
	walk :: proc(g: ^Graph, node, other: int, seen: []bool) -> bool {
		if node == other do return true
		if seen[node] do return false
		seen[node] = true
		for p in g.nodes[node].inputs do if p.from >= 0 && walk(g, p.from, other, seen) do return true
		return false
	}
	return walk(g, node, other, seen)
}

// `problem` is empty when the connection was made.
connect :: proc(g: ^Graph, from, output, to, input: int) -> (problem: string) {
	if from == to || depends_on(g, from, to) do return "this would run in a circle"
	outs, ins := outputs_of(&g.nodes[from]), pins_of(&g.nodes[to])
	if output < 0 || output >= len(outs) || input < 0 || input >= len(ins) do return "there is no such pin"
	a, b := outs[output].type, ins[input].type
	if a != .None && b != .None && !converts(a, b) do return fmt.tprintf("%v does not turn into %v by itself", a, b)
	p := &g.nodes[to].inputs[input]
	p.from, p.pin = from, output
	return
}

disconnect :: proc(g: ^Graph, node, input: int) {
	p := &g.nodes[node].inputs[input]
	p.from, p.pin = -1, 0
}

// Pins of a node. Those of a function are the parameters and results of its graph.
pins_of :: proc(n: ^Node) -> []Pin {
	if n.def.kind != "Function" do return n.def.inputs
	return function_pins(n.function, "Function_Input")
}

outputs_of :: proc(n: ^Node) -> []Pin {
	if n.def.kind != "Function" do return n.def.outputs
	return function_pins(n.function, "Function_Output")
}

// Sorted by their height on the canvas, so that one can order them by moving them.
@(private)
function_pins :: proc(f: ^Graph, kind: string) -> []Pin {
	if f == nil do return nil
	order := make([dynamic]^Node, context.temp_allocator)
	for &n in f.nodes do if n.def.kind == kind do append(&order, &n)
	slice.sort_by(order[:], proc(a, b: ^Node) -> bool { return a.at.y != b.at.y ? a.at.y < b.at.y : a.name < b.name })
	pins := make([]Pin, len(order), context.temp_allocator)
	for n, i in order {
		pins[i] = {name = n.name, type = type_setting(n)}
		if kind == "Function_Input" && n.inputs[0].given do pins[i].usual = n.inputs[0].value
	}
	return pins
}

@(private)
type_setting :: proc(n: ^Node) -> Type {
	switch setting(n, "Type") {
	case "Vec2":    return .Vec2
	case "Vec3":    return .Vec3
	case "Vec4":    return .Vec4
	case "Bump":    return .Bump
	case "Look":    return .Look
	case "Surface": return .Surface
	case "Bool":    return .Bool
	}
	return .Number
}

// Value of a setting, or its usual one.
setting :: proc(n: ^Node, name: string) -> string {
	for s, i in n.def.settings do if s.name == name do return n.settings[i] != "" ? n.settings[i] : s.usual
	return ""
}

setting_number :: proc(n: ^Node, name: string) -> f32 {
	v, _ := strconv.parse_f32(setting(n, name))
	return v
}

set_setting :: proc(g: ^Graph, node: int, name, value: string) {
	n := &g.nodes[node]
	for s, i in n.def.settings do if s.name == name do n.settings[i] = strings.clone(value, graph_allocator(g))
}

// ---------------------------------------------------------------- files

// Graphs of functions that were read, by path. They stay until the library goes, so nodes may point to them.
Library :: struct {
	functions: map[string]^Graph,
	folder:    string, // that paths of functions are relative to
}

destroy_library :: proc(l: ^Library) {
	for path, g in l.functions {
		delete(path)
		destroy_graph(g)
	}
	delete(l.functions)
	l^ = {}
}

// Forgets the functions, so that they are read again. Graphs that use them must be read again as well.
forget_functions :: proc(l: ^Library) {
	for path, g in l.functions {
		delete(path)
		destroy_graph(g)
	}
	clear(&l.functions)
}

// A function by the name of its file without ending. The graph is empty when there is a problem.
need_function :: proc(l: ^Library, name: string) -> (g: ^Graph, problem: string) {
	path := fmt.tprintf("%s/functions/%s.json", l.folder, name)
	if known, there := l.functions[path]; there {
		if known == nil do return nil, fmt.tprintf("the function \"%s\" uses itself, or could not be read", name)
		return known, ""
	}
	key := strings.clone(path)
	l.functions[key] = nil // seen again while it is read, it uses itself
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return nil, fmt.tprintf("cannot read the function %s (%v)", path, err)
	g, problem = parse_graph(l, string(text), path)
	l.functions[key] = g
	return
}

// `problem` is empty on success and lives in the temporary allocator.
parse_graph :: proc(l: ^Library, text, path: string) -> (g: ^Graph, problem: string) {
	value, wrong := json.parse_string(text, .JSON5, allocator = context.temp_allocator)
	if wrong != nil do return nil, fmt.tprintf("%s: %v", path, wrong)
	top, is_object := value.(json.Object)
	if !is_object do return nil, fmt.tprintf("%s holds no material", path)
	return read_graph(l, top, path)
}

@(private)
read_graph :: proc(l: ^Library, top: json.Object, path: string) -> (^Graph, string) {
	g, problem := read_nodes(l, top, path)
	if problem == "" do return g, ""
	// Not in a defer of read_nodes: what is returned is taken before that runs, and would be freed twice.
	destroy_graph(g)
	return nil, problem
}

// Gives back what it has so far when there is a problem.
@(private)
read_nodes :: proc(l: ^Library, top: json.Object, path: string) -> (g: ^Graph, problem: string) {
	if problem = check_version(top, path); problem != "" do return
	nodes, there := top["nodes"].(json.Array)
	if !there do return nil, fmt.tprintf("%s has no \"nodes\"", path)
	g = make_graph(path)
	own := graph_allocator(g)
	for entry in nodes {
		o, ok := entry.(json.Object)
		if !ok do return g, fmt.tprintf("%s: a node is not an object", path)
		name, _ := o["name"].(json.String)
		kind, _ := o["kind"].(json.String)
		if name == "" || strings.contains_rune(name, '.') do return g, fmt.tprintf("%s: a node of the kind \"%s\" needs a name without a point", path, kind)
		if find_node(g, name) >= 0 do return g, fmt.tprintf("%s: two nodes are called \"%s\"", path, name)
		i := add_node(g, kind, name = name)
		if i < 0 do return g, fmt.tprintf("%s: \"%s\" has the unknown kind \"%s\"", path, name, kind)
		n := &g.nodes[i]
		at, _ := read_numbers(o["at"])
		size, _ := read_numbers(o["size"])
		n.at, n.size = at.xy, size.xy
		if set, has := o["set"].(json.Object); has do for key, v in set {
			known := false
			for s, k in n.def.settings do if s.name == key {
				known = true
				#partial switch x in v {
				case json.String:  n.settings[k] = strings.clone(x, own)
				case json.Boolean: n.settings[k] = x ? "true" : "false"
				case json.Float:   n.settings[k] = fmt.aprintf("%v", f32(x), allocator = own)
				case json.Integer: n.settings[k] = fmt.aprintf("%v", x, allocator = own)
				}
				if text := check_setting(s, setting(n, key)); text != "" do return g, fmt.tprintf("%s: \"%s\": %s", path, name, text)
			}
			if !known do return g, fmt.tprintf("%s: \"%s\" has no setting \"%s\"", path, name, key)
		}
		if n.def.kind == "Function" {
			if n.function, problem = need_function(l, setting(n, "File")); problem != "" do return
			resize(&n.inputs, len(pins_of(n)))
			for &p in n.inputs do p.from = -1
		}
	}
	// Connections last, since they may point to nodes further down.
	i := 0
	for entry in nodes {
		o := entry.(json.Object)
		n := &g.nodes[i]
		i += 1
		wires, has := o["in"].(json.Object)
		if !has do continue
		for key, v in wires {
			pin := -1
			for p, k in pins_of(n) do if p.name == key do pin = k
			if pin < 0 do return g, fmt.tprintf("%s: \"%s\" has no input \"%s\"", path, n.name, key)
			to := &n.inputs[pin]
			if text, is_text := v.(json.String); is_text {
				from, _, output := strings.partition(text, ".")
				to.from = find_node(g, from)
				if to.from < 0 do return g, fmt.tprintf("%s: \"%s\" asks for the unknown node \"%s\"", path, n.name, from)
				if output != "" {
					to.pin = -1
					for p, k in outputs_of(&g.nodes[to.from]) do if p.name == output do to.pin = k
					if to.pin < 0 do return g, fmt.tprintf("%s: \"%s\" has no output \"%s\"", path, from, output)
				}
			} else {
				ok: bool
				if to.value, ok = read_numbers(v); !ok do return g, fmt.tprintf("%s: the input \"%s\" of \"%s\" needs numbers or the name of a node", path, key, n.name)
				to.given, to.count = true, 1
				if list, is_list := v.(json.Array); is_list do to.count = len(list)
			}
		}
	}
	return
}

@(private)
check_version :: proc(top: json.Object, path: string) -> string {
	version := 0
	#partial switch v in top["version"] {
	case json.Integer: version = int(v)
	case json.Float:   version = int(v)
	}
	if version < 1 do return fmt.tprintf("%s has no \"version\"", path)
	if version > VERSION do return fmt.tprintf("%s was written by a newer program (version %d, this one knows %d)", path, version, VERSION)
	// When VERSION grows, changes from one version to the next go here, oldest first.
	return ""
}

// One number stands for all four.
read_numbers :: proc(v: json.Value) -> (out: [4]f32, ok: bool) {
	#partial switch x in v {
	case json.Float:   return f32(x), true
	case json.Integer: return f32(x), true
	case json.Boolean: return x ? 1 : 0, true
	case json.Array:
		if len(x) < 1 || len(x) > 4 do return
		for e, i in x {
			#partial switch y in e {
			case json.Float:   out[i] = f32(y)
			case json.Integer: out[i] = f32(y)
			case: return
			}
		}
		return out, true
	}
	return
}

// The graph as text, always the same for the same graph.
write_graph :: proc(g: ^Graph, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\n\t\"version\": 1,\n\t\"nodes\": [\n")
	for &n, i in g.nodes {
		fmt.sbprintf(&b, "\t\t{{\"name\": %q, \"kind\": %q, \"at\": [%v, %v]", n.name, n.def.kind, n.at.x, n.at.y)
		if n.size != {} do fmt.sbprintf(&b, ", \"size\": [%v, %v]", n.size.x, n.size.y)
		first := true
		for s, k in n.def.settings do if n.settings[k] != "" {
			fmt.sbprintf(&b, "%s%q: %q", first ? ", \"set\": {" : ", ", s.name, n.settings[k])
			first = false
		}
		if !first do strings.write_byte(&b, '}')
		first = true
		pins := pins_of(&n)
		for p, k in n.inputs {
			if p.from < 0 && !p.given do continue
			fmt.sbprintf(&b, "%s%q: ", first ? ", \"in\": {" : ", ", pins[k].name)
			first = false
			if p.from >= 0 {
				from := &g.nodes[p.from]
				if outs := outputs_of(from); len(outs) > 1 do fmt.sbprintf(&b, "\"%s.%s\"", from.name, outs[p.pin].name)
				else do fmt.sbprintf(&b, "%q", from.name)
			} else {
				count := pins[k].type == .None ? clamp(p.count, 1, 4) : max(size_of_type(pins[k].type), 1)
				if count == 1 do fmt.sbprintf(&b, "%v", p.value.x)
				else {
					strings.write_byte(&b, '[')
					for c in 0 ..< count do fmt.sbprintf(&b, "%s%v", c > 0 ? ", " : "", p.value[c])
					strings.write_byte(&b, ']')
				}
			}
		}
		if !first do strings.write_byte(&b, '}')
		fmt.sbprintf(&b, "}}%s\n", i + 1 < len(g.nodes) ? "," : "")
	}
	strings.write_string(&b, "\t]\n}\n")
	return strings.to_string(b)
}
