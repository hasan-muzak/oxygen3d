package material

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"

// The meaning of a graph, freed from its nodes: a list of values in which each only needs those before it.
//
// Values are made by asking for what a shader needs, so whatever does not reach it never exists. Asking for the same
// thing twice gives the same value. What only depends on numbers is worked out here.

Id :: distinct i32
NONE :: Id(-1)

Op :: enum u8 {
	Constant,
	Input,     // something the renderer knows about the point; see INPUTS
	Parameter, // a number that can change without a new shader
	Call,      // a function of shaders/material_library.slang; see CALLS
	Member,    // part of a value: .x, .xyz, .bump
	Join,      // numbers next to each other
	Splat,     // one number for every part
	Select,    // the second where the first is true, or else the third
	Greater,
	Add, Sub, Mul, Div, Min, Max, Pow, Mod, Step,
	Sqrt, Abs, Floor, Ceil, Fract, Round, Sign, Saturate, Sin, Cos, Exp, Log,
	Clamp, Lerp, Smoothstep,
	Dot, Cross, Length, Normalize,
}

MAX_ARGS :: 8

@(private)
XYZW := "xyzw"

Value :: struct {
	op:    Op,
	type:  Type,
	args:  [MAX_ARGS]Id,
	count: int, // of args
	k:     [4]f32, // of a constant
	index: int, // which input, parameter or call
	part:  string, // of a member
}

// Properties of a material. The order is that of the pins of Output and of the fields in the shader.
Attribute :: enum {
	Base_Color,
	Metallic,
	Roughness,
	Specular,
	Normal,
	Occlusion,
	Emissive,
	Opacity,
	Height,
	Clear_Coat,
	Clear_Coat_Roughness,
	Anisotropy,
	Anisotropy_Angle,
	Sheen_Color,
	Sheen_Roughness,
	Subsurface_Color,
	Thickness,
	World_Offset,
}

ATTRIBUTES := [Attribute]Pin {
	.Base_Color           = {"Base_Color", .Vec3, {0.5, 0.5, 0.5, 0}, "Share of light sent back, linear", .None, ""},
	.Metallic             = {"Metallic", .Number, 0, "0 or 1; what lies between is drawn as a mix of pixels", .None, ""},
	.Roughness            = {"Roughness", .Number, 0.5, "0 mirror to 1 chalk; its square goes into the formulas", .None, ""},
	.Specular             = {"Specular", .Number, 0.5, "0.5 is 4 % at right angles, as for most things; 1 is 8 %", .None, ""},
	.Normal               = {"Normal", .Bump, 0, "Gradient of the surface in the world", .None, ""},
	.Occlusion            = {"Occlusion", .Number, 1, "Share of the sky that reaches the point", .None, ""},
	.Emissive             = {"Emissive", .Vec3, 0, "Light of its own, cd/m2", .None, ""},
	.Opacity              = {"Opacity", .Number, 1, "Below the cutoff there is nothing", .None, ""},
	.Height               = {"Height", .Number, 0.5, "0 to 1, for mixing with other surfaces", .None, ""},
	.Clear_Coat           = {"Clear_Coat", .Number, 0, "Share of the surface under varnish", .None, ""},
	.Clear_Coat_Roughness = {"Clear_Coat_Roughness", .Number, 0.05, "Of the varnish", .None, ""},
	.Anisotropy           = {"Anisotropy", .Number, 0, "-1 to 1: how much reflections stretch", .None, ""},
	.Anisotropy_Angle     = {"Anisotropy_Angle", .Number, 0, "Which way they stretch, in turns from the way u runs", .None, ""},
	.Sheen_Color          = {"Sheen_Color", .Vec3, 0, "Of the fuzz on cloth", .None, ""},
	.Sheen_Roughness      = {"Sheen_Roughness", .Number, 0.4, "Of the fuzz", .None, ""},
	.Subsurface_Color     = {"Subsurface_Color", .Vec3, 0, "Light that comes out again somewhere else", .None, ""},
	.Thickness            = {"Thickness", .Number, 1, "0 lets light through, 1 does not", .None, ""},
	.World_Offset         = {"World_Offset", .Vec3, 0, "Moves the point in the world, metres", .None, ""},
}

Surface :: [Attribute]Id

