#+build darwin
package gpu

import "base:runtime"
import "../profile"
import NS "core:sys/darwin/Foundation"
import CA "vendor:darwin/QuartzCore"
import MTL "vendor:darwin/Metal"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

@(private)
UPLOAD_SIZE :: 16 * mem.Megabyte

// Timestamps per pass: vertex start and end, then fragment start and end.
// The GPU overlaps passes, so the stages are timed apart and then added.
@(private)
SAMPLES :: 4

@(private)
Frame :: struct {
	cmd:        ^MTL.CommandBuffer,
	early:      ^MTL.CommandBuffer, // while begin_early is open
	upload:     Buffer,
	used:       int,
	counters:   ^MTL.CounterSampleBuffer,
	pass_names: [MAX_PASSES]string,
	pass_render: [MAX_PASSES]bool,
	pass_external: [MAX_PASSES]bool, // not ours to time
	pass_count: int,
	profile_index: u64,
}

@(private)
ctx: struct {
	device:     ^MTL.Device,
	queue:      ^MTL.CommandQueue,
	early_queue: ^MTL.CommandQueue, // made when first needed
	early_done: ^MTL.Event,
	early_count: u64,
	drawn:      ^MTL.Event, // see mark_drawn
	drawn_count: u64,
	layer:      ^CA.MetalLayer,
	drawable:   ^CA.MetalDrawable,
	shader_dir: string,
	frames:     [FRAMES_IN_FLIGHT]Frame,
	index:      int,
	textures:   [dynamic]Held_Texture,
	memory:     [dynamic]Memory,
	gpu_ms:     f64,
	gpu_end:    f64, // when the last finished frame ended, seconds
	compiling:  Compile_Cost,
	counting:   sync.Mutex, // for `compiling`, which workers add to as well
	library:    ^MTL.Library, // of the shader that was loaded last
	library_name: string,
	compute:    ^MTL.ComputeCommandEncoder,
	render:     ^MTL.RenderCommandEncoder,
	copies:     ^MTL.BlitCommandEncoder,
}

// `layer` is a CAMetalLayer, or nil to run without a window.
init :: proc(layer: rawptr, shader_dir: string) -> bool {
	NS.scoped_autoreleasepool()

	ctx.device = MTL.CreateSystemDefaultDevice()
	if ctx.device == nil {
		fmt.eprintln("gpu: no Metal device")
		return false
	}
	ctx.queue = ctx.device->newCommandQueue()
	ctx.shader_dir = shader_dir
	// Not left to the first texture, which may be made while memory for one frame is in use.
	ctx.textures = make([dynamic]Held_Texture)

	if layer != nil {
		ctx.layer = (^CA.MetalLayer)(layer)
		ctx.layer->setDevice(ctx.device)
		ctx.layer->setPixelFormat(.BGRA8Unorm)
		ctx.layer->setFramebufferOnly(true)
		ctx.layer->setMaximumDrawableCount(3)
	}

	for &f in ctx.frames {
		f.upload = create_buffer("upload ring", UPLOAD_SIZE, true)
		f.counters = make_counters()
	}
	return true
}

device_name :: proc() -> string {
	return ctx.device->name()->odinString()
}

set_vsync :: proc(on: bool) {
	if ctx.layer != nil do ctx.layer->setDisplaySyncEnabled(on)
}

resize_surface :: proc(width, height: int) {
	if ctx.layer != nil do ctx.layer->setDrawableSize({width = f64(width), height = f64(height)})
}

@(private)
make_counters :: proc() -> ^MTL.CounterSampleBuffer {
	if !ctx.device->supportsCounterSampling(.AtStageBoundary) do return nil
	sets := ctx.device->counterSets()
	for i in 0 ..< sets->count() {
		set := (^MTL.CounterSet)(sets->object(i))
		if set->name()->odinString() != "timestamp" do continue
		desc := MTL.CounterSampleBufferDescriptor.alloc()->init()
		defer desc->release()
		desc->setCounterSet(set)
		desc->setStorageMode(.Shared)
		desc->setSampleCount(MAX_PASSES * SAMPLES)
		buffer, err := ctx.device->newCounterSampleBufferWithDescriptor(desc)
		if err != nil do return nil
		return buffer
	}
	return nil
}

// ---------------------------------------------------------------- resources

@(private)
native_format :: proc(f: Format) -> MTL.PixelFormat {
	switch f {
	case .None:    return .Invalid
	case .R8:      return .R8Unorm
	case .RG8:     return .RG8Unorm
	case .RGBA8:   return .RGBA8Unorm
	case .BGRA8:   return .BGRA8Unorm
	case .RGB10A2: return .RGB10A2Unorm
	case .RG16F:   return .RG16Float
	case .R16F:   return .R16Float
	case .R32F:   return .R32Float
	case .RG32F:   return .RG32Float
	case .RGBA16F: return .RGBA16Float
	case .D32F:    return .Depth32Float
	case .BC3:     return .BC3_RGBA
	case .BC1:     return .BC1_RGBA
	case .BC4:     return .BC4_RUnorm
	case .BC5:     return .BC5_RGUnorm
	case .BC7:     return .BC7_RGBAUnorm
	case .BC6H:    return .BC6H_RGBUfloat
	}
	return .Invalid
}

@(private)
ns_string :: proc(s: string) -> ^NS.String {
	return NS.String.alloc()->initWithOdinString(s)
}

// What passes write into an `unordered` buffer does not make them wait for each other. For notes to the CPU, that no pass
// reads.
create_buffer :: proc(label: string, size: int, cpu_visible: bool, unordered := false) -> Buffer {
	options: MTL.ResourceOptions
	if !cpu_visible do options = {.StorageModePrivate}
	if unordered do options += {.HazardTrackingModeUntracked}
	b := ctx.device->newBufferWithLength(NS.UInteger(size), options)
	fmt.assertf(b != nil, "gpu: could not allocate buffer '%s' (%d bytes)", label, size)
	name := ns_string(label)
	defer name->release()
	b->setLabel(name)
	track(label, int(b->allocatedSize()), 1)
	return {native = b, mapped = cpu_visible ? ([^]byte)(b->contents()) : nil, size = size}
}

