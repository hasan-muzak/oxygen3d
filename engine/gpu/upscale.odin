package gpu

import "core:strings"

// Upscalers that belong to a platform or come from a maker of GPUs. The renderer only knows this file: it asks the
// backend which ones work here, and hands every one of them the same inputs. A backend adds one by putting it into
// the list that upscalers() returns and answering to its name in create_upscaler and upscale.
//
// So far there are the two of MetalFX, in metalfx.odin. What others would need is all here already:
//   DLSS and XeSS   color, depth, motion, jitter and restart, and `doubt` as the bias towards this frame
//   FSR 2 and later the same, with `doubt` as the reactive mask
//   FSR 1 and NIS   color only, after tone mapping: a spatial one
// They need their makers' libraries and a backend for Vulkan or Direct3D 12, neither of which is part of this build,
// so none of them is in any list.

Upscaler_Kind :: enum {
	Spatial,  // a finished picture that is already smooth, as seen on a display
	Temporal, // jittered frames in linear light; also does the anti-aliasing
}

Upscaler_Info :: struct {
	name:     string,
	kind:     Upscaler_Kind,
	smallest: f32, // width of the input as a share of that of the output, at least
}

Upscaler_Desc :: struct {
	name:                         string,
	input:                        [2]int, // the most pixels it will ever get
	lowest:                       f32,    // the input may become as small as this share of the output; 0 keeps its size
	output:                       [2]int,
	color, depth, motion, doubt, result: Format, // a spatial one only looks at the first and the last
}

Upscaler :: struct {
	native: rawptr,
	info:   Upscaler_Info,
	desc:   Upscaler_Desc,
	padded: [4]Texture, // copies of smaller inputs, for a backend that needs textures of one size
}

Upscale_Inputs :: struct {
	color:   Texture,
	depth:   Texture, // reversed: 0 is infinitely far away
	motion:  Texture, // position in the last frame minus now, in shares of the screen, x right and y down, without jitter
	doubt:   Texture, // 1 where the past is worth nothing, 0 where it can be trusted
	output:  Texture, // has to be created with .Storage and .Target
	jitter:  [2]f32,  // how far the image was shifted this frame, in pixels right and down
	restart: bool,    // forget everything
}

// The one with a name among those that work here. Capitals do not matter, and - and _ stand for a space.
find_upscaler :: proc(name: string) -> (info: Upscaler_Info, ok: bool) {
	same :: proc(a, b: string) -> bool {
		if len(a) != len(b) do return false
		for i in 0 ..< len(a) {
			x, y := a[i], b[i]
			if x == '-' || x == '_' do x = ' '
			if y == '-' || y == '_' do y = ' '
			if x != y && !strings.equal_fold(a[i:i + 1], b[i:i + 1]) do return false
		}
		return true
	}
	if name == "" do return
	for u in upscalers() do if same(u.name, name) do return u, true
	return
}