// Which formulas light the material. Every one but Standard, Leaf and those with plain numbers needs more room between the passes.
Model :: enum u8 {
	Standard,
	Leaf,
	Clear_Coat,
	Anisotropic,
	Cloth,
	Subsurface,
	Unlit,
	Glass, // drawn after everything else is lit, over what is behind it
	Decal, // no surface of its own: changes those that lie in a box. Opacity is how much
}

// The two versions of a shader: `Far` leaves out what cannot be seen from there.
Level :: enum u8 {
	Near,
	Far,
}

Stage :: enum u8 {
	Vertex,
	Fragment,
}

Parameter :: struct {
	name, group:   string, // of the graph's arena, or of the function's
	type:          Type,
	kind:          Parameter_Kind,
	usual:         [4]f32,
	low, high:     f32,
	path:          string, // of pictures
	register, first: int, // where it lies; see lay_out
	used:          bool,
}

Parameter_Kind :: enum u8 {
	Number,
	Pictures, // a folder with color, normal, arm and height; takes two layers
	Picture,  // a single file with colours; takes one
	Data,     // the same with numbers that are taken as they are
	Shared,   // belongs to all materials; `register` is fixed by its place in the file
}

@(private)
Value_Key :: struct {
	op:    Op,
	type:  Type,
	args:  [MAX_ARGS]Id,
	k:     [4]u32,
	index: int,
	part:  string,
}

@(private)
Slot :: struct {
	id:      Id,
	surface: int, // number in Builder.surfaces, if the pin carries one
}

// A graph being built: the material itself, or a function at one place where it is used.
@(private)
Scope :: struct {
	graph: ^Graph,
	above: ^Scope,
	call:  int, // node in the graph above
	made:  map[[2]int]Slot,
	doing: map[[2]int]bool,
}

Builder :: struct {
	values:     [dynamic]Value,
	origin:     [dynamic]int, // node of the material that first asked for each value
	seen:       map[Value_Key]Id,
	surfaces:   [dynamic]Surface,
	parameters: [dynamic]Parameter,
	shared:     []Parameter,
	switches:   map[string]bool, // of static parameters that are not at their usual value
	known_switches: [dynamic]Parameter, // all that were met; `usual.x` is what is set in the graph
	problems:   [dynamic]Problem,
	level:      Level,
	quality:    int, // 0 low to 3 ultra
	stage:      Stage,
	node:       int, // of the material, that is being built
	scope:      ^Scope,
}

// Lives in the temporary allocator, like all it holds.
make_builder :: proc(g: ^Graph, level := Level.Near, quality := 2) -> (b: ^Builder) {
	context.allocator = context.temp_allocator
	b = new(Builder)
	b.values, b.origin = make([dynamic]Value), make([dynamic]int)
	b.surfaces = make([dynamic]Surface)
	b.parameters, b.known_switches = make([dynamic]Parameter), make([dynamic]Parameter)
	b.problems = make([dynamic]Problem)
	b.seen, b.switches = make(map[Value_Key]Id), make(map[string]bool)
	b.level, b.quality, b.node = level, quality, -1
	b.scope = new(Scope)
	b.scope.graph = g
	b.scope.made, b.scope.doing = make(map[[2]int]Slot), make(map[[2]int]bool)
	return
}

size_of_type :: proc(t: Type) -> int {
	#partial switch t {
	case .Bool, .Number: return 1
	case .Vec2:          return 2
	case .Vec3, .Bump:   return 3
	case .Vec4:          return 4
	}
	return 0
}

is_vector :: proc(t: Type) -> bool {
	return t == .Vec2 || t == .Vec3 || t == .Vec4
}

// Whether one type may flow into another without a node between them.
converts :: proc(from, to: Type) -> bool {
	if from == to do return true
	#partial switch from {
	case .Bool:   return to == .Number || is_vector(to)
	case .Number: return is_vector(to)
	case .Vec2:   return to == .Look || to == .Vec3 // as places in a picture; with a 0
	case .Vec3:   return to == .Vec4 // with a 1
	case .Vec4:   return to == .Vec3 // without its last part
	}
	return false
}

complain :: proc(b: ^Builder, text: string, pin := -1) {
	for p in b.problems do if p.node == b.node && p.text == text do return
	append(&b.problems, Problem{b.node, pin, text})
}

// ---------------------------------------------------------------- making values

