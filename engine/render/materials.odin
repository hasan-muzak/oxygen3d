package render

import "../gpu"
import "../material"
import "../profile"
import "../texture"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Materials of things, on the GPU. engine/material knows what they are; here are their shaders, their numbers and their
// pictures.
//
// Nothing in here waits. A shader is made on another thread the first time something in view needs it; until then the
// body is drawn in its plain colour, or with the last shader that worked. The same holds for pictures.

MAX_REGISTERS :: 16_384 // of four numbers each, for all materials together
@(private)
NUMBER_COPIES :: gpu.FRAMES_IN_FLIGHT + 1
@(private)
PICTURE_SIZE :: LAYER_TEXTURE
@(private)
MAX_TABLE :: 4096 // materials that members of a crowd may have: where their registers begin follows after all registers
FALLBACK_LAYERS :: 2 // grey, and flat with some roughness; for pictures that are not there

// One shader of the GPU, for one way to draw. Materials with the same code share it.
@(private)
Pipe :: struct {
	pipeline:  gpu.Render_Pipeline,
	done:      bool,
	problem:   string,
	cached:    bool,
	seconds:   f64, // that slangc took
	finishing: f64, // that Metal took
}

// What came out of a graph, and which shaders have been asked for.
Shader_Version :: struct {
	using compiled: material.Compiled,
	keys:  [material.Level][material.Pass]material.Key,
	asked: [material.Level][material.Pass]bool,
}

// All materials that share a graph and its switches.
Shader_Group :: struct {
	master:   int, // number of the material with the graph
	tag:      string, // of the switches
	shown:    ^Shader_Version, // in use, always one that works, or nil
	next:     ^Shader_Version, // takes its place once all its shaders are there
	used:     [material.Level][material.Pass]bool, // what something asked for so far
	problem:  string, // why the newest version is not in use; empty if it is
	node:     int, // of the graph that the problem is about, or -1
	far_size: f32, // bodies that cover less of the picture's height use the shader for Far. The GPU may choose by this, too.
	users:    int,
}

@(private)
Material_State :: struct {
	group:   int, // that its numbers are laid out for, or -1
	wanted:  int, // that it goes over to
	first:   int, // register
	version: int, // of the material, that was looked at last
	written: bool,
}

Picture_State :: enum u8 {
	Waiting,
	Loaded, // in the memory of the CPU
	Copied, // on the GPU, without its smaller copies
	Ready,
	Missing,
}

Material_Picture :: struct {
	path:    string,
	kind:    material.Parameter_Kind,
	layer:   int,
	state:   Picture_State,
	changed: time.Time, // of its files
	problem: string,
	pixels:  [2][]byte,
}

// Must match Material_World in shaders/things.slang.
@(private)
Material_World :: struct {
	time, weather, air, wind, wind_before: [4]f32,
}

// Owned by the app, like Things. Destroy it after the renderers that show it.
Materials :: struct {
	set:        material.Set,
	compiler:   material.Compiler,
	groups:     [dynamic]Shader_Group,
	pipes:      map[material.Key]Pipe,
	states:     [dynamic]Material_State, // as set.materials
	values:     [][4]f32,
	buffers:    [NUMBER_COPIES]gpu.Buffer,
	dirty:      [NUMBER_COPIES][2]int, // registers that a copy lacks: from, to
	now:        int, // copy of this frame
	registers:  int, // in use
	repack:     bool,
	quality:    int, // 0 low to 3 ultra, for graphs that ask
	textures:   gpu.Texture,
	pages:      ^Textures, // of pictures, unless `whole`
	own_pages:  bool, // closed together with the materials
	whole:      bool, // pictures lie in memory with all their pixels, in `textures`; as it was before there were pages
	pictures:   [dynamic]Material_Picture, // with `whole`
	layers:     int, // in use
	plain_ready: bool,
	loader:     ^thread.Thread,
	guard:      sync.Mutex, // for the state and pixels of pictures
	wake:       sync.Cond,
	quit:       bool,
	watching:   bool, // files are looked at twice a second and read again when they change
	looked:     f64,
	files:      map[string]time.Time,
	errors:     int, // grows with every new problem
	world:      gpu.Buffer_Slice, // of this frame
	numbered:   int, // bodies that got a number so far
}

// `problem` is empty on success and lives in the temporary allocator. `m` must not move afterwards. With `textures` their
// pictures lie in the same pages as those of the ground; they must be closed later than these materials.
open_materials :: proc(m: ^Materials, folder: string, shaders := "shaders", cache := "build/materials", pages := DEFAULT_TEXTURES, whole := false, textures: ^Textures = nil) -> (problem: string) {
	defer if problem != "" do close_materials(m)
	m.whole = whole
	if problem = material.open_set(&m.set, folder); problem != "" do return
	m.compiler.finish, m.compiler.data = finish_pipe, m
	if problem = material.start_compiler(&m.compiler, shaders, cache); problem != "" do return
	m.values = make([][4]f32, MAX_REGISTERS + MAX_TABLE / 4)
	for &b in m.buffers do b = gpu.create_buffer("material numbers", (MAX_REGISTERS + MAX_TABLE / 4) * size_of([4]f32), true)
	m.quality, m.repack = 2, true
	m.registers = material.SHARED_REGISTERS
	for p, i in m.set.shared do m.values[i] = p.usual
	touch_registers(m, 0, material.SHARED_REGISTERS)
	if whole {
		grow_pictures(m, 16)
		m.loader = thread.create_and_start_with_data(m, load_pictures, context)
	} else if textures != nil do m.pages = textures
	else {
		m.pages, m.own_pages = new(Textures), true
		open_textures(m.pages, pages)
	}
	return
}