create_texture :: proc(desc: Texture_Desc) -> Texture {
	d := MTL.TextureDescriptor.alloc()->init()
	defer d->release()
	d->setPixelFormat(native_format(desc.format))
	d->setWidth(NS.UInteger(desc.width))
	d->setHeight(NS.UInteger(desc.height))
	switch {
	case desc.depth > 1:
		d->setTextureType(._3D)
		d->setDepth(NS.UInteger(desc.depth))
	case desc.layers > 0:
		d->setTextureType(._2DArray)
		d->setArrayLength(NS.UInteger(desc.layers))
	case:
		d->setTextureType(._2D)
	}
	if desc.mips {
		levels := 1
		for size := max(desc.width, desc.height); size > 1; size /= 2 do levels += 1
		d->setMipmapLevelCount(NS.UInteger(levels))
	} else if desc.levels > 1 do d->setMipmapLevelCount(NS.UInteger(desc.levels))
	usage: MTL.TextureUsage
	if .Sampled in desc.usage do usage += {.ShaderRead}
	if .Storage in desc.usage do usage += {.ShaderWrite}
	if .Target  in desc.usage do usage += {.RenderTarget}
	d->setUsage(usage)
	d->setStorageMode(desc.cpu_read ? .Shared : .Private)

	t := ctx.device->newTextureWithDescriptor(d)
	fmt.assertf(t != nil, "gpu: could not allocate texture '%s'", desc.label)
	name := ns_string(desc.label)
	defer name->release()
	t->setLabel(name)
	track(desc.label, int(t->allocatedSize()), 1)
	append(&ctx.textures, Held_Texture{t, desc.label, desc.width, desc.height, int(t->allocatedSize()), desc.depth <= 1 && desc.layers == 0})
	return {native = t, desc = desc}
}

// One mip of a texture as a texture of its own, to write to it or to read nothing else. It shares
// the memory; free it with destroy_view.
create_mip_view :: proc(t: Texture, mip: int) -> Texture {
	native := (^MTL.Texture)(t.native)
	view := native->newTextureViewWithPixelFormat_textureType_levels_slices(native->pixelFormat(), native->textureType(), {location = NS.UInteger(mip), length = 1}, {location = 0, length = 1})
	fmt.assertf(view != nil, "gpu: no view of mip %d of '%s'", mip, t.desc.label)
	desc := t.desc
	desc.width, desc.height, desc.mips = max(1, desc.width >> uint(mip)), max(1, desc.height >> uint(mip)), false
	return {native = view, desc = desc}
}

destroy_view :: proc(t: ^Texture) {
	if t.native != nil do (^MTL.Texture)(t.native)->release()
	t^ = {}
}

@(private)
track :: proc(label: string, bytes, count: int) {
	for &m in ctx.memory {
		if m.label == label {
			m.bytes += bytes
			m.count += count
			return
		}
	}
	append(&ctx.memory, Memory{label, bytes, count})
}

Device_Info :: struct {
	name:        string,
	families:    []string, // of features it supports, the highest of each kind
	unified:     bool, // CPU and GPU share their memory
	working_set: int, // bytes the system advises to stay below
}

device_info :: proc(allocator := context.allocator) -> (d: Device_Info) {
	NS.scoped_autoreleasepool()
	d.name = strings.clone(ctx.device->name()->odinString(), allocator)
	families := make([dynamic]string, allocator)
	for list in ([3][]MTL.GPUFamily{{.Apple10, .Apple9, .Apple8, .Apple7}, {.Mac2}, {.Metal4, .Metal3}}) {
		for family in list do if ctx.device->supportsFamily(family) {
			append(&families, fmt.aprint(family, allocator = allocator))
			break
		}
	}
	d.families = families[:]
	d.unified = bool(ctx.device->hasUnifiedMemory())
	d.working_set = int(ctx.device->recommendedMaxWorkingSetSize())
	return
}

// Everything the process holds on the GPU, what the system added included.
allocated :: proc() -> int {
	return int(ctx.device->currentAllocatedSize())
}

// What the engine allocated, by label.
memory :: proc() -> []Memory {
	return ctx.memory[:]
}

texture_bytes :: proc(t: Texture) -> int { return t.native == nil ? 0 : int((^MTL.Texture)(t.native)->allocatedSize()) }

// Every texture there is now.
textures :: proc() -> []Held_Texture {
	return ctx.textures[:]
}

// Pixels a texture may be wide and high at most. Metal has no call for it, so this follows Apple's table of features; newer
// families may allow more, but no less.
largest_texture :: proc() -> int {
	return ctx.device->supportsFamily(.Apple3) || ctx.device->supportsFamily(.Mac2) ? 16_384 : 8192
}

// Safe while frames are in flight: command buffers retain what they use.
destroy_texture :: proc(t: ^Texture) {
	if t.native != nil {
		native := (^MTL.Texture)(t.native)
		track(t.desc.label, -int(native->allocatedSize()), -1)
		for held, i in ctx.textures do if held.native == t.native {
			unordered_remove(&ctx.textures, i)
			break
		}
		native->release()
	}
	t^ = {}
}

destroy_buffer :: proc(b: ^Buffer) {
	if b.native != nil {
		native := (^MTL.Buffer)(b.native)
		track(native->label()->odinString(), -int(native->allocatedSize()), -1)
		native->release()
	}
	b^ = {}
}

destroy_compute_pipeline :: proc(p: ^Compute_Pipeline) {
	if p.native != nil do (^MTL.ComputePipelineState)(p.native)->release()
	p^ = {}
}

destroy_render_pipeline :: proc(p: ^Render_Pipeline) {
	if p.native != nil do (^MTL.RenderPipelineState)(p.native)->release()
	if p.depth_state != nil do (^MTL.DepthStencilState)(p.depth_state)->release()
	p^ = {}
}

destroy_sampler :: proc(s: ^Sampler) {
	if s.native != nil do (^MTL.SamplerState)(s.native)->release()
	s^ = {}
}

