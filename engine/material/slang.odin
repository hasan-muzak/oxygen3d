package material

import "core:fmt"
import "core:slice"
import "core:strings"

// From values to Slang.
//
// Three functions come out of a material: where its points move, what is there at all, and what the surface is. Each
// holds only what it needs, so shadows of a solid material that stands still need no shader of their own.

SHARED_REGISTERS :: 16 // at the beginning of the buffer of parameters; see shared.json

// What a shader is for.
Pass :: enum u8 {
	Solid,   // into the G-buffer
	Moving,  // the same, and writes how it moved
	Side,    // for mirrors and probes
	Shadow,
	Glass,   // over the finished light; only for the model of that name
	Preview, // lit in one go, for the editor
	Decal,   // over what is in the G-buffer already; only for the model of that name
	Wish,    // draws nothing: notes which pages of pictures are seen; see engine/render/textures.odin
	// The same for the members of a crowd, whose places are on the GPU. Those that fade change from one level of detail
	// to another.
	Crowd_Solid,
	Crowd_Moving,
	Crowd_Fading,
	Crowd_Moving_Fading,
	Crowd_Side,
	Crowd_Shadow,
	Crowd_Wish,
}

// What a pass is for something single, and what a crowd adds to it.
plain_pass :: proc(pass: Pass) -> (plain: Pass, crowd, fading: bool) {
	#partial switch pass {
	case .Crowd_Solid:         return .Solid, true, false
	case .Crowd_Moving:        return .Moving, true, false
	case .Crowd_Fading:        return .Solid, true, true
	case .Crowd_Moving_Fading: return .Moving, true, true
	case .Crowd_Side:          return .Side, true, false
	case .Crowd_Shadow:        return .Shadow, true, false
	case .Crowd_Wish:          return .Wish, true, false
	}
	return pass, false, false
}

// Where a line of generated code comes from.
Origin :: struct {
	line, node: int,
}

Code :: struct {
	offset, opacity, surface: string, // bodies of the functions
	origins:                  []Origin, // of the lines of `surface`
	reads:                    int, // of pictures per pixel, at most
	work:                     int, // roughly, in additions; not a measurement
	values:                   int,
}

// All that is known about a material once its graph is understood. The code still lacks what a pass adds.
Compiled :: struct {
	model:      Model,
	cutoff:     f32,
	thin:       bool, // without thickness, so its back is lit through
	masked:     bool, // parts of it are not there
	moves:      bool, // changes the places of its points
	special:    bool, // needs more room between the passes than colour, normal and roughness
	parameters: []Parameter, // that are in use, sorted by name
	registers:  int,
	switches:   []Parameter, // static ones it knows
	code:       [Level]Code,
}