close_materials :: proc(m: ^Materials) {
	gpu.wait_idle()
	if m.loader != nil {
		sync.lock(&m.guard)
		m.quit = true
		sync.unlock(&m.guard)
		sync.cond_signal(&m.wake)
		thread.join(m.loader)
		thread.destroy(m.loader)
	}
	if len(m.compiler.threads) > 0 {
		// What is still on its way holds a pipeline when it is done.
		for material.busy(&m.compiler) > 0 {
			take_pipes(m)
			for key, p in m.pipes do if !p.done do material.cancel(&m.compiler, key)
			time.sleep(time.Millisecond)
		}
		take_pipes(m)
	}
	material.stop_compiler(&m.compiler)
	for _, &p in m.pipes {
		gpu.destroy_render_pipeline(&p.pipeline)
		delete(p.problem)
	}
	delete(m.pipes)
	for &g in m.groups {
		free_version(g.shown)
		free_version(g.next)
		delete(g.tag)
		delete(g.problem)
	}
	delete(m.groups)
	delete(m.states)
	delete(m.values)
	for &b in m.buffers do gpu.destroy_buffer(&b)
	gpu.destroy_texture(&m.textures)
	if m.own_pages {
		close_textures(m.pages)
		free(m.pages)
	}
	for p in m.pictures {
		delete(p.path)
		delete(p.problem)
		for x in p.pixels do delete(x)
	}
	delete(m.pictures)
	for name in m.files do delete(name)
	delete(m.files)
	material.destroy_set(&m.set)
	m^ = {}
}

@(private)
texture_kind :: proc(kind: material.Parameter_Kind) -> texture.Kind {
	return kind == .Pictures ? .Folder : kind == .Picture ? .Picture : .Data
}

// What went wrong with pictures, in the temporary allocator.
picture_problems :: proc(m: ^Materials) -> []string {
	all := make([dynamic]string, context.temp_allocator)
	for p in m.pictures do if p.problem != "" do append(&all, p.problem)
	if m.pages == nil do return all[:]
	sync.guard(&m.pages.guard)
	for p in m.pages.pictures do if p.problem != "" do append(&all, strings.clone(p.problem, context.temp_allocator))
	return all[:]
}

// What shaders of materials have bound after their own buffers, in the order of shaders/things.slang.
@(private)
bind_materials :: proc(m: ^Materials, to: ^[dynamic; $N]gpu.Buffer_Slice) {
	append(to, gpu.Buffer_Slice{buffer = m.buffers[m.now]}, m.world)
	if !m.whole do bind_pages(m.pages, to)
}

// The pictures, and `more` after them. In the temporary allocator.
@(private)
material_textures :: proc(m: ^Materials, more: ..gpu.Texture) -> []gpu.Texture {
	all := make([dynamic]gpu.Texture, context.temp_allocator)
	if m.whole do append(&all, m.textures)
	else do append(&all, ..m.pages.pools[:])
	append(&all, ..more)
	return all[:]
}

@(private)
material_sampler :: proc(m: ^Materials, r: ^Renderer) -> gpu.Sampler { return m.whole ? r.tiling : m.pages.sampler }

@(private)
free_version :: proc(v: ^Shader_Version) {
	if v == nil do return
	material.destroy_compiled(&v.compiled)
	free(v)
}

// Its number for Body.material, which stays the same as long as the materials are open.
use_material :: proc(m: ^Materials, name: string) -> (number: int, problem: string) {
	n: int
	if n, problem = material.need_material(&m.set, name); problem != "" do return 0, problem
	return n + 1, ""
}

// Whether shaders or pictures are still on their way.
materials_pending :: proc(m: ^Materials) -> (n: int) {
	n = material.busy(&m.compiler)
	for g in m.groups do if g.next != nil do n += 1
	if !m.whole do return n + textures_pending(m.pages)
	sync.guard(&m.guard)
	for p in m.pictures do if p.state != .Ready && p.state != .Missing do n += 1
	return
}

// ---------------------------------------------------------------- shaders

