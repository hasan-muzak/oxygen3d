#+build darwin
package gpu

import NS "core:sys/darwin/Foundation"
import CA "vendor:darwin/QuartzCore"
import MTL "vendor:darwin/Metal"
import "core:fmt"
import "core:mem"
import "core:os"

@(private)
UPLOAD_SIZE :: 16 * mem.Megabyte

// Timestamps per pass: vertex start and end, then fragment start and end.
// The GPU overlaps passes, so the stages are timed apart and then added.
@(private)
SAMPLES :: 4

@(private)
Frame :: struct {
	cmd:        ^MTL.CommandBuffer,
	upload:     Buffer,
	used:       int,
	counters:   ^MTL.CounterSampleBuffer,
	pass_names: [MAX_PASSES]string,
	pass_render: [MAX_PASSES]bool,
	pass_count: int,
}

@(private)
ctx: struct {
	device:     ^MTL.Device,
	queue:      ^MTL.CommandQueue,
	layer:      ^CA.MetalLayer,
	drawable:   ^CA.MetalDrawable,
	shader_dir: string,
	frames:     [FRAMES_IN_FLIGHT]Frame,
	index:      int,
	stats:      Frame_Stats,
	compute:    ^MTL.ComputeCommandEncoder,
	render:     ^MTL.RenderCommandEncoder,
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
	case .RGBA8:   return .RGBA8Unorm
	case .BGRA8:   return .BGRA8Unorm
	case .RGB10A2: return .RGB10A2Unorm
	case .RG32F:   return .RG32Float
	case .RGBA16F: return .RGBA16Float
	case .D32F:    return .Depth32Float
	}
	return .Invalid
}

@(private)
ns_string :: proc(s: string) -> ^NS.String {
	return NS.String.alloc()->initWithOdinString(s)
}

create_buffer :: proc(label: string, size: int, cpu_visible: bool) -> Buffer {
	options: MTL.ResourceOptions
	if !cpu_visible do options = {.StorageModePrivate}
	b := ctx.device->newBufferWithLength(NS.UInteger(size), options)
	fmt.assertf(b != nil, "gpu: could not allocate buffer '%s' (%d bytes)", label, size)
	name := ns_string(label)
	defer name->release()
	b->setLabel(name)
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
	return {native = t, desc = desc}
}

// Safe while frames are in flight: command buffers retain what they use.
destroy_texture :: proc(t: ^Texture) {
	if t.native != nil do (^MTL.Texture)(t.native)->release()
	t^ = {}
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

// Only valid after wait_idle, on a texture created with cpu_read.
read_texture :: proc(t: Texture, out: []byte, bytes_per_pixel: int) {
	assert(t.desc.cpu_read && len(out) >= t.desc.width * t.desc.height * bytes_per_pixel)
	region := MTL.Region{size = {NS.UInteger(t.desc.width), NS.UInteger(t.desc.height), 1}}
	(^MTL.Texture)(t.native)->getBytes(raw_data(out), NS.UInteger(t.desc.width * bytes_per_pixel), region, 0)
}

// ---------------------------------------------------------------- pipelines

@(private)
load_function :: proc(shader, entry: string) -> ^MTL.Function {
	path := fmt.tprintf("%s/%s.metal", ctx.shader_dir, shader)
	source, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		fmt.eprintfln("gpu: cannot read shader %s (%v)", path, read_err)
		return nil
	}
	text := ns_string(string(source))
	defer text->release()
	options := MTL.CompileOptions.alloc()->init()
	defer options->release()
	library, err := ctx.device->newLibraryWithSource(text, options)
	if library == nil {
		fmt.eprintfln("gpu: %s: %s", path, err->localizedDescription()->odinString())
		return nil
	}
	defer library->release()
	name := ns_string(entry)
	defer name->release()
	fn := library->newFunctionWithName(name)
	if fn == nil do fmt.eprintfln("gpu: %s has no entry point '%s'", path, entry)
	return fn
}

create_compute_pipeline :: proc(shader, entry: string, group: [3]int) -> (p: Compute_Pipeline, ok: bool) {
	NS.scoped_autoreleasepool()
	fn := load_function(shader, entry)
	if fn == nil do return
	defer fn->release()
	state, err := ctx.device->newComputePipelineStateWithFunction(fn)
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

	d := MTL.RenderPipelineDescriptor.alloc()->init()
	defer d->release()
	d->setVertexFunction(vs)
	if fs != nil do d->setFragmentFunction(fs)
	if desc.color != .None do d->colorAttachments()->object(0)->setPixelFormat(native_format(desc.color))
	d->setDepthAttachmentPixelFormat(native_format(desc.depth))
	state, err := ctx.device->newRenderPipelineStateWithDescriptor(d)
	if state == nil {
		fmt.eprintfln("gpu: %s: %s", desc.shader, err->localizedDescription()->odinString())
		return
	}
	p.native = state
	p.cull = desc.cull
	if desc.depth != .None {
		ds := MTL.DepthStencilDescriptor.alloc()->init()
		defer ds->release()
		ds->setDepthCompareFunction(.GreaterEqual)
		ds->setDepthWriteEnabled(desc.depth_write)
		p.depth_state = ctx.device->newDepthStencilStateWithDescriptor(ds)
	}
	return p, true
}

// ---------------------------------------------------------------- frame

@(private)
frame :: #force_inline proc() -> ^Frame {
	return &ctx.frames[ctx.index]
}