constant :: proc(b: ^Builder, type: Type, k: [4]f32) -> Id {
	k := k
	for i in size_of_type(type) ..< 4 do k[i] = 0
	for &x in k do if x == 0 do x = 0 // -0 is 0
	return keep(b, {op = .Constant, type = type, k = k})
}

number :: proc(b: ^Builder, x: f32) -> Id {
	return constant(b, .Number, x)
}

@(private)
keep :: proc(b: ^Builder, v: Value) -> Id {
	v := v
	for i in v.count ..< MAX_ARGS do v.args[i] = NONE
	key := Value_Key{v.op, v.type, v.args, transmute([4]u32)v.k, v.index, v.part}
	if id, there := b.seen[key]; there do return id
	id := Id(len(b.values))
	append(&b.values, v)
	append(&b.origin, b.node)
	b.seen[key] = id
	return id
}

@(private)
is_constant :: proc(b: ^Builder, id: Id) -> (k: [4]f32, ok: bool) {
	if id < 0 || b.values[id].op != .Constant do return
	return b.values[id].k, true
}

@(private)
all_are :: proc(b: ^Builder, id: Id, x: f32) -> bool {
	k, ok := is_constant(b, id)
	if !ok do return false
	for i in 0 ..< size_of_type(b.values[id].type) do if k[i] != x do return false
	return true
}

type_of_value :: proc(b: ^Builder, id: Id) -> Type {
	return id < 0 ? .None : b.values[id].type
}

input :: proc(b: ^Builder, which: Input_Kind) -> Id {
	info := INPUTS[which]
	if info.fragment && b.stage == .Vertex do complain(b, fmt.tprintf("%v is only known for pixels and cannot move points", which))
	return keep(b, {op = .Input, type = info.type, index = int(which)})
}

// A part of a value, such as .xyz.
member :: proc(b: ^Builder, id: Id, part: string, type: Type) -> Id {
	if id < 0 do return NONE
	v := b.values[id]
	if v.type == type && len(part) - 1 == size_of_type(type) && part[1:] == XYZW[:len(part) - 1] do return id
	place :: proc(c: u8) -> int { return c == 'w' ? 3 : int(c - 'x') }
	vector := size_of_type(v.type) > 1 && size_of_type(type) == len(part) - 1
	if vector {
		#partial switch v.op {
		case .Constant:
			k: [4]f32
			for i in 1 ..< len(part) do k[i - 1] = v.k[place(part[i])]
			return constant(b, type, k)
		case .Splat: return convert(b, v.args[0], type)
		case .Join:
			if len(part) == 2 && int(v.count) == size_of_type(v.type) do return v.args[place(part[1])]
		}
	}
	return keep(b, {op = .Member, type = type, args = {0 = id}, count = 1, part = part})
}

convert :: proc(b: ^Builder, id: Id, to: Type) -> Id {
	if id < 0 do return NONE
	from := b.values[id].type
	if from == to || to == .None do return id
	if from == .Bool {
		n := op(b, .Select, id, number(b, 1), number(b, 0))
		return convert(b, n, to)
	}
	switch {
	case from == .Number && size_of_type(to) > 1:
		if k, ok := is_constant(b, id); ok do return constant(b, to, k.x)
		return keep(b, {op = .Splat, type = to, args = {0 = id}, count = 1})
	case from == .Vec2 && to == .Look: return call(b, "look_flat", id)
	case from == .Vec2 && to == .Vec3: return join(b, .Vec3, member(b, id, ".x", .Number), member(b, id, ".y", .Number), number(b, 0))
	case from == .Vec4 && to == .Vec3: return member(b, id, ".xyz", .Vec3)
	case from == .Vec3 && to == .Vec4: return join(b, .Vec4, member(b, id, ".x", .Number), member(b, id, ".y", .Number), member(b, id, ".z", .Number), number(b, 1))
	case size_of_type(from) == 3 && size_of_type(to) == 3: return keep(b, {op = .Member, type = to, args = {0 = id}, count = 1, part = ".xyz"})
	}
	complain(b, fmt.tprintf("%v does not turn into %v by itself", from, to))
	return constant(b, to, 0)
}