@(private)
pass_desc :: proc(c: ^material.Compiled, pass: material.Pass) -> (d: gpu.Render_Pipeline_Desc, formats: [dynamic; 4]gpu.Format) {
	plain, _, _ := material.plain_pass(pass)
	d = {shader = "material", vertex = "vertex_main", fragment = "fragment_main", depth = .D32F, depth_write = true, color = GBUFFER_COLORS}
	#partial switch plain {
	case .Solid, .Moving:
		append(&formats, GBUFFER_NORMALS)
		if plain == .Moving do append(&formats, MOVED)
		if c.special do append(&formats, SPECIAL, SPECIAL)
	case .Side: append(&formats, GBUFFER_NORMALS)
	case .Shadow:
		d.color, d.depth_clamp = .None, true
		if !c.masked do d.fragment = ""
	case .Glass:   d.color, d.depth_write = .RGBA16F, false
	case .Decal:
		// From behind, so that it is there as well while the camera is in the box.
		append(&formats, GBUFFER_NORMALS)
		d.depth, d.depth_write, d.cull = .None, false, .Front
	case .Preview: d.color = .BGRA8
	case .Wish:    d.color = .None
	}
	return
}

@(private)
SPECIAL :: gpu.Format.RGBA16F

// What a worker has to know to finish a shader; it follows from the text alone.
@(private)
finish_pipe :: proc(data: rawptr, job: ^material.Job) -> (result: rawptr, problem: string) {
	has :: proc(job: ^material.Job, line: string) -> bool { return strings.contains(job.text, line) }
	c := material.Compiled{special = has(job, "#define SPECIAL 1\n"), masked = has(job, "#define MASKED 1\n")}
	pass := material.Pass.Solid
	if has(job, "#define MOVING 1\n") do pass = .Moving
	if has(job, "#define SIDE 1\n") do pass = .Side
	if has(job, "#define SHADOW 1\n") do pass = .Shadow
	if has(job, "#define PREVIEW 1\n") do pass = .Preview
	if has(job, "#define GLASS 1\n") do pass = .Glass
	if has(job, "#define DECAL 1\n") do pass = .Decal
	if has(job, "#define WISH 1\n") do pass = .Wish
	desc, formats := pass_desc(&c, pass)
	desc.more_colors = formats[:]
	p, wrong := gpu.create_render_pipeline_from(job.path, desc)
	if wrong != "" do return nil, strings.clone(wrong)
	return new_clone(p), ""
}

@(private)
take_pipes :: proc(m: ^Materials) {
	for {
		job, ok := material.take(&m.compiler)
		if !ok do return
		p, known := &m.pipes[job.key]
		made := (^gpu.Render_Pipeline)(job.result)
		if !known || p.done {
			if made != nil do gpu.destroy_render_pipeline(made)
		} else if job.state == .Stopped do delete_key(&m.pipes, job.key)
		else {
			p.done, p.cached, p.seconds, p.finishing = true, job.cached, job.seconds, job.finishing
			if made != nil do p.pipeline = made^
			if job.state == .Failed {
				p.problem = strings.clone(job.log != "" ? job.log : "unknown")
				m.errors += 1
			}
		}
		if made != nil do free(made)
		material.destroy_job(job)
	}
}

// The shader of a version for one way to draw, asking for it if need be. Nil until it is there, and when it failed.
@(private)
pipe_of :: proc(m: ^Materials, v: ^Shader_Version, level: material.Level, pass: material.Pass, urgent := false) -> ^Pipe {
	if !v.asked[level][pass] {
		text, first := material.shader_text(&v.compiled, level, pass)
		defer delete(text)
		if m.whole {
			paged := text
			text = strings.concatenate({"#define WHOLE_PICTURES 1\n", paged})
			delete(paged)
		}
		key := material.key_of(&m.compiler, text)
		if key not_in m.pipes {
			m.pipes[key] = {}
			material.submit(&m.compiler, text, urgent, first)
		}
		v.keys[level][pass], v.asked[level][pass] = key, true
	}
	p, known := &m.pipes[v.keys[level][pass]]
	if !known { // it was stopped, and is needed after all
		v.asked[level][pass] = false
		return nil
	}
	return p
}

@(private)
find_group :: proc(m: ^Materials, number: int) -> int {
	master := material.master_of(&m.set, number)
	switches := material.all_switches(&m.set, number)
	names := make([dynamic]string, context.temp_allocator)
	for name, on in switches do append(&names, fmt.tprintf("%s=%v", name, on))
	slice.sort(names[:])
	tag := strings.join(names[:], ",", context.temp_allocator)
	for g, i in m.groups do if g.master == master && g.tag == tag do return i
	append(&m.groups, Shader_Group{master = master, tag = strings.clone(tag), node = -1, far_size = 0.06})
	build_group(m, len(m.groups) - 1, number)
	return len(m.groups) - 1
}

// Works out the graph again. Takes well under a millisecond; what takes long happens on other threads.
@(private)
build_group :: proc(m: ^Materials, group: int, number: int) {
	profile.zone("material graph")
	g := &m.groups[group]
	switches := material.all_switches(&m.set, number)
	v := new(Shader_Version)
	problems: []material.Problem
	v.compiled, problems = material.compile_graph(m.set.materials[g.master].graph, m.set.shared[:], switches, m.quality)
	if len(problems) > 0 {
		free_version(v)
		group_problem(m, g, problems[0].text, problems[0].node)
		return
	}
	for p in v.parameters do if p.kind != .Number && p.kind != .Shared do need_picture(m, p.path, p.kind)
	free_version(g.next)
	g.next = v
}