// Everything lives in the allocator of the context; problems in the temporary one. The result is of no use when there
// are any.
compile_graph :: proc(g: ^Graph, shared: []Parameter = nil, switches: map[string]bool = nil, quality := 2) -> (c: Compiled, problems: []Problem) {
	builders: [Level]^Builder
	moved, seen: [Level]Surface
	all := make([dynamic]Parameter, context.temp_allocator)
	found := make([dynamic]Problem, context.temp_allocator)
	check_circles(g, &found)
	if len(found) > 0 do return c, found[:]
	for level in Level {
		b := make_builder(g, level, quality)
		builders[level] = b
		b.shared = shared
		for name, on in switches do b.switches[name] = on
		moved[level] = build_surface(b, .Vertex, {.World_Offset})
		seen[level] = build_surface(b, .Fragment, ~bit_set[Attribute]{.World_Offset})
		problem: for p in b.problems {
			for q in found do if q.node == p.node && q.text == p.text do continue problem
			append(&found, p)
		}
	}
	if len(found) > 0 do return c, found[:]

	out := &g.nodes[output_node(g)]
	for m in Model do if fmt.tprint(m) == setting(out, "Model") do c.model = m
	c.cutoff, c.thin = setting_number(out, "Cutoff"), setting(out, "Thin") == "true"

	// Both versions read the same registers, so a body needs only one set of numbers.
	reached: [Level][]bool
	for level in Level {
		b := builders[level]
		reached[level] = make([]bool, len(b.values), context.temp_allocator)
		mark(b, moved[level][.World_Offset], reached[level])
		for a in Attribute do if a != .World_Offset && matters(c.model, a) do mark(b, seen[level][a], reached[level])
		for v, i in b.values do if v.op == .Parameter && reached[level][i] {
			p := b.parameters[v.index]
			known := false
			for q in all do known ||= q.name == p.name && q.kind == p.kind
			if !known {
				p.used = true
				append(&all, p)
			}
		}
	}
	slice.sort_by(all[:], proc(a, b: Parameter) -> bool { return a.name < b.name })
	c.registers = lay_out(all[:])
	for &b in builders do for &p in b.parameters do for q in all {
		if q.name == p.name && q.kind == p.kind do p.register, p.first = q.register, q.first
	}
	c.parameters = make([]Parameter, len(all))
	for p, i in all do c.parameters[i] = clone_parameter(p)
	c.switches = make([]Parameter, len(builders[.Near].known_switches))
	for p, i in builders[.Near].known_switches do c.switches[i] = clone_parameter(p)

	for level in Level {
		b := builders[level]
		s := &seen[level]
		still := all_are(b, moved[level][.World_Offset], 0)
		solid := false
		if k, ok := is_constant(b, s[.Opacity]); ok do solid = k.x >= (c.model == .Decal ? 1 : c.cutoff)
		c.moves ||= !still
		c.masked ||= !solid
		usual, fixed := is_constant(b, s[.Specular])
		c.special ||= c.model != .Glass && c.model != .Decal && (c.model not_in bit_set[Model]{.Standard, .Leaf} || !fixed || usual.x != 0.5 || !all_are(b, s[.Emissive], 0))
	}
	for level in Level do c.code[level] = generate(builders[level], c.model, moved[level][.World_Offset], seen[level])
	return
}

destroy_compiled :: proc(c: ^Compiled) {
	for list in ([2][]Parameter{c.parameters, c.switches}) {
		for p in list {
			delete(p.name)
			delete(p.group)
			delete(p.path)
		}
		delete(list)
	}
	for code in c.code {
		delete(code.offset)
		delete(code.opacity)
		delete(code.surface)
		delete(code.origins)
	}
	c^ = {}
}

@(private)
clone_parameter :: proc(p: Parameter) -> Parameter {
	p := p
	p.name, p.group, p.path = strings.clone(p.name), strings.clone(p.group), strings.clone(p.path)
	return p
}

// Circles anywhere in the graph, also where nothing leads to the output.
@(private)
check_circles :: proc(g: ^Graph, found: ^[dynamic]Problem) {
	state := make([]u8, len(g.nodes), context.temp_allocator) // 1 on the way, 2 done
	walk :: proc(g: ^Graph, node: int, state: []u8, found: ^[dynamic]Problem) {
		state[node] = 1
		for p, i in g.nodes[node].inputs do if p.from >= 0 {
			if state[p.from] == 1 do append(found, Problem{node, i, "this runs in a circle"})
			else if state[p.from] == 0 do walk(g, p.from, state, found)
		}
		state[node] = 2
	}
	for _, i in g.nodes do if state[i] == 0 do walk(g, i, state, found)
}

// Properties that the formulas of a model do not look at are left out of its shader.
@(private)
matters :: proc(m: Model, a: Attribute) -> bool {
	#partial switch a {
	case .Height: return false // only for mixing
	case .Clear_Coat, .Clear_Coat_Roughness:  return m == .Clear_Coat
	case .Anisotropy, .Anisotropy_Angle:      return m == .Anisotropic
	case .Sheen_Color, .Sheen_Roughness:      return m == .Cloth
	case .Subsurface_Color:                   return m == .Subsurface
	case .Thickness:                          return m == .Subsurface || m == .Glass
	case .Metallic, .Occlusion:               return m != .Glass && m != .Unlit
	case .Opacity, .Emissive:                 return true
	}
	return m != .Unlit
}

@(private)
mark :: proc(b: ^Builder, id: Id, reached: []bool) {
	if id < 0 || reached[id] do return
	reached[id] = true
	v := b.values[id]
	for a in v.args[:v.count] do mark(b, a, reached)
}

TYPE_NAMES := [Type]string {
	.None = "float", .Bool = "bool", .Number = "float", .Vec2 = "float2", .Vec3 = "float3", .Vec4 = "float4",
	.Bump = "float3", .Look = "Look", .Surface = "", .Detail = "Detail",
}