join :: proc(b: ^Builder, type: Type, parts: ..Id) -> Id {
	k: [4]f32
	still := true
	for p, i in parts {
		x, ok := is_constant(b, p)
		still &&= ok
		k[i] = x.x
	}
	if still do return constant(b, type, k)
	// All parts of one value in their order are that value.
	if first := b.values[max(parts[0], 0)]; first.op == .Member && b.values[first.args[0]].type == type {
		same := true
		for p, i in parts {
			v := b.values[max(p, 0)]
			same &&= v.op == .Member && v.args[0] == first.args[0] && len(v.part) == 2 && v.part[1] == XYZW[i]
		}
		if same do return first.args[0]
	}
	v := Value{op = .Join, type = type, count = len(parts)}
	copy(v.args[:], parts)
	return keep(b, v)
}

call :: proc(b: ^Builder, name: string, args: ..Id) -> Id {
	index := -1
	for c, i in CALLS do if c.name == name do index = i
	fmt.assertf(index >= 0, "material: the function %s is not in CALLS", name)
	c := CALLS[index]
	if c.fragment && b.stage == .Vertex do complain(b, fmt.tprintf("%s needs neighbouring pixels and cannot move points", name))
	assert(len(args) == c.args)
	v := Value{op = .Call, type = c.result, count = len(args), index = index}
	copy(v.args[:], args)
	return keep(b, v)
}

// Applies an operation to values whose types fit already, after a look at whether it is needed at all.
op :: proc(b: ^Builder, o: Op, args: ..Id) -> Id {
	for a in args do if a < 0 do return NONE
	type := b.values[args[0]].type
	#partial switch o {
	case .Select:       type = b.values[args[1]].type
	case .Greater:      type = .Bool
	case .Dot, .Length: type = .Number
	}
	k: [MAX_ARGS][4]f32
	still := true
	for a, i in args {
		x, ok := is_constant(b, a)
		k[i] = x
		still &&= ok
	}
	if still {
		if r, ok := evaluate(o, size_of_type(b.values[args[0]].type), k); ok do return constant(b, type, r)
	}
	#partial switch o {
	case .Select:
		if c, ok := is_constant(b, args[0]); ok do return c.x != 0 ? args[1] : args[2]
		if args[1] == args[2] do return args[1]
	case .Add:
		if all_are(b, args[0], 0) do return args[1]
		if all_are(b, args[1], 0) do return args[0]
	case .Sub: if all_are(b, args[1], 0) do return args[0]
	case .Mul:
		// Nothing here can be infinite, so nothing times it is nothing.
		if all_are(b, args[0], 0) || all_are(b, args[1], 0) do return constant(b, type, 0)
		if all_are(b, args[0], 1) do return args[1]
		if all_are(b, args[1], 1) do return args[0]
	case .Div, .Pow: if all_are(b, args[1], 1) do return args[0]
	case .Lerp:
		if all_are(b, args[2], 0) || args[0] == args[1] do return args[0]
		if all_are(b, args[2], 1) do return args[1]
	case .Saturate, .Abs, .Floor, .Normalize:
		if v := b.values[args[0]]; v.op == o do return args[0]
	}
	v := Value{op = o, type = type, count = len(args)}
	copy(v.args[:], args)
	// The order makes no difference to these, so the same sum written the other way round is the same value.
	#partial switch o {
	case .Add, .Mul, .Min, .Max, .Dot: if v.args[0] > v.args[1] do v.args[0], v.args[1] = v.args[1], v.args[0]
	}
	return keep(b, v)
}