@(private)
group_problem :: proc(m: ^Materials, g: ^Shader_Group, text: string, node: int) {
	if g.problem != text {
		m.errors += 1
		delete(g.problem)
		g.problem = strings.clone(text)
	}
	g.node = node
}

// The graph of a material was changed in memory, or read again.
graph_changed :: proc(m: ^Materials, number: int) {
	master := material.master_of(&m.set, number)
	for &g, i in m.groups do if g.master == master {
		user := master
		for s, k in m.states do if s.group == i || s.wanted == i do user = k
		build_group(m, i, user)
	}
}

// Another quality for graphs that ask for it.
set_material_quality :: proc(m: ^Materials, quality: int) {
	if m.quality == quality do return
	m.quality = quality
	for g in m.groups do graph_changed(m, g.master)
}

// Goes over to new versions of which everything that is used is there.
@(private)
swap_versions :: proc(m: ^Materials) {
	for &g in m.groups {
		if g.next == nil do continue
		ready, failed := true, false
		check: for level in material.Level do for pass in material.Pass do if g.used[level][pass] && material.needs_shader(&g.next.compiled, pass) {
			p := pipe_of(m, g.next, level, pass)
			if p == nil || !p.done do ready = false
			else if p.problem != "" {
				group_problem(m, &g, p.problem, material.node_of_complaint(p.problem, first_line_of(g.next, level, pass), g.next.code[level].origins))
				failed = true
				break check
			}
		}
		if failed {
			free_version(g.next)
			g.next = nil
		} else if ready {
			free_version(g.shown)
			g.shown, g.next = g.next, nil
			delete(g.problem)
			g.problem, g.node = "", -1
			m.repack = true
		}
	}
}

// One shader of a material, for people to look at.
Material_Variant :: struct {
	level:     material.Level,
	pass:      material.Pass,
	done:      bool,
	cached:    bool, // slangc had made it before
	seconds:   f64, // slangc took
	finishing: f64, // Metal took
	problem:   string,
}

// The newest version of a material's shader, its group, and all variants that were asked for, in the temporary allocator.
// Nil while there is none.
material_report :: proc(m: ^Materials, number: int) -> (g: ^Shader_Group, v: ^Shader_Version, variants: []Material_Variant) {
	if number < 0 || number >= len(m.states) || m.states[number].wanted < 0 do return
	g = &m.groups[m.states[number].wanted]
	v = g.shown
	if v == nil do return
	out := make([dynamic]Material_Variant, context.temp_allocator)
	for level in material.Level do for pass in material.Pass do if v.asked[level][pass] {
		if p, known := m.pipes[v.keys[level][pass]]; known do append(&out, Material_Variant{level, pass, p.done, p.cached, p.seconds, p.finishing, p.problem})
	}
	return g, v, out[:]
}

@(private)
first_line_of :: proc(v: ^Shader_Version, level: material.Level, pass: material.Pass) -> int {
	text, first := material.shader_text(&v.compiled, level, pass)
	delete(text)
	return first
}

// Shaders that nothing uses any more. Command buffers keep what they still need.
@(private)
drop_pipes :: proc(m: ^Materials) {
	old := make([dynamic]material.Key, context.temp_allocator)
	pipes: for key, p in m.pipes {
		for g in m.groups do for v in ([2]^Shader_Version{g.shown, g.next}) do if v != nil {
			for level in material.Level do for pass in material.Pass do if v.asked[level][pass] && v.keys[level][pass] == key do continue pipes
		}
		if p.done do append(&old, key)
		else do material.cancel(&m.compiler, key)
	}
	for key in old {
		p := m.pipes[key]
		gpu.destroy_render_pipeline(&p.pipeline)
		delete(p.problem)
		delete_key(&m.pipes, key)
	}
}

// ---------------------------------------------------------------- numbers

@(private)
touch_registers :: proc(m: ^Materials, from, to: int) {
	for &d in m.dirty do d = d[1] <= d[0] ? {from, to} : {min(d[0], from), max(d[1], to)}
}

set_shared_parameter :: proc(m: ^Materials, name: string, value: [4]f32) {
	for &p, i in m.set.shared do if p.name == name && m.values[i] != value {
		p.usual, m.values[i] = value, value
		touch_registers(m, i, i + 1)
	}
}

@(private)
write_values :: proc(m: ^Materials, number: int) {
	s := &m.states[number]
	s.written = true
	if s.group < 0 || m.groups[s.group].shown == nil do return
	v := m.groups[s.group].shown
	if v.registers == 0 do return
	block := m.values[s.first:][:v.registers]
	for p in v.parameters {
		if p.kind == .Shared do continue
		value, path := material.parameter_of(&m.set, number, p)
		if p.kind != .Number do value = {f32(picture_layer(m, path, p.kind)), 0, 0, 0}
		for i in 0 ..< material.size_of_type(p.type) do block[p.register][p.first + i] = value[i]
	}
	touch_registers(m, s.first, s.first + v.registers)
}