// Replaces the whole content of a texture created with cpu_read, or of one layer.
write_texture :: proc(t: Texture, data: []byte, bytes_per_pixel: int, layer := 0) {
	assert(t.desc.cpu_read && len(data) >= t.desc.width * t.desc.height * bytes_per_pixel)
	region := MTL.Region{size = {NS.UInteger(t.desc.width), NS.UInteger(t.desc.height), 1}}
	row := NS.UInteger(t.desc.width * bytes_per_pixel)
	(^MTL.Texture)(t.native)->replaceRegion(region, 0, NS.UInteger(layer), raw_data(data), row, 0)
}

// One size of one layer of a compressed texture created with cpu_read and mips.
write_compressed :: proc(t: Texture, data: []byte, layer, mip: int) {
	assert(t.desc.cpu_read && t.desc.format == .BC3)
	w, h := max(1, t.desc.width >> uint(mip)), max(1, t.desc.height >> uint(mip))
	row := (w + 3) / 4 * 16
	assert(len(data) >= row * ((h + 3) / 4))
	region := MTL.Region{size = {NS.UInteger(w), NS.UInteger(h), 1}}
	(^MTL.Texture)(t.native)->replaceRegion(region, NS.UInteger(mip), NS.UInteger(layer), raw_data(data), NS.UInteger(row), 0)
}

create_linear_sampler :: proc() -> Sampler {
	d := MTL.SamplerDescriptor.alloc()->init()
	defer d->release()
	d->setMinFilter(.Linear)
	d->setMagFilter(.Linear)
	d->setSAddressMode(.ClampToEdge)
	d->setTAddressMode(.ClampToEdge)
	d->setRAddressMode(.ClampToEdge)
	return {native = ctx.device->newSamplerStateWithDescriptor(d)}
}

// Repeats the texture, with mips; for volumes and noise.
create_repeating_sampler :: proc() -> Sampler {
	d := MTL.SamplerDescriptor.alloc()->init()
	defer d->release()
	d->setMinFilter(.Linear)
	d->setMagFilter(.Linear)
	d->setMipFilter(.Linear)
	d->setSAddressMode(.Repeat)
	d->setTAddressMode(.Repeat)
	d->setRAddressMode(.Repeat)
	return {native = ctx.device->newSamplerStateWithDescriptor(d)}
}

// Repeats the texture, with mips and sharp at flat angles.
create_tiling_sampler :: proc() -> Sampler {
	d := MTL.SamplerDescriptor.alloc()->init()
	defer d->release()
	d->setMinFilter(.Linear)
	d->setMagFilter(.Linear)
	d->setMipFilter(.Linear)
	d->setMaxAnisotropy(4)
	d->setSAddressMode(.Repeat)
	d->setTAddressMode(.Repeat)
	return {native = ctx.device->newSamplerStateWithDescriptor(d)}
}

// Like the one before, but stops at the edge.
create_page_sampler :: proc() -> Sampler {
	d := MTL.SamplerDescriptor.alloc()->init()
	defer d->release()
	d->setMinFilter(.Linear)
	d->setMagFilter(.Linear)
	d->setMipFilter(.Linear)
	d->setMaxAnisotropy(4)
	return {native = ctx.device->newSamplerStateWithDescriptor(d)}
}

// Only valid after wait_idle, on a texture created with cpu_read.
read_texture :: proc(t: Texture, out: []byte, bytes_per_pixel: int) {
	assert(t.desc.cpu_read && len(out) >= t.desc.width * t.desc.height * bytes_per_pixel)
	region := MTL.Region{size = {NS.UInteger(t.desc.width), NS.UInteger(t.desc.height), 1}}
	(^MTL.Texture)(t.native)->getBytes(raw_data(out), NS.UInteger(t.desc.width * bytes_per_pixel), region, 0)
}

// The content of any texture or buffer as the last submitted frame left it. Waits for the GPU, so it is for tests and tools
// and not for a running game. Allocated with the context's allocator.
fetch_texture :: proc(t: Texture, bytes_per_pixel: int) -> []byte {
	row := mem.align_forward_int(t.desc.width * bytes_per_pixel, 256)
	copied := fetch(row * t.desc.height, proc(e: ^MTL.BlitCommandEncoder, to: ^MTL.Buffer, data: rawptr) {
		k := (^struct { t: Texture, row: int })(data)
		e->copyFromTexture_sourceSlice_sourceLevel_sourceOrigin_sourceSize_toBuffer_destinationOffset_destinationBytesPerRow_destinationBytesPerImage(
			(^MTL.Texture)(k.t.native), 0, 0, {}, {NS.UInteger(k.t.desc.width), NS.UInteger(k.t.desc.height), 1}, to, 0, NS.UInteger(k.row), NS.UInteger(k.row * k.t.desc.height))
	}, &struct { t: Texture, row: int }{t, row})
	out := make([]byte, t.desc.width * t.desc.height * bytes_per_pixel)
	for y in 0 ..< t.desc.height do copy(out[y * t.desc.width * bytes_per_pixel:][:t.desc.width * bytes_per_pixel], copied[y * row:])
	delete(copied)
	return out
}

fetch_buffer :: proc(b: Buffer, size: int) -> []byte {
	b := b
	return fetch(min(size, b.size), proc(e: ^MTL.BlitCommandEncoder, to: ^MTL.Buffer, data: rawptr) {
		e->copyFromBuffer_sourceOffset_toBuffer_destinationOffset_size((^MTL.Buffer)((^Buffer)(data).native), 0, to, 0, to->length())
	}, &b)
}

@(private)
fetch :: proc(size: int, record: proc(e: ^MTL.BlitCommandEncoder, to: ^MTL.Buffer, data: rawptr), data: rawptr) -> []byte {
	NS.scoped_autoreleasepool()
	to := ctx.device->newBufferWithLength(NS.UInteger(size), {})
	defer to->release()
	cmd := ctx.queue->commandBuffer()
	e := cmd->blitCommandEncoder()
	record(e, to, data)
	e->endEncoding()
	cmd->commit()
	cmd->waitUntilCompleted()
	out := make([]byte, size)
	mem.copy(raw_data(out), raw_data(to->contentsAsSlice([]byte)), size)
	return out
}

// ---------------------------------------------------------------- pipelines