begin_frame :: proc() {
	f := frame()
	if f.cmd != nil {
		f.cmd->waitUntilCompleted()
		collect_stats(f)
		f.cmd->release()
	}
	f.used = 0
	f.pass_count = 0
	f.cmd = ctx.queue->commandBuffer()
	f.cmd->retain()
}

// Returns false when no drawable is available, for example a hidden window.
acquire_surface :: proc() -> (t: Texture, ok: bool) {
	if ctx.layer == nil do return
	ctx.drawable = ctx.layer->nextDrawable()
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
	f := frame()
	if ctx.drawable != nil {
		f.cmd->presentDrawable((^MTL.Drawable)(ctx.drawable))
		ctx.drawable = nil
	}
	f.cmd->commit()
	ctx.index = (ctx.index + 1) % FRAMES_IN_FLIGHT
}

wait_idle :: proc() {
	for &f in ctx.frames {
		if f.cmd != nil do f.cmd->waitUntilCompleted()
	}
}

// Timings of the most recently finished frame.
stats :: proc() -> ^Frame_Stats {
	return &ctx.stats
}

@(private)
collect_stats :: proc(f: ^Frame) {
	if err := f.cmd->error(); err != nil {
		fmt.eprintfln("gpu: command buffer failed: %s", err->localizedDescription()->odinString())
	}
	s := &ctx.stats
	s.gpu_ms = (f64(f.cmd->GPUEndTime()) - f64(f.cmd->GPUStartTime())) * 1000
	s.count = 0
	if f.counters == nil || f.pass_count == 0 do return
	data := f.counters->resolveCounterRange({location = 0, length = NS.UInteger(f.pass_count * SAMPLES)})
	if data == nil do return
	ticks := ([^]u64)(data->bytes())
	for i in 0 ..< f.pass_count {
		ms: f64
		for stage in 0 ..< (f.pass_render[i] ? 2 : 1) {
			a, b := ticks[i * SAMPLES + stage * 2], ticks[i * SAMPLES + stage * 2 + 1]
			if b > a && b != max(u64) do ms += f64(b - a) / 1e6
		}
		s.passes[i] = {name = f.pass_names[i], ms = ms}
	}
	s.count = f.pass_count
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
	ctx.compute = frame().cmd->computeCommandEncoderWithDescriptor(d)
}

dispatch :: proc(p: Compute_Pipeline, b: Bindings, groups: [3]int) {
	e := ctx.compute
	e->setComputePipelineState((^MTL.ComputePipelineState)(p.native))
	for s, i in b.buffers  do e->setBuffer((^MTL.Buffer)(s.buffer.native), NS.UInteger(s.offset), NS.UInteger(i))
	for t, i in b.textures do e->setTexture((^MTL.Texture)(t.native), NS.UInteger(i))
	for s, i in b.samplers do e->setSamplerState((^MTL.SamplerState)(s.native), NS.UInteger(i))
	size :: proc(v: [3]int) -> MTL.Size {
		return {NS.UInteger(v.x), NS.UInteger(v.y), NS.UInteger(v.z)}
	}
	e->dispatchThreadgroups(size(groups), size(p.group))
}

end_compute :: proc() {
	ctx.compute->endEncoding()
	ctx.compute = nil
}

// Leave `color` empty for a depth-only pass. `layer` picks the slice of a depth array.
begin_render :: proc(name: string, color: Texture, depth: Texture = {}, clear := true, layer := 0) {
	d := MTL.RenderPassDescriptor.renderPassDescriptor()
	if color.native != nil {
		c := d->colorAttachments()->object(0)
		c->setTexture((^MTL.Texture)(color.native))
		c->setLoadAction(clear ? .Clear : .DontCare)
		c->setStoreAction(.Store)
		c->setClearColor({0, 0, 0, 0})
	}
	if depth.native != nil {
		z := d->depthAttachment()
		z->setTexture((^MTL.Texture)(depth.native))
		z->setSlice(NS.UInteger(layer))
		z->setLoadAction(.Clear)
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

@(private)
bind_render :: proc(p: Render_Pipeline, b: Bindings) {
	e := ctx.render
	e->setRenderPipelineState((^MTL.RenderPipelineState)(p.native))
	if p.depth_state != nil do e->setDepthStencilState((^MTL.DepthStencilState)(p.depth_state))
	e->setCullMode(p.cull == .Back ? .Back : .None)
	for s, i in b.buffers {
		e->setVertexBuffer((^MTL.Buffer)(s.buffer.native), NS.UInteger(s.offset), NS.UInteger(i))
		e->setFragmentBuffer((^MTL.Buffer)(s.buffer.native), NS.UInteger(s.offset), NS.UInteger(i))
	}
	for t, i in b.textures {
		e->setVertexTexture((^MTL.Texture)(t.native), NS.UInteger(i))
		e->setFragmentTexture((^MTL.Texture)(t.native), NS.UInteger(i))
	}
	for s, i in b.samplers do e->setFragmentSamplerState((^MTL.SamplerState)(s.native), NS.UInteger(i))
}

draw :: proc(p: Render_Pipeline, b: Bindings, vertices: int) {
	bind_render(p, b)
	ctx.render->drawPrimitives(.Triangle, 0, NS.UInteger(vertices))
}

draw_indexed_u16 :: proc(p: Render_Pipeline, b: Bindings, indices: Buffer, count, instances: int) {
	bind_render(p, b)
	ctx.render->drawIndexedPrimitives(.Triangle, NS.UInteger(count), .UInt16, (^MTL.Buffer)(indices.native), 0, NS.UInteger(instances))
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