// The same as the shader does. Not `ok` for what has no answer, which is left to the shader, where it is guarded.
@(private)
evaluate :: proc(o: Op, size: int, k: [MAX_ARGS][4]f32) -> (r: [4]f32, ok: bool) {
	a, c, d := k[0], k[1], k[2]
	#partial switch o {
	case .Dot:       for i in 0 ..< size do r.x += a[i] * c[i]
	case .Length:    for i in 0 ..< size do r.x += a[i] * a[i]
		r.x = math.sqrt(r.x)
	case .Cross:     r.xyz = linalg.cross(a.xyz, c.xyz)
	case .Normalize:
		l: f32
		for i in 0 ..< size do l += a[i] * a[i]
		if l <= 0 do return
		r = a / math.sqrt(l)
	case .Greater:   r.x = a.x > c.x ? 1 : 0
	case .Select:    r = a.x != 0 ? c : d
	case:
		for i in 0 ..< size {
			x, y, z := a[i], c[i], d[i]
			#partial switch o {
			case .Add: r[i] = x + y
			case .Sub: r[i] = x - y
			case .Mul: r[i] = x * y
			case .Div: r[i] = safe_div(x, y)
			case .Min: r[i] = min(x, y)
			case .Max: r[i] = max(x, y)
			case .Pow: r[i] = math.pow(max(x, 0), y)
			case .Mod: r[i] = y == 0 ? 0 : x - y * math.floor(x / y)
			case .Step: r[i] = y >= x ? 1 : 0
			case .Sqrt: r[i] = math.sqrt(max(x, 0))
			case .Abs: r[i] = abs(x)
			case .Floor: r[i] = math.floor(x)
			case .Ceil: r[i] = math.ceil(x)
			case .Fract: r[i] = x - math.floor(x)
			case .Round: r[i] = math.floor(x + 0.5)
			case .Sign: r[i] = x > 0 ? 1 : x < 0 ? -1 : 0
			case .Saturate: r[i] = clamp(x, 0, 1)
			case .Sin: r[i] = math.sin(x)
			case .Cos: r[i] = math.cos(x)
			case .Exp: r[i] = math.exp(x)
			case .Log: r[i] = math.ln(max(x, 1e-30))
			case .Clamp: r[i] = min(max(x, y), z)
			case .Lerp: r[i] = x + (y - x) * z
			case .Smoothstep:
				t := clamp(safe_div(z - x, y - x), 0, 1)
				r[i] = t * t * (3 - 2 * t)
			case: return
			}
		}
	}
	for x in r do if math.is_nan(x) || math.is_inf(x) do return {}, false
	return r, true
}

@(private)
safe_div :: proc(x, y: f32) -> f32 {
	return x / (abs(y) < 1e-20 ? (y < 0 ? -1e-20 : 1e-20) : y)
}

// Brings values to the widest type among them, for nodes that take any.
same_type :: proc(b: ^Builder, ids: []Id) -> Type {
	type := Type.Number
	for id in ids {
		t := type_of_value(b, id)
		if t == .Look || t == .Surface || t == .Detail {
			complain(b, fmt.tprintf("cannot calculate with a %v", t))
			for &x in ids do x = number(b, 0)
			return .Number
		}
		if t == .Bump || size_of_type(t) > size_of_type(type) do type = t
	}
	for &id in ids {
		t := type_of_value(b, id)
		if t != type && t != .Number && t != .Bool && !converts(t, type) {
			complain(b, fmt.tprintf("%v and %v do not go together", t, type))
			id = constant(b, type, 0)
		} else do id = convert(b, id, type)
	}
	return type
}

// ---------------------------------------------------------------- from nodes to values

// What comes out of a pin of a node.
@(private)
build_output :: proc(b: ^Builder, node, pin: int) -> Slot {
	s := b.scope
	key := [2]int{node, pin}
	if slot, there := s.made[key]; there do return slot
	n := &s.graph.nodes[node]
	outer := b.node
	if s.above == nil do b.node = node
	defer b.node = outer
	if s.doing[{node, -1}] {
		complain(b, "this runs in a circle")
		return {NONE, -1}
	}
	s.doing[{node, -1}] = true
	defer delete_key(&s.doing, [2]int{node, -1})

	outs := make([]Slot, max(len(outputs_of(n)), 1), context.temp_allocator)
	for &o in outs do o = {NONE, -1}
	if n.def.kind == "Function" do build_function(b, n, node, pin, outs)
	else if n.def.build != nil do n.def.build(b, n, outs)
	else do build_plain(b, n, outs)
	for o, i in outs do if o.id >= 0 || o.surface >= 0 do s.made[{node, i}] = o
	if outs[pin].id < 0 && outs[pin].surface < 0 && len(b.problems) == 0 do complain(b, "this has no result")
	return outs[pin]
}

@(private)
pin_of :: proc(n: ^Node, name: string) -> int {
	for p, i in n.def.inputs do if p.name == name do return i
	fmt.panicf("material: %s has no pin %s", n.def.kind, name)
}

linked :: proc(n: ^Node, name: string) -> bool {
	return n.inputs[pin_of(n, name)].from >= 0
}