// What making pipelines has cost since the start. The system keeps compiled shaders between runs, so only the first run
// after a change shows the full price.
Compile_Cost :: struct {
	reading:   f64, // seconds from source text to functions
	finishing: f64, // seconds from functions to code for this GPU
	pipelines: int,
}

compile_cost :: proc() -> Compile_Cost {
	return ctx.compiling
}

@(private)
load_function :: proc(shader, entry: string) -> ^MTL.Function {
	began := time.tick_now()
	defer {
		sync.guard(&ctx.counting)
		ctx.compiling.reading += time.duration_seconds(time.tick_since(began))
	}
	library := shader_library(shader)
	if library == nil do return nil
	name := ns_string(entry)
	defer name->release()
	fn := library->newFunctionWithName(name)
	if fn == nil do fmt.eprintfln("gpu: the shader %s has no entry point '%s'", shader, entry)
	return fn
}

// What build_shaders.sh compiled, or else the source, which takes the system about a tenth of a second for each file. The last one is
// kept, as the two halves of a render pipeline come from the same file.
@(private)
shader_library :: proc(shader: string) -> ^MTL.Library {
	if ctx.library != nil && ctx.library_name == shader do return ctx.library
	path := fmt.tprintf("%s/%s.metal", ctx.shader_dir, shader)
	library: ^MTL.Library
	compiled := fmt.tprintf("%s/%s.metallib", ctx.shader_dir, shader)
	if made, made_err := os.last_write_time_by_name(compiled); made_err == nil {
		written, written_err := os.last_write_time_by_name(path)
		if written_err != nil || time.diff(written, made) >= 0 {
			name := ns_string(compiled)
			defer name->release()
			err: ^NS.Error
			url := NS.URL.alloc()->initFileURLWithPath(name)
			defer url->release()
			library, err = ctx.device->newLibraryWithURL(url)
			if library == nil do fmt.eprintfln("gpu: %s: %s; taking the source instead", compiled, err->localizedDescription()->odinString())
		}
	}
	if library == nil {
		problem: string
		if library, problem = library_from_source(path); library == nil {
			fmt.eprintfln("gpu: %s", problem)
			return nil
		}
	}
	if ctx.library != nil do ctx.library->release()
	// Outlives whatever allocator the caller has at the moment.
	delete(ctx.library_name, runtime.default_allocator())
	ctx.library, ctx.library_name = library, strings.clone(shader, runtime.default_allocator())
	return library
}

// Any thread may call this. `problem` lives in its temporary allocator.
@(private)
library_from_source :: proc(path: string) -> (library: ^MTL.Library, problem: string) {
	source, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil do return nil, fmt.tprintf("cannot read shader %s (%v)", path, read_err)
	text := ns_string(string(source))
	defer text->release()
	options := MTL.CompileOptions.alloc()->init()
	defer options->release()
	// For shaders that draw the same things twice and compare depths; see build_shaders.sh.
	options->setPreserveInvariance(strings.contains(string(source), "[[position, invariant]]"))
	err: ^NS.Error
	library, err = ctx.device->newLibraryWithSource(text, options)
	if library == nil do problem = fmt.tprintf("%s: %s", path, err->localizedDescription()->odinString())
	return
}

// A pipeline from Metal source anywhere on the disk; `desc.shader` is only its name. Any thread may call this, also
// while frames are drawn. `problem` is empty on success and lives in the temporary allocator of the thread.
create_render_pipeline_from :: proc(path: string, desc: Render_Pipeline_Desc) -> (p: Render_Pipeline, problem: string) {
	NS.scoped_autoreleasepool()
	library: ^MTL.Library
	if library, problem = library_from_source(path); library == nil do return
	defer library->release()
	functions: [2]^MTL.Function
	defer for f in functions do if f != nil do f->release()
	for entry, i in ([2]string{desc.vertex, desc.fragment}) {
		if entry == "" do continue
		name := ns_string(entry)
		defer name->release()
		functions[i] = library->newFunctionWithName(name)
		if functions[i] == nil do return {}, fmt.tprintf("%s has no entry point '%s'", path, entry)
	}
	return finish_render_pipeline(functions[0], functions[1], desc)
}

@(private)
count_pipeline :: proc(began: time.Tick) {
	sync.guard(&ctx.counting)
	ctx.compiling.finishing += time.duration_seconds(time.tick_since(began))
	ctx.compiling.pipelines += 1
}

create_compute_pipeline :: proc(shader, entry: string, group: [3]int) -> (p: Compute_Pipeline, ok: bool) {
	NS.scoped_autoreleasepool()
	fn := load_function(shader, entry)
	if fn == nil do return
	defer fn->release()
	began := time.tick_now()
	state, err := ctx.device->newComputePipelineStateWithFunction(fn)
	count_pipeline(began)
	if state == nil {
		fmt.eprintfln("gpu: %s/%s: %s", shader, entry, err->localizedDescription()->odinString())
		return
	}
	return {native = state, group = group}, true
}

create_render_pipeline :: proc(desc: Render_Pipeline_Desc) -> (p: Render_Pipeline, ok: bool) {
	NS.scoped_autoreleasepool()
	vs := load_function(desc.shader, desc.vertex)
	if vs == nil do return
	defer vs->release()
	fs: ^MTL.Function
	if desc.fragment != "" {
		fs = load_function(desc.shader, desc.fragment)
		if fs == nil do return
	}
	defer if fs != nil do fs->release()
	problem: string
	if p, problem = finish_render_pipeline(vs, fs, desc); problem != "" {
		fmt.eprintfln("gpu: %s", problem)
		return
	}
	return p, true
}

