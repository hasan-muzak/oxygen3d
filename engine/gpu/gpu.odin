// Thin GPU layer. Nothing outside this package may see a backend type.
//
// Binding rule shared by every backend: a shader's global parameters are bound
// in declaration order, counted separately for buffers, textures and samplers.
package gpu

FRAMES_IN_FLIGHT :: 3
MAX_PASSES       :: 32

Format :: enum {
	None,
	RGBA8,
	BGRA8,
	RGB10A2,
	RG32F,
	RGBA16F,
	D32F,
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
	cpu_read: bool,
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
}

Render_Pipeline_Desc :: struct {
	shader:       string, // file name in the shader directory, without extension
	vertex:       string,
	fragment:     string, // empty for depth only
	color:        Format,
	depth:        Format,
	depth_write:  bool, // depth test is reversed-Z (greater or equal)
	cull:         Cull,
}

Render_Pipeline :: struct {
	native:      rawptr,
	depth_state: rawptr,
	cull:        Cull,
}

Bindings :: struct {
	buffers:  []Buffer_Slice,
	textures: []Texture,
	samplers: []Sampler,
}

Pass_Timing :: struct {
	name: string,
	ms:   f64,
}

Frame_Stats :: struct {
	gpu_ms: f64, // start to end of the whole frame on the GPU
	passes: [MAX_PASSES]Pass_Timing,
	count:  int,
}