// The value of an input, in the type of the pin.
@(private)
get_pin :: proc(b: ^Builder, n: ^Node, pin: Pin, index: int) -> Id {
	p := n.inputs[index]
	if p.from >= 0 {
		slot := build_output(b, p.from, p.pin)
		if slot.surface >= 0 {
			complain(b, "a whole surface does not fit here", index)
			return constant(b, pin.type == .None ? .Number : pin.type, 0)
		}
		if slot.id < 0 do return constant(b, pin.type == .None || pin.type == .Look ? .Number : pin.type, 0)
		if pin.type != .None && !converts(b.values[slot.id].type, pin.type) {
			complain(b, fmt.tprintf("%v does not turn into %v by itself", b.values[slot.id].type, pin.type), index)
			return pin.type == .Look ? call(b, "look_flat", input(b, .UV)) : constant(b, pin.type, 0)
		}
		return convert(b, slot.id, pin.type)
	}
	if !p.given && pin.source != .None do return convert(b, input(b, pin.source), pin.type)
	if pin.type == .Look do return call(b, "look_flat", input(b, .UV))
	type := pin.type
	if type == .None {
		types := [5]Type{.Number, .Number, .Vec2, .Vec3, .Vec4}
		type = p.given ? types[clamp(p.count, 0, 4)] : .Number
	}
	return constant(b, type, p.given ? p.value : pin.usual)
}

get :: proc(b: ^Builder, n: ^Node, name: string) -> Id {
	i := pin_of(n, name)
	return get_pin(b, n, n.def.inputs[i], i)
}

@(private)
get_surface :: proc(b: ^Builder, n: ^Node, name: string) -> Surface {
	p := n.inputs[pin_of(n, name)]
	if p.from >= 0 {
		slot := build_output(b, p.from, p.pin)
		if slot.surface >= 0 do return b.surfaces[slot.surface]
		if slot.id >= 0 do complain(b, "this needs a surface", pin_of(n, name))
	}
	return usual_surface(b)
}

usual_surface :: proc(b: ^Builder) -> (s: Surface) {
	for a in Attribute do s[a] = constant(b, ATTRIBUTES[a].type, ATTRIBUTES[a].usual)
	return
}

@(private)
put_surface :: proc(b: ^Builder, s: Surface) -> Slot {
	append(&b.surfaces, s)
	return {NONE, len(b.surfaces) - 1}
}

// Nodes that are one operation or one function of the library need no code of their own.
@(private)
build_plain :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	args := make([]Id, len(n.def.inputs), context.temp_allocator)
	for p, i in n.def.inputs do args[i] = get_pin(b, n, p, i)
	result: Id
	if n.def.call != "" do result = call(b, n.def.call, ..args)
	else {
		any_type := make([dynamic]Id, context.temp_allocator)
		for p, i in n.def.inputs do if p.type == .None do append(&any_type, args[i])
		if len(any_type) > 0 {
			same_type(b, any_type[:])
			k := 0
			for p, i in n.def.inputs do if p.type == .None {
				args[i] = any_type[k]
				k += 1
			}
		}
		result = op(b, n.def.op, ..args)
	}
	for o, i in n.def.outputs do outs[i].id = o.part != "" ? member(b, result, o.part, o.type) : result
}

// Goes on inside the graph of a function; its inputs come from the node outside.
@(private)
build_function :: proc(b: ^Builder, n: ^Node, node, pin: int, outs: []Slot) {
	if n.function == nil {
		complain(b, "the function is missing")
		return
	}
	depth := 0
	for s := b.scope; s != nil; s = s.above do depth += 1
	if depth > 16 {
		complain(b, "functions inside functions, too deep")
		return
	}
	// The same call keeps its scope, so what two of its results share exists once.
	scope: ^Scope
	key := [2]int{node, -2}
	if kept, there := b.scope.made[key]; there do scope = (^Scope)(uintptr(kept.surface))
	else {
		context.allocator = context.temp_allocator
		scope = new(Scope)
		scope.graph, scope.above, scope.call = n.function, b.scope, node
		scope.made, scope.doing = make(map[[2]int]Slot), make(map[[2]int]bool)
		b.scope.made[key] = {NONE, int(uintptr(scope))}
	}
	wanted := outputs_of(n)[pin].name
	inner := find_node(n.function, wanted)
	outer := b.scope
	b.scope = scope
	defer b.scope = outer
	outs[pin] = build_output(b, inner, 0)
}