@(private)
finish_render_pipeline :: proc(vs, fs: ^MTL.Function, desc: Render_Pipeline_Desc) -> (p: Render_Pipeline, problem: string) {
	d := MTL.RenderPipelineDescriptor.alloc()->init()
	defer d->release()
	d->setVertexFunction(vs)
	if fs != nil do d->setFragmentFunction(fs)
	if desc.color != .None {
		c := d->colorAttachments()->object(0)
		c->setPixelFormat(native_format(desc.color))
		switch desc.blend {
		case .None:
		case .Alpha:
			c->setBlendingEnabled(true)
			c->setSourceRGBBlendFactor(.SourceAlpha)
			c->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
			c->setSourceAlphaBlendFactor(.One)
			c->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)
		case .Brightest:
			c->setBlendingEnabled(true)
			c->setRgbBlendOperation(.Max)
			c->setAlphaBlendOperation(.Max)
			c->setSourceRGBBlendFactor(.One)
			c->setDestinationRGBBlendFactor(.One)
			c->setSourceAlphaBlendFactor(.One)
			c->setDestinationAlphaBlendFactor(.One)
		}
	}
	for format, i in desc.more_colors {
		c := d->colorAttachments()->object(NS.UInteger(i + 1))
		c->setPixelFormat(native_format(format))
		if i >= len(desc.more_colors) - desc.untouched do c->setWriteMask({})
	}
	d->setDepthAttachmentPixelFormat(native_format(desc.depth))
	began := time.tick_now()
	state, err := ctx.device->newRenderPipelineStateWithDescriptor(d)
	count_pipeline(began)
	if state == nil do return {}, fmt.tprintf("%s: %s", desc.shader, err->localizedDescription()->odinString())
	p.native = state
	p.cull = desc.cull
	p.depth_clamp = desc.depth_clamp
	if desc.depth != .None {
		ds := MTL.DepthStencilDescriptor.alloc()->init()
		defer ds->release()
		ds->setDepthCompareFunction(desc.depth_equal ? .Equal : .GreaterEqual)
		ds->setDepthWriteEnabled(desc.depth_write)
		p.depth_state = ctx.device->newDepthStencilStateWithDescriptor(ds)
	}
	return
}

// ---------------------------------------------------------------- frame

@(private)
frame :: #force_inline proc() -> ^Frame {
	return &ctx.frames[ctx.index]
}

begin_frame :: proc() {
	f := frame()
	if f.cmd != nil {
		{
			profile.zone("wait for GPU", wait = true)
			f.cmd->waitUntilCompleted()
		}
		collect_stats(f)
		f.cmd->release()
	}
	f.used = 0
	f.pass_count = 0
	f.profile_index = profile.current_index()
	f.cmd = ctx.queue->commandBuffer()
	f.cmd->retain()
}

// Compute passes until `end_early` run beside the frames that the GPU is still busy with, instead of after all their compute passes.
// What this frame records after `end_early` waits for them. **Nothing watches what the two share**: they may only read what no frame in
// flight writes, and only write what none of them uses, so keep FRAMES_IN_FLIGHT sets of it.
// With `after_drawn` they first wait until the frame before has passed its `mark_drawn`, and may then write what it read until there.
begin_early :: proc(after_drawn := false) {
	if ctx.early_queue == nil {
		ctx.early_queue = ctx.device->newCommandQueue()
		ctx.early_done = ctx.device->newEvent()
	}
	frame().early = ctx.early_queue->commandBuffer()
	if after_drawn && ctx.drawn_count > 0 do frame().early->encodeWaitForEvent(ctx.drawn, ctx.drawn_count)
}

// Nothing that this frame records from here on reads what passes with `after_drawn` write.
mark_drawn :: proc() {
	if ctx.drawn == nil do ctx.drawn = ctx.device->newEvent()
	ctx.drawn_count += 1
	frame().cmd->encodeSignalEvent(ctx.drawn, ctx.drawn_count)
}

end_early :: proc() {
	f := frame()
	ctx.early_count += 1
	f.early->encodeSignalEvent(ctx.early_done, ctx.early_count)
	f.early->commit()
	f.early = nil
	f.cmd->encodeWaitForEvent(ctx.early_done, ctx.early_count)
}

// Returns false when no drawable is available, for example a hidden window.
acquire_surface :: proc() -> (t: Texture, ok: bool) {
	if ctx.layer == nil do return
	{
		profile.zone("wait for display", wait = true)
		ctx.drawable = ctx.layer->nextDrawable()
	}
	if ctx.drawable == nil do return
	native := ctx.drawable->texture()
	t.native = native
	t.desc = {
		width  = int(native->width()),
		height = int(native->height()),
		format = .BGRA8,
		usage  = {.Target},
	}
	return t, true
}

end_frame :: proc() {
	profile.zone("submit")
	f := frame()
	profile.counter("upload", f64(f.used), .Bytes)
	if ctx.drawable != nil {
		f.cmd->presentDrawable((^MTL.Drawable)(ctx.drawable))
		ctx.drawable = nil
	}
	f.cmd->commit()
	ctx.index = (ctx.index + 1) % FRAMES_IN_FLIGHT
}

wait_idle :: proc() {
	for &f in ctx.frames {
		// The frame that is being put together is not on its way yet, and would never be over.
		if f.cmd != nil && f.cmd->status() >= .Committed do f.cmd->waitUntilCompleted()
	}
}

// Records everything sent to the GPU until `stop_capture`, for Xcode to open and replay. The system only allows it for programs
// started with MTL_CAPTURE_ENABLED=1. The file, a .gputrace, must not exist yet.
start_capture :: proc(path: string) -> bool {
	NS.scoped_autoreleasepool()
	m := MTL.CaptureManager.sharedCaptureManager()
	if !m->supportsDestination(.GPUTraceDocument) {
		fmt.eprintln("gpu: start with MTL_CAPTURE_ENABLED=1 to record frames")
		return false
	}
	d := MTL.CaptureDescriptor.alloc()->init()
	defer d->release()
	name := ns_string(path)
	defer name->release()
	url := NS.URL.alloc()->initFileURLWithPath(name)
	defer url->release()
	d->setCaptureObject(ctx.device)
	d->setDestination(.GPUTraceDocument)
	d->setOutputURL(url)
	ok, err := m->startCaptureWithDescriptor(d)
	if !ok do fmt.eprintfln("gpu: cannot record frames: %s", err->localizedDescription()->odinString())
	return bool(ok)
}

stop_capture :: proc() {
	wait_idle()
	MTL.CaptureManager.sharedCaptureManager()->stopCapture()
}

// GPU time of the most recently finished frame, in milliseconds.
gpu_ms :: proc() -> f64 {
	return ctx.gpu_ms
}