@(private)
Writer :: struct {
	out:     strings.Builder,
	names:   []int, // of each value that has a line, or -1
	next:    int,
	line:    int,
	origins: [dynamic]Origin,
	stage:   Stage,
}

@(private)
generate :: proc(b: ^Builder, model: Model, offset: Id, s: Surface) -> (c: Code) {
	counted := make([]bool, len(b.values), context.temp_allocator)
	{
		w := make_writer(b, .Vertex)
		write_values(b, &w, {offset}, counted)
		fmt.sbprintf(&w.out, "    return %s;\n", text_of(b, &w, offset))
		c.offset = strings.to_string(w.out)
		delete(w.origins)
	}
	{
		w := make_writer(b, .Fragment)
		write_values(b, &w, {s[.Opacity]}, counted)
		fmt.sbprintf(&w.out, "    return %s;\n", text_of(b, &w, s[.Opacity]))
		c.opacity = strings.to_string(w.out)
		delete(w.origins)
	}
	w := make_writer(b, .Fragment)
	roots: [dynamic; len(Attribute)]Id
	for a in Attribute do if a != .World_Offset && a != .Opacity && matters(model, a) do append(&roots, s[a])
	write_values(b, &w, roots[:], counted)
	strings.write_string(&w.out, "    Material_Out o = usual_surface();\n")
	w.line += 1
	for a in Attribute do if a != .World_Offset && a != .Opacity && matters(model, a) {
		if k, ok := is_constant(b, s[a]); ok && k == ATTRIBUTES[a].usual do continue
		fmt.sbprintf(&w.out, "    o.%s = %s;\n", strings.to_lower(ATTRIBUTES[a].name, context.temp_allocator), text_of(b, &w, s[a]))
		w.line += 1
	}
	strings.write_string(&w.out, "    return o;\n")
	c.surface, c.origins = strings.to_string(w.out), w.origins[:]
	for yes, i in counted do if yes {
		v := b.values[i]
		c.values += 1
		if v.op == .Call {
			info := CALLS[v.index]
			// The third argument of these is how many layers they draw, and the work is that of one.
			layered := info.name == "fractal_noise" || info.name == "ridged_noise"
			c.work += info.work * (layered ? int(b.values[v.args[2]].k.x) : 1)
			c.reads += info.extra
			if strings.has_prefix(info.name, "read_") || info.name == "look_sharpen" do c.reads += taps_of(b, v.args[0])
		} else if v.op != .Constant && v.op != .Input && v.op != .Parameter do c.work += max(size_of_type(v.type), 1)
	}
	return
}

@(private)
make_writer :: proc(b: ^Builder, stage: Stage) -> (w: Writer) {
	w.out = strings.builder_make()
	w.names = make([]int, len(b.values), context.temp_allocator)
	for &n in w.names do n = -1
	w.stage = stage
	w.origins = make([dynamic]Origin)
	return
}

// One line for each value that the roots need, in the order in which they were asked for. That order and the names
// follow from the graph as it hangs together, not from how it is stored.
@(private)
write_values :: proc(b: ^Builder, w: ^Writer, roots: []Id, counted: []bool) {
	reached := make([]bool, len(b.values), context.temp_allocator)
	for r in roots do mark(b, r, reached)
	for v, i in b.values {
		if !reached[i] do continue
		counted[i] = true
		#partial switch v.op {
		case .Constant, .Input, .Parameter, .Member, .Splat: continue // written where they are used
		}
		text := expression(b, w, v)
		w.names[i] = w.next
		w.next += 1
		fmt.sbprintf(&w.out, "    %s v%d = %s;\n", TYPE_NAMES[v.type], w.names[i], text)
		append(&w.origins, Origin{w.line, b.origin[i]})
		w.line += 1
	}
}