// Inside a function: what flows into one of its inputs.
@(private)
build_function_input :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	s := b.scope
	type := type_setting(n)
	if s.above == nil { // the function is looked at by itself
		if type == .Surface do outs[0] = put_surface(b, usual_surface(b))
		else if type == .Look do outs[0].id = call(b, "look_flat", input(b, .UV))
		else do outs[0].id = constant(b, type, n.inputs[0].given ? n.inputs[0].value : 0)
		return
	}
	outside := &s.above.graph.nodes[s.call]
	for pin, i in pins_of(outside) do if pin.name == n.name {
		p := outside.inputs[i]
		b.scope = s.above
		defer b.scope = s
		if type == .Surface {
			if p.from >= 0 {
				outs[0] = build_output(b, p.from, p.pin)
				if outs[0].surface < 0 do complain(b, "this needs a surface", i)
			}
			if outs[0].surface < 0 do outs[0] = put_surface(b, usual_surface(b))
		} else do outs[0].id = get_pin(b, outside, pin, i)
	}
}

@(private)
build_function_output :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	type := type_setting(n)
	if type == .Surface do outs[0] = put_surface(b, get_surface(b, n, "Value"))
	else {
		id := get(b, n, "Value")
		if t := type_of_value(b, id); !converts(t, type) {
			complain(b, fmt.tprintf("%v does not turn into %v by itself", t, type), 0)
			id = number(b, 0)
		}
		outs[0].id = convert(b, id, type)
	}
}

// Number of a parameter; the same name is the same parameter wherever it stands.
@(private)
need_parameter :: proc(b: ^Builder, p: Parameter) -> int {
	for &q, i in b.parameters do if q.name == p.name && q.kind == p.kind {
		if q.type != p.type || q.path != p.path do complain(b, fmt.tprintf("\"%s\" stands for two different things", p.name))
		return i
	}
	for q in b.parameters do if q.name == p.name do complain(b, fmt.tprintf("\"%s\" stands for two different things", p.name))
	append(&b.parameters, p)
	return len(b.parameters) - 1
}

@(private)
parameter_value :: proc(b: ^Builder, p: Parameter) -> Id {
	if p.name == "" do complain(b, "a parameter needs a name")
	return keep(b, {op = .Parameter, type = p.type, index = need_parameter(b, p)})
}

// The properties of the material, for one stage. Only those in `wanted` are built.
build_surface :: proc(b: ^Builder, stage: Stage, wanted: bit_set[Attribute]) -> (s: Surface) {
	b.stage = stage
	for &id in s do id = NONE
	g := b.scope.graph
	at := output_node(g)
	if at < 0 {
		append(&b.problems, Problem{-1, -1, "there is no Output node"})
		return
	}
	n := &g.nodes[at]
	b.node = at
	// Values may be shared between stages, but a complaint of one stage must not hide behind the other.
	clear(&b.scope.made)
	whole := n.inputs[pin_of(n, "Surface")].from >= 0
	below: Surface
	if whole do below = get_surface(b, n, "Surface")
	for a in Attribute do if a in wanted {
		i := pin_of(n, ATTRIBUTES[a].name)
		p := n.inputs[i]
		s[a] = whole && p.from < 0 && !p.given ? below[a] : get_pin(b, n, n.def.inputs[i], i)
	}
	return
}

// Puts the parameters into registers of four numbers: large ones first, then by name, so the place of a node or the
// order of a file changes nothing. Returns how many registers there are.
lay_out :: proc(parameters: []Parameter) -> (registers: int) {
	order := make([dynamic]^Parameter, context.temp_allocator)
	for &p in parameters do if p.used && p.kind != .Shared do append(&order, &p)
	slice.sort_by(order[:], proc(a, b: ^Parameter) -> bool {
		x, y := size_of_type(a.type), size_of_type(b.type)
		return x != y ? x > y : a.name < b.name
	})
	free := make([dynamic]int, context.temp_allocator) // numbers taken in each register
	for p in order {
		size, at := size_of_type(p.type), -1
		for taken, i in free do if at < 0 && taken + size <= 4 do at = i
		if at < 0 {
			append(&free, 0)
			at = len(free) - 1
		}
		p.register, p.first = at, free[at]
		free[at] += size
	}
	return len(free)
}