// Gives every material its place anew. Bodies and numbers of a frame go to the GPU together, so nothing sees half of it.
@(private)
pack_registers :: proc(m: ^Materials) {
	m.repack = false
	at := material.SHARED_REGISTERS
	for &s, i in m.states {
		s.first = 0
		if s.group < 0 || m.groups[s.group].shown == nil do continue
		n := m.groups[s.group].shown.registers
		if at + n > MAX_REGISTERS {
			group_problem(m, &m.groups[s.group], "there is no room for the numbers of so many materials", -1)
			s.group = -1
			continue
		}
		s.first = at
		at += n
		write_values(m, i)
	}
	m.registers = at
	// By the numbers that bodies have, which begin with one.
	for s, i in m.states do if i + 1 < MAX_TABLE do m.values[MAX_REGISTERS + (i + 1) / 4][(i + 1) % 4] = f32(s.first)
	touch_registers(m, MAX_REGISTERS, MAX_REGISTERS + min(len(m.states) / 4 + 1, MAX_TABLE / 4))
}

// ---------------------------------------------------------------- pictures

@(private)
grow_pictures :: proc(m: ^Materials, layers: int) {
	bigger := gpu.create_texture({
		label = "material pictures", width = PICTURE_SIZE, height = PICTURE_SIZE, layers = layers,
		format = .RGBA8, usage = {.Sampled}, cpu_read = true, mips = true,
	})
	if m.textures.native != nil {
		// Layers are written by the CPU, so frames on their way must be over before they are copied by it.
		gpu.wait_idle()
		gpu.copy_layers(m.textures, bigger, m.layers)
		gpu.destroy_texture(&m.textures)
	} else {
		plain := make([]byte, PICTURE_SIZE * PICTURE_SIZE * 4)
		defer delete(plain)
		for color, layer in ([FALLBACK_LAYERS][4]u8{{181, 181, 181, 128}, {128, 128, 180, 255}}) {
			for &p in slice.reinterpret([][4]u8, plain) do p = color
			gpu.write_texture(bigger, plain, 4, layer)
		}
		m.layers = FALLBACK_LAYERS
	}
	m.textures = bigger
}

@(private)
need_picture :: proc(m: ^Materials, path: string, kind: material.Parameter_Kind) {
	if path == "" do return
	if !m.whole {
		need_sheet(m.pages, path, texture_kind(kind))
		return
	}
	sync.guard(&m.guard)
	for p in m.pictures do if p.path == path && p.kind == kind do return
	append(&m.pictures, Material_Picture{path = strings.clone(path), kind = kind})
	sync.cond_signal(&m.wake)
}

@(private)
picture_layer :: proc(m: ^Materials, path: string, kind: material.Parameter_Kind) -> int {
	if !m.whole do return need_sheet(m.pages, path, texture_kind(kind))
	need_picture(m, path, kind)
	for p in m.pictures do if p.path == path && p.kind == kind && p.state == .Ready do return p.layer
	return kind == .Data ? 1 : 0
}

@(private)
load_pictures :: proc(data: rawptr) {
	m := (^Materials)(data)
	for {
		path: string
		kind: material.Parameter_Kind
		at := -1
		{
			sync.guard(&m.guard)
			for {
				if m.quit do return
				for p, i in m.pictures do if at < 0 && p.state == .Waiting do at, path, kind = i, p.path, p.kind
				if at >= 0 do break
				sync.cond_wait(&m.wake, &m.guard)
			}
		}
		// The list may grow meanwhile, but nothing in it moves or goes, and its paths stay.
		pixels, problem := load_layers(path, kind)
		{
			sync.guard(&m.guard)
			p := &m.pictures[at]
			delete(p.problem)
			p.pixels, p.problem = pixels, strings.clone(problem)
			p.changed = picture_time(path, kind)
			p.state = problem == "" ? .Loaded : .Missing
		}
		free_all(context.temp_allocator)
	}
}

@(private)
load_layers :: proc(path: string, kind: material.Parameter_Kind) -> (pixels: [2][]byte, problem: string) {
	N :: PICTURE_SIZE * PICTURE_SIZE
	root :: proc(v: byte) -> byte {
		s := f32(v) / 255
		return byte(math.sqrt(s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4)) * 255 + 0.5)
	}
	table: [256]byte
	for &t, i in table do t = root(byte(i))
	if kind != .Pictures {
		raw: []byte
		if raw, problem = read_picture(path, 4); problem != "" do return
		pixels[0] = slice.clone(raw)
		if kind == .Picture do for &p in slice.reinterpret([][4]u8, pixels[0]) do p.rgb = {table[p.r], table[p.g], table[p.b]}
		return
	}
	color, normal, arm, height: []byte
	if color, problem = load_picture(path, "color"); problem != "" do return
	if normal, problem = load_picture(path, "normal"); problem != "" do return
	if arm, problem = load_picture(path, "arm"); problem != "" do return
	if height, problem = load_picture(path, "height"); problem != "" do return
	for &p in pixels do p = make([]byte, N * 4)
	for i in 0 ..< N {
		from, to := i * 3, i * 4
		for k in 0 ..< 3 do pixels[0][to + k] = table[color[from + k]]
		pixels[0][to + 3] = height[from]
		pixels[1][to + 0], pixels[1][to + 1] = normal[from], normal[from + 1]
		pixels[1][to + 2], pixels[1][to + 3] = arm[from + 1], arm[from]
	}
	return
}