// A value where it is used: its name, or itself if that is short.
@(private)
text_of :: proc(b: ^Builder, w: ^Writer, id: Id) -> string {
	v := b.values[id]
	if w.names[id] >= 0 do return fmt.tprintf("v%d", w.names[id])
	#partial switch v.op {
	case .Constant:
		if v.type == .Bool do return v.k.x != 0 ? "true" : "false"
		if size_of_type(v.type) == 1 do return number_text(v.k.x)
		parts := make([]string, size_of_type(v.type), context.temp_allocator)
		for &p, i in parts do p = number_text(v.k[i])
		return fmt.tprintf("%s(%s)", TYPE_NAMES[v.type], strings.join(parts, ", ", context.temp_allocator))
	case .Input: return INPUTS[Input_Kind(v.index)].code
	case .Parameter:
		p := b.parameters[v.index]
		if p.kind == .Shared do return fmt.tprintf("numbers[%d]", p.register)
		size := size_of_type(p.type)
		if size == 4 do return fmt.tprintf("numbers[m.first + %d]", p.register)
		return fmt.tprintf("numbers[m.first + %d].%s", p.register, XYZW[p.first:p.first + size])
	case .Member: return fmt.tprintf("%s%s", text_of(b, w, v.args[0]), v.part)
	case .Splat:  return fmt.tprintf("%s(%s)", TYPE_NAMES[v.type], text_of(b, w, v.args[0]))
	}
	return expression(b, w, v)
}

// The shortest text that reads back as the same number, always with a point, so that it is never whole.
@(private)
number_text :: proc(x: f32) -> string {
	s := fmt.tprintf("%v", x)
	if !strings.contains_any(s, ".e") do s = fmt.tprintf("%s.0", s)
	return x < 0 ? fmt.tprintf("(%s)", s) : s
}

@(private)
expression :: proc(b: ^Builder, w: ^Writer, v: Value) -> string {
	v := v
	a: [MAX_ARGS]string
	for id, i in v.args[:v.count] do a[i] = text_of(b, w, id)
	switch v.op {
	case .Constant, .Input, .Parameter, .Member, .Splat: panic("material: these are written where they are used")
	case .Call:
		c := CALLS[v.index]
		parts := make([dynamic]string, context.temp_allocator)
		if c.context_ do append(&parts, "m")
		append(&parts, a[0])
		if c.gradients {
			// While points are moved there are no neighbours to compare with.
			t := TYPE_NAMES[b.values[v.args[0]].type]
			if w.stage == .Vertex do append(&parts, fmt.tprintf("%s(0)", t), fmt.tprintf("%s(0)", t))
			else do append(&parts, fmt.tprintf("STEP_X(%s)", a[0]), fmt.tprintf("STEP_Y(%s)", a[0]))
		}
		append(&parts, ..a[1:v.count])
		return fmt.tprintf("%s(%s)", c.name, strings.join(parts[:], ", ", context.temp_allocator))
	case .Join:       return fmt.tprintf("%s(%s)", TYPE_NAMES[v.type], strings.join(a[:v.count], ", ", context.temp_allocator))
	case .Select:     return fmt.tprintf("select(%s, %s, %s)", a[0], a[1], a[2])
	case .Greater:    return fmt.tprintf("%s > %s", a[0], a[1])
	case .Add:        return fmt.tprintf("%s + %s", a[0], a[1])
	case .Sub:        return fmt.tprintf("%s - %s", a[0], a[1])
	case .Mul:        return fmt.tprintf("%s * %s", a[0], a[1])
	case .Div:        return fmt.tprintf("safe_div(%s, %s)", a[0], a[1])
	case .Min:        return fmt.tprintf("min(%s, %s)", a[0], a[1])
	case .Max:        return fmt.tprintf("max(%s, %s)", a[0], a[1])
	case .Pow:        return fmt.tprintf("pow(max(%s, 0), %s)", a[0], a[1])
	case .Mod:        return fmt.tprintf("safe_mod(%s, %s)", a[0], a[1])
	case .Step:       return fmt.tprintf("step(%s, %s)", a[0], a[1])
	case .Sqrt:       return fmt.tprintf("sqrt(max(%s, 0))", a[0])
	case .Abs:        return fmt.tprintf("abs(%s)", a[0])
	case .Floor:      return fmt.tprintf("floor(%s)", a[0])
	case .Ceil:       return fmt.tprintf("ceil(%s)", a[0])
	case .Fract:      return fmt.tprintf("frac(%s)", a[0])
	case .Round:      return fmt.tprintf("floor(%s + 0.5)", a[0])
	case .Sign:       return fmt.tprintf("sign(%s)", a[0])
	case .Saturate:   return fmt.tprintf("saturate(%s)", a[0])
	case .Sin:        return fmt.tprintf("sin(%s)", a[0])
	case .Cos:        return fmt.tprintf("cos(%s)", a[0])
	case .Exp:        return fmt.tprintf("exp(%s)", a[0])
	case .Log:        return fmt.tprintf("log(max(%s, 1e-30))", a[0])
	case .Clamp:      return fmt.tprintf("min(max(%s, %s), %s)", a[0], a[1], a[2])
	case .Lerp:       return fmt.tprintf("lerp(%s, %s, %s)", a[0], a[1], a[2])
	case .Smoothstep: return fmt.tprintf("soft_step(%s, %s, %s)", a[0], a[1], a[2])
	case .Dot:        return b.values[v.args[0]].type == .Number ? fmt.tprintf("%s * %s", a[0], a[1]) : fmt.tprintf("dot(%s, %s)", a[0], a[1])
	case .Cross:      return fmt.tprintf("cross(%s, %s)", a[0], a[1])
	case .Length:     return b.values[v.args[0]].type == .Number ? fmt.tprintf("abs(%s)", a[0]) : fmt.tprintf("length(%s)", a[0])
	case .Normalize:  return b.values[v.args[0]].type == .Number ? fmt.tprintf("sign(%s)", a[0]) : fmt.tprintf("safe_normalize(%s)", a[0])
	}
	return ""
}

