#+build darwin
package gpu

import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import MTLFX "vendor:darwin/MetalFX"
import "core:fmt"

// Apple's upscalers. The rules are in the headers of the framework, MTLFXTemporalScaler.h and MTLFXSpatialScaler.h.

@(private = "file")
SPATIAL :: "MetalFX Spatial"
@(private = "file")
TEMPORAL :: "MetalFX Temporal"

@(private = "file")
offered: struct {
	asked: bool,
	list:  [2]Upscaler_Info,
	count: int,
}

@(private = "file")
system_is :: proc(major, minor: int) -> bool {
	return bool(NS.ProcessInfo.processInfo()->isOperatingSystemAtLeastVersion({NS.Integer(major), NS.Integer(minor), 0}))
}

// What this GPU and this system can do.
upscalers :: proc() -> []Upscaler_Info {
	if !offered.asked && ctx.device != nil {
		offered.asked = true
		if system_is(13, 0) {
			add :: proc(info: Upscaler_Info) {
				offered.list[offered.count] = info
				offered.count += 1
			}
			if MTLFX.SpatialScalerDescriptor.supportsDevice(ctx.device) do add({SPATIAL, .Spatial, 0.25})
			if MTLFX.TemporalScalerDescriptor.supportsDevice(ctx.device) {
				most: f32 = system_is(14, 0) ? f32(MTLFX.TemporalScalerDescriptor.supportedInputContentMaxScaleForDevice(ctx.device)) : 2
				add({TEMPORAL, .Temporal, 1 / max(most, 1)})
			}
		}
	}
	return offered.list[:offered.count]
}

// False when the sizes or formats do not work here; the reason is printed.
create_upscaler :: proc(desc: Upscaler_Desc) -> (u: Upscaler, ok: bool) {
	NS.scoped_autoreleasepool()
	info, there := find_upscaler(desc.name)
	if !there {
		fmt.eprintfln("gpu: there is no upscaler %s here", desc.name)
		return
	}
	// Inside, it works with parts of these sizes and stops the program when one of them comes out as zero.
	if min(desc.input.x, desc.input.y, desc.output.x, desc.output.y) < 32 {
		fmt.eprintfln("gpu: %dx%d is too small for %s", desc.output.x, desc.output.y, info.name)
		return
	}
	u.info, u.desc = info, desc
	switch info.kind {
	case .Spatial:
		d := MTLFX.SpatialScalerDescriptor.alloc()->init()
		defer d->release()
		d->setColorTextureFormat(native_format(desc.color))
		d->setOutputTextureFormat(native_format(desc.result))
		d->setInputWidth(NS.UInteger(desc.input.x))
		d->setInputHeight(NS.UInteger(desc.input.y))
		d->setOutputWidth(NS.UInteger(desc.output.x))
		d->setOutputHeight(NS.UInteger(desc.output.y))
		d->setColorProcessingMode(.Perceptual)
		u.native = d->newSpatialScalerWithDevice(ctx.device)
	case .Temporal:
		d := MTLFX.TemporalScalerDescriptor.alloc()->init()
		defer d->release()
		d->setColorTextureFormat(native_format(desc.color))
		d->setDepthTextureFormat(native_format(desc.depth))
		d->setMotionTextureFormat(native_format(desc.motion))
		d->setOutputTextureFormat(native_format(desc.result))
		d->setInputWidth(NS.UInteger(desc.input.x))
		d->setInputHeight(NS.UInteger(desc.input.y))
		d->setOutputWidth(NS.UInteger(desc.output.x))
		d->setOutputHeight(NS.UInteger(desc.output.y))
		// Colours arrive exposed already, so one more factor would be wrong.
		d->setAutoExposureEnabled(false)
		// Without this the first frames run on a slower version, which would show up as a hitch.
		d->setRequiresSynchronousInitialization(true)
		if desc.lowest > 0 {
			// These say how much larger the output is than the input.
			low := f32(desc.output.x) / f32(desc.input.x)
			d->setInputContentPropertiesEnabled(true)
			d->setInputContentMinScale(low)
			d->setInputContentMaxScale(max(low, 1 / max(desc.lowest, info.smallest)))
		}
		if desc.doubt != .None && system_is(14, 4) {
			d->setReactiveMaskTextureEnabled(true)
			d->setReactiveMaskTextureFormat(native_format(desc.doubt))
		}
		s := d->newTemporalScalerWithDevice(ctx.device)
		if s != nil do s->setDepthReversed(true)
		u.native = s
	}
	if u.native == nil {
		fmt.eprintfln("gpu: %s cannot make %dx%d out of %dx%d", info.name, desc.output.x, desc.output.y, desc.input.x, desc.input.y)
		u = {}
		return
	}
	return u, true
}