// When the newest file of a picture was written.
@(private)
picture_time :: proc(path: string, kind: material.Parameter_Kind) -> (newest: time.Time) {
	if kind != .Pictures {
		newest, _ = os.last_write_time_by_name(path)
		return
	}
	for name in ([4]string{"color", "normal", "arm", "height"}) do for ending in ([3]string{"png", "jpg", "jpeg"}) {
		at, err := os.last_write_time_by_name(fmt.tprintf("%s/%s.%s", path, name, ending))
		if err == nil && time.diff(newest, at) > 0 do newest = at
	}
	return
}

// Brings one picture per frame to the GPU. Their smaller copies are made for all at once when no more are waiting.
@(private)
place_pictures :: proc(m: ^Materials) {
	if !m.plain_ready { // the smaller copies of the layers for what is not there
		gpu.generate_mips(m.textures)
		m.plain_ready = true
	}
	sync.guard(&m.guard)
	copied, more := false, false
	for &p in m.pictures {
		#partial switch p.state {
		case .Loaded:
			if copied {
				more = true
				continue
			}
			count := p.kind == .Pictures ? 2 : 1
			if p.layer == 0 {
				if m.layers + count > m.textures.desc.layers {
					grow_pictures(m, m.textures.desc.layers * 2)
					// What was copied lies on its way to the GPU, where the CPU must not write yet.
					return
				}
				p.layer = m.layers
				m.layers += count
			}
			for i in 0 ..< count {
				gpu.write_texture(m.textures, p.pixels[i], 4, p.layer + i)
				delete(p.pixels[i])
				p.pixels[i] = nil
			}
			p.state = .Copied
			copied = true
		case .Waiting: more = true
		}
	}
	if more do return
	fresh := false
	for &p in m.pictures do if p.state == .Copied {
		p.state = .Ready
		fresh = true
	}
	if !fresh do return
	gpu.generate_mips(m.textures)
	for &s in m.states do s.written = false
}

// ---------------------------------------------------------------- files

// Looks for files that changed since the last time.
@(private)
look_at_files :: proc(m: ^Materials) {
	changed :: proc(m: ^Materials, path: string) -> bool {
		at, err := os.last_write_time_by_name(path)
		if err != nil { // perhaps just being written; noted, so that it counts as a change when it comes
			if path not_in m.files do m.files[strings.clone(path)] = {}
			return false
		}
		old, known := m.files[path]
		if known && old == at do return false
		if known do m.files[path] = at
		else do m.files[strings.clone(path)] = at
		return known
	}
	functions := false
	for path, g in m.set.library.functions {
		// One that was missing when it was asked for may have come before it was looked at.
		come := g == nil && path not_in m.files && os.exists(path)
		functions |= changed(m, path) || come
	}
	if functions do material.forget_functions(&m.set.library)
	for i in 0 ..< len(m.set.materials) {
		if material.is_hidden(&m.set.materials[i]) do continue
		if !changed(m, material.material_path(&m.set, m.set.materials[i].name)) && !(functions && m.set.materials[i].graph != nil) do continue
		if problem := material.reload_material(&m.set, i); problem != "" {
			for &g in m.groups do if g.master == material.master_of(&m.set, i) do group_problem(m, &g, problem, -1)
			continue
		}
		for &s, k in m.states do if material.inherits(&m.set, k, i) do s.version = -1
		graph_changed(m, i) // of an instance, too: this takes back what was told about its file
	}
	shaders := false
	for name in material.LIBRARY_FILES do shaders |= changed(m, fmt.tprintf("%s/%s", m.compiler.shaders, name))
	if shaders do for g in m.groups do if g.master >= 0 do graph_changed(m, g.master)
	if !m.whole {
		textures_look_at_files(m.pages)
		return
	}
	sync.guard(&m.guard)
	again := false
	for &p in m.pictures do if (p.state == .Ready || p.state == .Missing) && picture_time(p.path, p.kind) != p.changed {
		p.state = .Waiting
		again = true
	}
	if again {
		gpu.wait_idle() // its layer is written over
		for &s in m.states do s.written = false
		sync.cond_signal(&m.wake)
	}
}

// ---------------------------------------------------------------- every frame