// Hands the finished frame's timings to the profiler, on the CPU's clock.
@(private)
collect_stats :: proc(f: ^Frame) {
	if err := f.cmd->error(); err != nil {
		fmt.eprintfln("gpu: command buffer failed: %s", err->localizedDescription()->odinString())
	}
	begin, end := f64(f.cmd->GPUStartTime()), f64(f.cmd->GPUEndTime())
	ctx.gpu_ms = (end - clamp(ctx.gpu_end, begin, end)) * 1000 // see profile.gpu_ms
	ctx.gpu_end = end

	cpu, ticks_now: MTL.Timestamp
	ctx.device->sampleTimestamps(&cpu, &ticks_now)
	clock := profile.now()
	to_cpu := clock - i64(ticks_now)

	spans: [MAX_PASSES * 2]profile.Span
	n := 0
	if f.counters != nil && f.pass_count > 0 {
		data := f.counters->resolveCounterRange({location = 0, length = NS.UInteger(f.pass_count * SAMPLES)})
		if data != nil {
			ticks := ([^]u64)(data->bytes())
			latest: i64 // end of everything encoded so far
			external := -1
			for i in 0 ..< f.pass_count {
				if f.pass_external[i] {
					external = n
					spans[n] = {f.pass_names[i], .Compute, latest, latest}
					n += 1
					continue
				}
				for stage in 0 ..< (f.pass_render[i] ? 2 : 1) {
					a, b := ticks[i * SAMPLES + stage * 2], ticks[i * SAMPLES + stage * 2 + 1]
					if b <= a || b == max(u64) do continue
					kind: profile.Stage = !f.pass_render[i] ? .Compute : stage == 0 ? .Vertex : .Fragment
					spans[n] = {f.pass_names[i], kind, i64(a) + to_cpu, i64(b) + to_cpu}
					latest = max(latest, spans[n].end)
					if external >= 0 && kind != .Vertex {
						// Shading after the external pass has to wait for its result.
						spans[external].end = max(spans[external].begin, spans[n].begin)
						external = -1
					}
					n += 1
				}
			}
		}
	}
	// Command buffer times are in seconds on the clock `cpu` was read from.
	offset := clock - i64(cpu)
	profile.gpu_results(f.profile_index, i64(begin * 1e9) + offset, i64(end * 1e9) + offset, spans[:n])
	when #config(PROFILE_CLOCKS, false) {
		fmt.eprintfln("cpu=%d gpu=%d now=%d begin=%.0f first=%d", cpu, ticks_now, clock, begin * 1e9, n > 0 ? spans[0].begin - to_cpu : 0)
	}
}

// Copies into this frame's upload ring. The slice is valid for this frame only.
upload_bytes :: proc(data: []byte) -> Buffer_Slice {
	f := frame()
	offset := mem.align_forward_int(f.used, 256)
	fmt.assertf(offset + len(data) <= UPLOAD_SIZE, "gpu: upload ring is full")
	mem.copy_non_overlapping(&f.upload.mapped[offset], raw_data(data), len(data))
	f.used = offset + len(data)
	return {buffer = f.upload, offset = offset}
}

upload :: proc(value: ^$T) -> Buffer_Slice {
	return upload_bytes(mem.ptr_to_bytes(value))
}

upload_slice :: proc(values: []$T) -> Buffer_Slice {
	return upload_bytes(mem.slice_to_bytes(values))
}

// ---------------------------------------------------------------- passes

@(private)
register_pass :: proc(name: string, render: bool) -> (index: int, timed: bool) {
	f := frame()
	if f.counters == nil || f.pass_count >= MAX_PASSES do return 0, false
	index = f.pass_count
	f.pass_names[index] = name
	f.pass_render[index] = render
	f.pass_external[index] = false
	f.pass_count += 1
	return index, true
}

// Dispatches inside one compute pass run in order and see each other's writes.
begin_compute :: proc(name: string) {
	d := MTL.ComputePassDescriptor.computePassDescriptor()
	if i, timed := register_pass(name, false); timed {
		a := d->sampleBufferAttachments()->object(0)
		a->setSampleBuffer(frame().counters)
		a->setStartOfEncoderSampleIndex(NS.UInteger(i * SAMPLES))
		a->setEndOfEncoderSampleIndex(NS.UInteger(i * SAMPLES + 1))
	}
	cmd := frame().early != nil ? frame().early : frame().cmd
	ctx.compute = cmd->computeCommandEncoderWithDescriptor(d)
}

dispatch :: proc(p: Compute_Pipeline, b: Bindings, groups: [3]int) {
	bind_compute(p, b)
	ctx.compute->dispatchThreadgroups(native_size(groups), native_size(p.group))
}

// The number of groups is three u32 that the GPU wrote before.
dispatch_indirect :: proc(p: Compute_Pipeline, b: Bindings, groups: Buffer_Slice) {
	bind_compute(p, b)
	ctx.compute->dispatchThreadgroupsWithIndirectBuffer((^MTL.Buffer)(groups.buffer.native), NS.UInteger(groups.offset), native_size(p.group))
}

@(private)
native_size :: proc(v: [3]int) -> MTL.Size {
	return {NS.UInteger(v.x), NS.UInteger(v.y), NS.UInteger(v.z)}
}

@(private)
bind_compute :: proc(p: Compute_Pipeline, b: Bindings) {
	e := ctx.compute
	profile.counter("dispatches", 1)
	e->setComputePipelineState((^MTL.ComputePipelineState)(p.native))
	for s, i in b.buffers  do e->setBuffer((^MTL.Buffer)(s.buffer.native), NS.UInteger(s.offset), NS.UInteger(i))
	for t, i in b.textures do e->setTexture((^MTL.Texture)(t.native), NS.UInteger(i))
	for s, i in b.samplers do e->setSamplerState((^MTL.SamplerState)(s.native), NS.UInteger(i))
}

end_compute :: proc() {
	ctx.compute->endEncoding()
	ctx.compute = nil
}

// Fills the mips of textures from their full size.
// In the frame that is being recorded.
copy_buffer :: proc(from, to: Buffer, bytes: int) {
	e := frame().cmd->blitCommandEncoder()
	e->copyFromBuffer_sourceOffset_toBuffer_destinationOffset_size((^MTL.Buffer)(from.native), 0, (^MTL.Buffer)(to.native), 0, NS.UInteger(bytes))
	e->endEncoding()
}