// Whether a pass needs a shader of the material. Shadows of a whole and stiff one do not.
has_pictures :: proc(c: ^Compiled) -> bool {
	for p in c.parameters do if p.kind != .Number && p.kind != .Shared do return true
	return false
}

needs_shader :: proc(c: ^Compiled, for_pass: Pass) -> bool {
	pass, _, _ := plain_pass(for_pass)
	if c.model == .Glass do return pass == .Glass || pass == .Preview
	if c.model == .Decal do return pass == .Decal || pass == .Preview
	if pass == .Glass || pass == .Decal do return false
	if pass == .Wish do return has_pictures(c)
	return pass != .Shadow || c.masked || c.moves
}

// The whole file for one pass, in the allocator of the context. `first_line` is where the code of the surface begins,
// counted from 1, or 0 if it is not in there.
shader_text :: proc(c: ^Compiled, level: Level, for_pass: Pass) -> (text: string, first_line: int) {
	b := strings.builder_make()
	code := &c.code[level]
	pass, crowd, fading := plain_pass(for_pass)
	// Mirrors and probes light everything the plain way.
	special := c.special && (pass == .Solid || pass == .Moving)
	fmt.sbprintf(&b, "// Made by engine/material; do not edit.\n#define MATERIAL 1\n#define MASKED %d\n#define BENDS %d\n#define MODEL %d\n#define THIN %d\n#define SPECIAL %d\n",
		int(c.masked), int(c.moves), int(c.model), int(c.thin), int(special))
	fmt.sbprintf(&b, "#define SHADOW %d\n#define MOVING %d\n#define SIDE %d\n#define PREVIEW %d\n#define GLASS %d\n#define DECAL %d\n#define WISH %d\n",
		int(pass == .Shadow), int(pass == .Moving), int(pass == .Side), int(pass == .Preview), int(pass == .Glass), int(pass == .Decal), int(pass == .Wish))
	fmt.sbprintf(&b, "#define CROWD %d\n#define FADE %d\n", int(crowd), int(fading))
	fmt.sbprintf(&b, "static const float CUTOFF = %s;\n", number_text(c.cutoff))
	// First the one that declares what is bound, since the order of that counts.
	strings.write_string(&b, "#include \"things.slang\"\n")
	if c.moves do fmt.sbprintf(&b, "\nfloat3 material_offset(Material_In m) {{\n%s}}\n", code.offset)
	if c.masked do fmt.sbprintf(&b, "\nfloat material_opacity(Material_In m) {{\n%s}}\n", code.opacity)
	if pass != .Shadow {
		strings.write_string(&b, "\nMaterial_Out material_surface(Material_In m) {\n")
		first_line = strings.count(strings.to_string(b), "\n") + 1
		fmt.sbprintf(&b, "%s}\n", code.surface)
	}
	return strings.to_string(b), first_line
}