// Once per frame, before bodies are chosen.
@(private)
materials_frame :: proc(m: ^Materials, r: ^Renderer, sun_height: f64) {
	profile.zone("materials")
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if m.watching && abs(r.seconds - m.looked) > 0.5 {
		m.looked = r.seconds
		look_at_files(m)
	}
	take_pipes(m)
	if m.whole do place_pictures(m)
	// Shaders on their way have not asked for any pages yet, so silence means nothing.
	if !m.whole && material.busy(&m.compiler) > 0 do m.pages.quiet = 0
	for len(m.states) < len(m.set.materials) do append(&m.states, Material_State{group = -1, wanted = -1, version = -1})
	for &s, i in m.states {
		if s.version != m.set.materials[i].version {
			s.version, s.written = m.set.materials[i].version, false
			s.wanted = find_group(m, i)
			// Whatever way the old shader was drawn, the new one will be, too.
			if s.group >= 0 && s.group != s.wanted {
				old, new_ := &m.groups[s.group], &m.groups[s.wanted]
				for level in material.Level do for pass in material.Pass do new_.used[level][pass] ||= old.used[level][pass]
				if new_.shown != nil && new_.next == nil do for level in material.Level do for pass in material.Pass do if new_.used[level][pass] do pipe_of(m, new_.shown, level, pass)
			}
		}
	}
	swap_versions(m)
	for &s in m.states do if s.group != s.wanted && m.groups[s.wanted].shown != nil {
		// Stay with the old shader until the new one is there.
		ready := true
		g := &m.groups[s.wanted]
		if s.group >= 0 do for level in material.Level do for pass in material.Pass do if g.used[level][pass] && material.needs_shader(&g.shown.compiled, pass) {
			p := pipe_of(m, g.shown, level, pass)
			if p == nil || !p.done do ready = false
		}
		if ready do s.group, m.repack = s.wanted, true
	}
	if m.repack {
		pack_registers(m)
		drop_pipes(m)
	}
	for &s, i in m.states do if !s.written do write_values(m, i)
	m.now = (m.now + 1) % NUMBER_COPIES
	if d := &m.dirty[m.now]; d[1] > d[0] {
		to := ([^][4]f32)(m.buffers[m.now].mapped)
		copy(to[d[0]:d[1]], m.values[d[0]:d[1]])
		profile.counter("material upload", f64((d[1] - d[0]) * size_of([4]f32)), .Bytes)
		d^ = {}
	}
	w := &r.weather
	day := f64((r.env.clock.month - 1) * 30 + r.env.clock.day) / 365
	k := Material_World {
		time    = {f32(wrap(r.seconds, 3600)), f32(wrap(r.seconds - r.step, 3600)), 0, 0},
		wind    = vec4(w.wind, 0),
		air     = {15, 0.5, f32(day), f32(sun_height)},
	}
	k.wind_before = k.wind
	if r.settings.weather {
		k.weather = {f32(w.here.rain), f32(w.wet), f32(w.snow), f32(w.here.storm)}
		k.air.x, k.air.y = f32(w.here.temperature), f32(w.here.humidity)
	}
	if r.past.known do k.wind_before.xyz = r.past.wind.xyz
	// The hour has passed: do as if nothing had moved rather than move everything at once.
	if k.time.y > k.time.x do k.time.y = k.time.x
	m.world = gpu.upload(&k)
}

// For bodies that a pass leaves out.
@(private)
GONE :: -1

@(private)
is_glass :: proc(m: ^Materials, shader: int) -> bool {
	return shader > 0 && m.groups[shader - 1].shown.model == .Glass
}

// How a body is drawn in one pass: the number of its group plus one, or 0 for the plain colour.
@(private)
body_shader :: proc(m: ^Materials, b: ^Body, radius, distance, look_scale: f64, pass: material.Pass) -> (shader: int, level: material.Level) {
	if m == nil || b.material <= 0 || b.material > len(m.states) do return
	s := &m.states[b.material - 1]
	if s.group < 0 do return
	g := &m.groups[s.group]
	if g.shown == nil do return
	pass := pass
	if g.shown.model == .Glass {
		// It throws no shadow and is not seen in mirrors.
		if pass != .Solid && pass != .Moving do return GONE, .Near
		pass = .Glass
	}
	size := radius * look_scale / max(distance, 1e-3)
	return group_shader(m, s.group, pass == .Side || pass == .Shadow || size < f64(g.far_size), pass)
}

// The shader of a group for one pass plus one, or 0 for the plain one.
@(private)
group_shader :: proc(m: ^Materials, group: int, small: bool, pass: material.Pass) -> (shader: int, level: material.Level) {
	g := &m.groups[group]
	level = small ? .Far : .Near
	if !material.needs_shader(&g.shown.compiled, pass) do return 0, .Near
	g.used[level][pass] = true
	p := pipe_of(m, g.shown, level, pass)
	if p == nil || !p.done || p.pipeline.native == nil {
		if p != nil && p.done do group_problem(m, g, p.problem, material.node_of_complaint(p.problem, first_line_of(g.shown, level, pass), g.shown.code[level].origins))
		// The other one is better than none.
		level = level == .Far ? .Near : .Far
		if q := g.shown; q.asked[level][pass] do if o := pipe_of(m, q, level, pass); o != nil && o.pipeline.native != nil do return group + 1, level
		return pass == .Glass ? GONE : 0, .Near
	}
	return group + 1, level
}

@(private)
is_special :: proc(m: ^Materials, shader: int) -> bool {
	return shader > 0 && m.groups[shader - 1].shown.special
}