// Copies from buffers, many in one go, in the frame that is being recorded. Draws before them still see the old content,
// draws after them the new.
begin_copies :: proc() { ctx.copies = frame().cmd->blitCommandEncoder() }

end_copies :: proc() {
	ctx.copies->endEncoding()
	ctx.copies = nil
}

copy_range :: proc(from: Buffer_Slice, to: Buffer, offset, bytes: int) {
	ctx.copies->copyFromBuffer_sourceOffset_toBuffer_destinationOffset_size((^MTL.Buffer)(from.buffer.native), NS.UInteger(from.offset), (^MTL.Buffer)(to.native), NS.UInteger(offset), NS.UInteger(bytes))
}

// Fills a square of a compressed texture. Its place and size are multiples of 4 pixels.
copy_blocks :: proc(from: Buffer_Slice, to: Texture, place: [2]int, side, layer, level: int) {
	row := side / 4 * (to.desc.format == .BC4 || to.desc.format == .BC1 ? 8 : 16)
	size := MTL.Size{NS.UInteger(side), NS.UInteger(side), 1}
	origin := MTL.Origin{NS.UInteger(place.x), NS.UInteger(place.y), 0}
	ctx.copies->copyFromBuffer_sourceOffset_sourceBytesPerRow_sourceBytesPerImage_sourceSize_toTexture_destinationSlice_destinationLevel_destinationOrigin((^MTL.Buffer)(from.buffer.native), NS.UInteger(from.offset),
		NS.UInteger(row), NS.UInteger(row * side / 4), size, (^MTL.Texture)(to.native), NS.UInteger(layer), NS.UInteger(level), origin)
}

// Moves a square to another texture of the same format, between begin_copies and end_copies.
copy_square :: proc(from, to: Texture, from_place, to_place: [2]int, side, from_layer, to_layer, level: int) {
	ctx.copies->copyFromTexture_sourceSlice_sourceLevel_sourceOrigin_sourceSize_toTexture_destinationSlice_destinationLevel_destinationOrigin(
		(^MTL.Texture)(from.native), NS.UInteger(from_layer), NS.UInteger(level), MTL.Origin{NS.UInteger(from_place.x), NS.UInteger(from_place.y), 0}, MTL.Size{NS.UInteger(side), NS.UInteger(side), 1},
		(^MTL.Texture)(to.native), NS.UInteger(to_layer), NS.UInteger(level), MTL.Origin{NS.UInteger(to_place.x), NS.UInteger(to_place.y), 0})
}

// `count` layers with all their mips, between begin_copies and end_copies.
copy_some_layers :: proc(from, to: Texture, from_layer, to_layer, count: int) {
	a, b := (^MTL.Texture)(from.native), (^MTL.Texture)(to.native)
	ctx.copies->copyFromTexture_sourceSlice_sourceLevel_toTexture_destinationSlice_destinationLevel_sliceCount_levelCount(a, NS.UInteger(from_layer), 0, b, NS.UInteger(to_layer), 0, NS.UInteger(count), a->mipmapLevelCount())
}

// One mip of a layer into one of the same size, between begin_copies and end_copies.
copy_mip :: proc(from, to: Texture, from_layer, to_layer, from_mip, to_mip: int) {
	size := MTL.Size{NS.UInteger(max(1, to.desc.width >> uint(to_mip))), NS.UInteger(max(1, to.desc.height >> uint(to_mip))), 1}
	ctx.copies->copyFromTexture_sourceSlice_sourceLevel_sourceOrigin_sourceSize_toTexture_destinationSlice_destinationLevel_destinationOrigin(
		(^MTL.Texture)(from.native), NS.UInteger(from_layer), NS.UInteger(from_mip), {}, size, (^MTL.Texture)(to.native), NS.UInteger(to_layer), NS.UInteger(to_mip), {})
}

// Fills one mip of a layer with blocks of 16 bytes, between begin_copies and end_copies.
fill_mip :: proc(from: Buffer_Slice, to: Texture, layer, mip: int) {
	w, h := max(1, to.desc.width >> uint(mip)), max(1, to.desc.height >> uint(mip))
	row := (w + 3) / 4 * 16
	ctx.copies->copyFromBuffer_sourceOffset_sourceBytesPerRow_sourceBytesPerImage_sourceSize_toTexture_destinationSlice_destinationLevel_destinationOrigin((^MTL.Buffer)(from.buffer.native), NS.UInteger(from.offset),
		NS.UInteger(row), NS.UInteger(row * ((h + 3) / 4)), {NS.UInteger(w), NS.UInteger(h), 1}, (^MTL.Texture)(to.native), NS.UInteger(layer), NS.UInteger(mip), {})
}

generate_mips :: proc(textures: ..Texture) {
	e := frame().cmd->blitCommandEncoder()
	for t in textures do e->generateMipmapsForTexture((^MTL.Texture)(t.native))
	e->endEncoding()
}

// Copies the first layers of an array, with their mips, to another of the same size.
copy_layers :: proc(from, to: Texture, layers: int) {
	e := frame().cmd->blitCommandEncoder()
	a, b := (^MTL.Texture)(from.native), (^MTL.Texture)(to.native)
	e->copyFromTexture_sourceSlice_sourceLevel_toTexture_destinationSlice_destinationLevel_sliceCount_levelCount(a, 0, 0, b, 0, 0, NS.UInteger(layers), a->mipmapLevelCount())
	e->endEncoding()
}

