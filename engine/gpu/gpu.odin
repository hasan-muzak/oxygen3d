// Thin GPU layer. Nothing outside this package may see a backend type.
//
// Binding rule shared by every backend: a shader's global parameters are bound
// in declaration order, counted separately for buffers, textures and samplers.
package gpu

FRAMES_IN_FLIGHT :: 3
MAX_PASSES       :: 64

Format :: enum {
	None,
	R8,
	RG8,
	RGBA8,
	BGRA8,
	RGB10A2,
	R16F,
	RG16F,
	R32F,
	RG32F,
	RGBA16F,
	D32F,
	BC3, // from here on compressed, 4 x 4 pixels at a time, and only for sampling. 16 bytes
	BC1, // colours without alpha, 8 bytes
	BC4, // one channel, 8 bytes
	BC5, // two channels, 16 bytes
	BC7, // four channels, 16 bytes
	BC6H, // light without alpha, 16 bytes
}

Usage :: enum {
	Sampled,
	Storage,
	Target,
}

Texture_Desc :: struct {
	label:    string,
	width:    int,
	height:   int,
	depth:    int, // > 1 makes a 3D texture
	layers:   int, // > 0 makes a 2D array
	format:   Format,
	usage:    bit_set[Usage],
	cpu_read: bool, // readable and writable by the CPU
	mips:     bool, // smaller copies down to one texel; see generate_mips
	levels:   int,  // or only so many, with the full size
}

Texture :: struct {
	native: rawptr,
	desc:   Texture_Desc,
}

Buffer :: struct {
	native: rawptr,
	mapped: [^]byte, // nil for GPU-only buffers
	size:   int,
}

Buffer_Slice :: struct {
	buffer: Buffer,
	offset: int,
}

Sampler :: struct {
	native: rawptr,
}

Compute_Pipeline :: struct {
	native: rawptr,
	group:  [3]int,
}

Cull :: enum {
	None,
	Back,
	Front,
}

Blend :: enum {
	None,
	Alpha,
	Brightest, // of the new and the old
}

Render_Pipeline_Desc :: struct {
	shader:       string, // file name in the shader directory, without extension
	vertex:       string,
	fragment:     string, // empty for depth only
	color:        Format,
	more_colors:  []Format, // of the targets after the first
	untouched:    int,      // that many of the last targets are bound but keep their content
	depth:        Format,
	depth_write:  bool, // depth test is reversed-Z (greater or equal)
	depth_equal:  bool, // only what an earlier draw left as the nearest
	depth_clamp:  bool, // things before or behind the depth range stay visible at its ends
	cull:         Cull,
	blend:        Blend,
}

// What happens to the old content of a color target.
Load :: enum {
	Clear,
	Discard,
	Keep,
}

Render_Pipeline :: struct {
	native:      rawptr,
	depth_state: rawptr,
	cull:        Cull,
	depth_clamp: bool,
}

Bindings :: struct {
	buffers:  []Buffer_Slice,
	textures: []Texture,
	samplers: []Sampler,
}

// GPU memory held under one label.
Memory :: struct {
	label: string,
	bytes: int,
	count: int,
}

// A texture that exists now.
Held_Texture :: struct {
	native:        rawptr,
	label:         string,
	width, height: int,
	bytes:         int,
	flat:          bool, // neither 3D nor an array
}