// How far the material may move the points of a body, metres. Culling and shadows count on it.
@(private)
material_reach :: proc(m: ^Materials, b: ^Body, radius: f64) -> f64 {
	if m == nil || b.material <= 0 || b.material > len(m.states) do return 0
	s := m.states[b.material - 1]
	if s.group < 0 || m.groups[s.group].shown == nil || !m.groups[s.group].shown.moves do return 0
	return radius
}

// ---------------------------------------------------------------- previews

Material_Shape :: enum {
	Ball,
	Box,
	Sheet,
}

// What to show of the material instead of its light; the numbers are in things.slang.
Material_Look :: enum {
	Lit,
	Base_Color,
	Normal,
	Roughness,
	Metallic,
	Occlusion,
	Emissive,
	UV,
	Special,
}

Material_Preview :: struct {
	things: Things, // the shapes
	meshes: [Material_Shape]int,
	depth:  gpu.Texture,
	shape:  Material_Shape,
	look:   Material_Look,
	turn:   f64, // radians
	pitch:  f64,
	sun:    f64, // which way the light comes from, radians
	exposure: f32,
}

make_material_preview :: proc() -> (p: Material_Preview) {
	p.meshes = {.Ball = add_ball(&p.things, 96), .Box = add_box(&p.things, {1.3, 1.3, 1.3}), .Sheet = add_sheet(&p.things, {1.8, 1.8}, 32, 32)}
	p.turn, p.pitch, p.sun, p.exposure = 0.6, 0.35, 0.9, 1
	return
}

destroy_material_preview :: proc(p: ^Material_Preview) {
	destroy_things(&p.things)
	gpu.destroy_texture(&p.depth)
	p^ = {}
}

// Draws a shape with a material into a texture (BGRA8), outside of any other pass and after `render`. Says no while its
// shader is not there yet, and leaves the texture as it was.
draw_material_preview :: proc(m: ^Materials, r: ^Renderer, p: ^Material_Preview, number: int, target: gpu.Texture, layer := 0) -> bool {
	if number <= 0 || number > len(m.states) || m.world.buffer.native == nil do return false
	s := &m.states[number - 1]
	if s.group < 0 || m.groups[s.group].shown == nil do return false
	g := &m.groups[s.group]
	g.used[.Near][.Preview] = true
	pipe := pipe_of(m, g.shown, .Near, .Preview, true)
	if pipe == nil || pipe.pipeline.native == nil do return false
	fit(&p.depth, "material preview", target.desc.width, target.desc.height, .D32F, {.Target})
	DISTANCE, OPEN :: 4.2, 0.30
	s_turn, c_turn := math.sincos(p.turn)
	s_pitch, c_pitch := math.sincos(p.pitch)
	forward := -[3]f64{s_turn * c_pitch, s_pitch, c_turn * c_pitch}
	right := linalg.normalize(linalg.cross(forward, [3]f64{0, 1, 0}))
	up := linalg.cross(right, forward)
	aspect := f64(target.desc.width) / f64(target.desc.height)
	x, y := right / (OPEN * aspect), up / OPEN
	s_sun, c_sun := math.sincos(p.sun)
	k := Frame_Constants {
		view_proj = {
			f32(x.x), f32(x.y), f32(x.z), 0,
			f32(y.x), f32(y.y), f32(y.z), 0,
			0, 0, 0, NEAR,
			f32(forward.x), f32(forward.y), f32(forward.z), 0,
		},
		view      = {0, NEAR, f32(EARTH_RADIUS), f32(2 * OPEN / f64(target.desc.height))},
		size      = {u32(target.desc.width), u32(target.desc.height), 0, 0},
		jitter    = {0, 0, 0, 1},
		up        = {0, 1, 0, 0},
		sun       = vec4(linalg.normalize([3]f64{s_sun, 0.9, c_sun}), 0.02),
		sun_color = {3, 2.9, 2.7, 0},
		air       = {0.6, p.exposure, 0, 0}, // see preview_sky in things.slang
		debug     = {u32(p.look), 0, 0, 0},
	}
	mesh := &p.things.meshes[p.meshes[p.shape]]
	body := Body_Constants{color = {0.5, 0.5, 0.5, 0.5}}
	place := forward * DISTANCE
	upright := p.shape == .Sheet ? linalg.quaternion_angle_axis_f64(p.pitch, right) : quaternion256(1)
	body.now = to_world(upright, 1, place)
	body.before = body.now
	body.info.w = u32(s.first) << 16 | 64 << 9
	bones: [1]Bone
	color := target
	buffers: [dynamic; 12]gpu.Buffer_Slice
	append(&buffers, gpu.upload(&k), gpu.Buffer_Slice{buffer = mesh.vertices[0]}, gpu.upload(&bones), gpu.upload(&body))
	bind_materials(m, &buffers)
	gpu.begin_render("material preview", color, p.depth, layer = layer)
	gpu.draw_indexed_u32(pipe.pipeline, {
		buffers = buffers[:], textures = material_textures(m), samplers = {material_sampler(m, r)},
	}, mesh.indices, mesh.count, 1)
	gpu.end_render()
	return true
}