// `more_colors` are drawn to together with `color`. `layer` is the one to draw to in
// every target that is an array. With `keep`, that many of the first colors and the depth go on where an earlier pass
// left them, and only the others are cleared.
begin_render :: proc(name: string, color: Texture, depth: Texture = {}, load := Load.Clear, more_colors: []Texture = nil, layer := 0, keep_depth := false, keep := 0) {
	d := MTL.RenderPassDescriptor.renderPassDescriptor()
	for i in 0 ..= len(more_colors) {
		texture := i == 0 ? color : more_colors[i - 1]
		if texture.native == nil do continue
		c := d->colorAttachments()->object(NS.UInteger(i))
		c->setTexture((^MTL.Texture)(texture.native))
		if texture.desc.layers > 0 do c->setSlice(NS.UInteger(layer))
		switch i < keep ? .Keep : load {
		case .Clear:   c->setLoadAction(.Clear)
		case .Discard: c->setLoadAction(.DontCare)
		case .Keep:    c->setLoadAction(.Load)
		}
		c->setStoreAction(.Store)
		c->setClearColor({0, 0, 0, 0})
	}
	if depth.native != nil {
		z := d->depthAttachment()
		z->setTexture((^MTL.Texture)(depth.native))
		if depth.desc.layers > 0 do z->setSlice(NS.UInteger(layer))
		z->setLoadAction(keep_depth || keep > 0 ? .Load : .Clear)
		z->setStoreAction(.Store)
		z->setClearDepth(0) // reversed-Z: 0 is infinitely far
	}
	if i, timed := register_pass(name, true); timed {
		a := d->sampleBufferAttachments()->object(0)
		a->setSampleBuffer(frame().counters)
		a->setStartOfVertexSampleIndex(NS.UInteger(i * SAMPLES))
		a->setEndOfVertexSampleIndex(NS.UInteger(i * SAMPLES + 1))
		a->setStartOfFragmentSampleIndex(NS.UInteger(i * SAMPLES + 2))
		a->setEndOfFragmentSampleIndex(NS.UInteger(i * SAMPLES + 3))
	}
	ctx.render = frame().cmd->renderCommandEncoderWithDescriptor(d)
	ctx.render->setFrontFacingWinding(.CounterClockwise)
}

// Draws from here on go into this part of the target only, as if it were all of it.
set_area :: proc(x, y, width, height: int) {
	ctx.render->setViewport({f64(x), f64(y), f64(width), f64(height), 0, 1})
	ctx.render->setScissorRect({NS.UInteger(x), NS.UInteger(y), NS.UInteger(width), NS.UInteger(height)})
}

@(private)
bind_render :: proc(p: Render_Pipeline, b: Bindings) {
	e := ctx.render
	e->setRenderPipelineState((^MTL.RenderPipelineState)(p.native))
	if p.depth_state != nil do e->setDepthStencilState((^MTL.DepthStencilState)(p.depth_state))
	e->setCullMode(p.cull == .Back ? .Back : p.cull == .Front ? .Front : .None)
	e->setDepthClipMode(p.depth_clamp ? .Clamp : .Clip)
	for s, i in b.buffers {
		e->setVertexBuffer((^MTL.Buffer)(s.buffer.native), NS.UInteger(s.offset), NS.UInteger(i))
		e->setFragmentBuffer((^MTL.Buffer)(s.buffer.native), NS.UInteger(s.offset), NS.UInteger(i))
	}
	for t, i in b.textures {
		e->setVertexTexture((^MTL.Texture)(t.native), NS.UInteger(i))
		e->setFragmentTexture((^MTL.Texture)(t.native), NS.UInteger(i))
	}
	for s, i in b.samplers {
		e->setVertexSamplerState((^MTL.SamplerState)(s.native), NS.UInteger(i))
		e->setFragmentSamplerState((^MTL.SamplerState)(s.native), NS.UInteger(i))
	}
}

@(private)
count_draw :: proc(triangles: int) {
	profile.counter("draw calls", 1)
	profile.counter("triangles", f64(triangles))
}

draw :: proc(p: Render_Pipeline, b: Bindings, vertices: int, instances := 1) {
	bind_render(p, b)
	count_draw(vertices / 3 * instances)
	ctx.render->drawPrimitives(.Triangle, 0, NS.UInteger(vertices), NS.UInteger(instances))
}

draw_indexed_u16 :: proc(p: Render_Pipeline, b: Bindings, indices: Buffer, count, instances: int, first := 0) {
	bind_render(p, b)
	count_draw(count / 3 * instances)
	ctx.render->drawIndexedPrimitives(.Triangle, NS.UInteger(count), .UInt16, (^MTL.Buffer)(indices.native), NS.UInteger(first * size_of(u16)), NS.UInteger(instances))
}

draw_indexed_u32 :: proc(p: Render_Pipeline, b: Bindings, indices: Buffer, count, instances: int) {
	bind_render(p, b)
	count_draw(count / 3 * instances)
	ctx.render->drawIndexedPrimitives(.Triangle, NS.UInteger(count), .UInt32, (^MTL.Buffer)(indices.native), 0, NS.UInteger(instances))
}

// What the GPU writes for each draw of draw_indirect.
Draw_Arguments :: struct {
	indices, instances, first_index: u32,
	first_vertex:                    i32,
	first_instance:                  u32,
}

// Many draws with 32-bit indices whose Draw_Arguments the GPU wrote. They share
// all bindings but the last buffer, which moves on by `stride` bytes per draw.
draw_indirect :: proc(p: Render_Pipeline, b: Bindings, indices, arguments: Buffer, first, count, stride: int) {
	bind_render(p, b)
	profile.counter("draw calls", f64(count))
	last := len(b.buffers) - 1
	for i in first ..< first + count {
		offset := NS.UInteger(b.buffers[last].offset + i * stride)
		ctx.render->setVertexBufferOffset_atIndex(offset, NS.UInteger(last))
		ctx.render->setFragmentBufferOffset(offset, NS.UInteger(last))
		ctx.render->drawIndexedPrimitives_indexType_indexBuffer_indexBufferOffset_indirectBuffer_indirectBufferOffset(.Triangle, .UInt32,
			(^MTL.Buffer)(indices.native), 0, (^MTL.Buffer)(arguments.native), NS.UInteger(i * size_of(Draw_Arguments)))
	}
}

end_render :: proc() {
	ctx.render->endEncoding()
	ctx.render = nil
}

// Wrap each frame in this; Metal hands out autoreleased objects.
@(deferred_out = autorelease_end)
autorelease_scope :: proc() -> rawptr {
	return NS.AutoreleasePool.alloc()->init()
}

@(private)
autorelease_end :: proc(pool: rawptr) {
	(^NS.AutoreleasePool)(pool)->drain()
}