destroy_upscaler :: proc(u: ^Upscaler) {
	if u.native != nil do (^NS.Object)(u.native)->release()
	for &t in u.padded do destroy_texture(&t)
	u^ = {}
}

// Its size and formats have to be those of the description; the inputs may be smaller, if that said so.
upscale :: proc(u: ^Upscaler, inputs: Upscale_Inputs) {
	in_ := [4]Texture{inputs.color, inputs.depth, inputs.motion, inputs.doubt}
	w, h := inputs.color.desc.width, inputs.color.desc.height
	if w != u.desc.input.x || h != u.desc.input.y {
		// MetalFX wants textures of the size it was made for, with the content in their first corner.
		e := frame().cmd->blitCommandEncoder()
		for &t, i in in_ {
			if t.native == nil do continue
			p := &u.padded[i]
			if p.native == nil do p^ = create_texture({label = "upscaler", width = u.desc.input.x, height = u.desc.input.y, format = t.desc.format, usage = {.Sampled, .Target}})
			e->copyFromTexture_sourceSlice_sourceLevel_sourceOrigin_sourceSize_toTexture_destinationSlice_destinationLevel_destinationOrigin(
				(^MTL.Texture)(t.native), 0, 0, {}, {NS.UInteger(w), NS.UInteger(h), 1}, (^MTL.Texture)(p.native), 0, 0, {})
			t = p^
		}
		e->endEncoding()
	}
	// The upscaler brings its own passes, so its time is worked out from the passes around it; see collect_stats.
	if i, timed := register_pass("upscale", false); timed do frame().pass_external[i] = true
	native :: proc(t: Texture) -> ^MTL.Texture { return (^MTL.Texture)(t.native) }
	switch u.info.kind {
	case .Spatial:
		s := (^MTLFX.SpatialScaler)(u.native)
		s->setColorTexture(native(in_[0]))
		s->setInputContentWidth(NS.UInteger(w))
		s->setInputContentHeight(NS.UInteger(h))
		s->setOutputTexture(native(inputs.output))
		s->encodeToCommandBuffer(frame().cmd)
	case .Temporal:
		s := (^MTLFX.TemporalScaler)(u.native)
		s->setColorTexture(native(in_[0]))
		s->setDepthTexture(native(in_[1]))
		s->setMotionTexture(native(in_[2]))
		if u.desc.doubt != .None && system_is(14, 4) do s->setReactiveMaskTexture(native(in_[3]))
		if u.desc.lowest > 0 {
			s->setInputContentWidth(NS.UInteger(w))
			s->setInputContentHeight(NS.UInteger(h))
		}
		// Motion is in shares of the screen, and it wants pixels of the input.
		s->setMotionVectorScaleX(f32(w))
		s->setMotionVectorScaleY(f32(h))
		s->setJitterOffsetX(inputs.jitter.x)
		s->setJitterOffsetY(inputs.jitter.y)
		s->setReset(inputs.restart)
		s->setOutputTexture(native(inputs.output))
		s->encodeToCommandBuffer(frame().cmd)
	}
}
