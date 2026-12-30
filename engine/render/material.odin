package render

import "../gpu"
import "../texture"
import "core:encoding/json"
import "core:fmt"
import "core:image"
import "core:image/jpeg"
import "core:image/png"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:path/filepath"

// Landscape auto material: layers of ground such as grass, rock and snow, and
// rules that say where each one lies, from the slope, the height and the masks
// of the world. A JSON file next to the textures holds both.

// Imported for the file types they add to core:image.
_ :: jpeg
_ :: png

// These match shaders/material.slang.
MAX_LAYERS :: 8
MAX_RULES  :: 16
@(private)
LAYER_TEXTURE :: 1024

// What a rule can look at.
@(private)
Input :: enum {
	Slope,    // degrees
	Height,   // metres above zero
	Forest,   // the rest are masks from 0 to 1
	Moisture,
	Cold,
	Sand,
	Hollow, // -1 for crests, 1 for holes; only landscapes know it, as the next one
	Flow,   // water that runs here, from 0 to 1
	Shade,  // 1 for walls that never see the sun, 0 for flat ground, -1 for those that always do
}

@(private)
Layer_Info :: struct {
	average: [4]f32, // rgb: mean colour, w: 1 / size (1/m)
	offset:  [4]f32, // xyz: the camera's place in the texture, w: strength of the normals
	more:    [4]f32, // x: how softly it meets the others, y: number of its pictures in the pages
	tint:    [4]f32, // of pictures in pages; the others have it in them
}

// Must match Rule in shaders/material.slang.
@(private)
Rule :: struct {
	info:  [4]f32,      // x: layer, y: how much the edge breaks up
	ramps: [12][2]f32,  // the weight is (value - x) * y, one pair per input
}

// Outlives the renderer, like the maps.
Material :: struct {
	colors:  gpu.Texture, // rgb: square root of the colour, a: height
	details: gpu.Texture, // xy: normal, z: roughness, w: occlusion
	rules:   gpu.Buffer,
	layers:  [MAX_LAYERS]Layer_Info,
	sizes:   [MAX_LAYERS]f64,
	fresh:   bool, // smaller copies of the textures are still missing
	pages:   ^Textures, // instead of `colors` and `details`; may be nil
	grass:   [MAX_LAYERS]Grass_Kind, // what grows on each layer; no blades for nothing
	grows:   bool, // something does
}

// Grass that grows on a layer.
Grass_Rule :: struct {
	blades:    f32,    // on a square metre
	height:    [2]f32, // metres
	width:     f32,    // metres
	tip, root: [3]f32, // colours
	dry:       f32,    // share of straw, 0 to 1
	stiff:     f32,    // against the wind; 1 as usual
}

// `problem` is empty on success and lives in the temporary allocator. With `pages` only what is seen of the textures lies in
// memory; close them after this.
load_material :: proc(path: string, pages: ^Textures = nil) -> (m: Material, problem: string) {
	File :: struct {
		layers: []struct {
			name:   string,
			folder: string,
			size:   f64,
			tint:   Maybe([3]f32),
			bump:   Maybe(f32),
			grass:  Maybe(Grass_Rule),
			soft:   Maybe(f32), // 0.02 for stones that stick out with hard edges, 0.25 as usual, 1 for snow or sand that blows over
		},
		rules: []struct {
			layer:   string,
			breakup: f32,
			slope, height, forest, moisture, cold, sand, hollow, flow, shade: Maybe([2]f32),
		},
	}
	context.allocator = context.temp_allocator
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return {}, fmt.tprintf("cannot read %s (%v)", path, err)
	file: File
	if wrong := json.unmarshal(text, &file); wrong != nil do return {}, fmt.tprintf("%s: %v", path, wrong)
	if len(file.layers) == 0 || len(file.layers) > MAX_LAYERS do return {}, fmt.tprintf("%s must have 1 to %d layers", path, MAX_LAYERS)
	if len(file.rules) == 0 || len(file.rules) > MAX_RULES do return {}, fmt.tprintf("%s must have 1 to %d rules", path, MAX_RULES)

	rules: [MAX_RULES]Rule
	for rule, i in file.rules {
		at := -1
		for layer, k in file.layers do if layer.name == rule.layer do at = k
		if at < 0 do return {}, fmt.tprintf("%s: a rule names the unknown layer \"%s\"", path, rule.layer)
		rules[i].info = {f32(at), rule.breakup, 0, 0}
		inputs := [Input]Maybe([2]f32) {
			.Slope = rule.slope, .Height = rule.height,
			.Forest = rule.forest, .Moisture = rule.moisture, .Cold = rule.cold, .Sand = rule.sand,
			.Hollow = rule.hollow, .Flow = rule.flow, .Shade = rule.shade,
		}
		for input, k in inputs {
			// Without a ramp the weight is 1 whatever the value.
			rules[i].ramps[k] = {-1e9, 1}
			if r, set := input.?; set {
				if r[0] == r[1] do return {}, fmt.tprintf("%s: the two ends of %v for \"%s\" are the same", path, k, rule.layer)
				rules[i].ramps[k] = {r[0], 1 / (r[1] - r[0])}
			}
		}
		rules[i].ramps[11] = {f32(len(file.rules)), 0}
	}

	for layer, i in file.layers do if g, there := layer.grass.?; there {
		if !(g.blades > 0) || g.blades > 2000 || !(g.height[0] > 0) || g.height[1] < g.height[0] || g.height[1] > 1.4 || !(g.width > 0) || g.width > 0.05 {
			return {}, fmt.tprintf("%s: the grass of \"%s\" needs 1 to 2000 blades, a height from low to high up to 1.4 m and a width up to 0.05 m", path, layer.name)
		}
		m.grass[i] = {
			shape = {g.blades, g.height[0], g.height[1], g.width},
			tip   = {g.tip.r, g.tip.g, g.tip.b, clamp(g.dry, 0, 1)},
			root  = {g.root.r, g.root.g, g.root.b, g.stiff > 0 ? g.stiff : 1},
		}
		m.grows = true
	}
	for layer in file.layers do if layer.size <= 0 do return {}, fmt.tprintf("%s: \"%s\" needs a size in metres", path, layer.name)
	if pages != nil {
		folders: [MAX_LAYERS]string
		for layer, i in file.layers do folders[i], _ = filepath.join({filepath.dir(path), layer.folder != "" ? layer.folder : layer.name})
		headers: []texture.Header
		if headers, problem = cook_folders(pages, folders[:len(file.layers)]); problem != "" do return {}, problem
		m.pages = pages
		for layer, i in file.layers {
			tint := layer.tint.? or_else {1, 1, 1}
			mean := texture.mean_light(&headers[i], tint)
			m.layers[i] = layer_info(mean, layer.size, layer.bump.? or_else 1, layer.soft.? or_else 0.25)
			m.layers[i].more.y = f32(need_sheet(pages, folders[i], .Folder))
			m.layers[i].tint.rgb = tint
			m.sizes[i] = layer.size
		}
		make_rules(&m, rules)
		return
	}

	N :: LAYER_TEXTURE
	colors, details: [MAX_LAYERS][]byte
	for layer, i in file.layers {
		folder, _ := filepath.join({filepath.dir(path), layer.folder != "" ? layer.folder : layer.name})
		color, normal, arm, height: []byte
		if color, problem = load_picture(folder, "color"); problem != "" do return {}, problem
		if normal, problem = load_picture(folder, "normal"); problem != "" do return {}, problem
		if arm, problem = load_picture(folder, "arm"); problem != "" do return {}, problem
		if height, problem = load_picture(folder, "height"); problem != "" do return {}, problem

		tint := layer.tint.? or_else {1, 1, 1}
		// Colour files are sRGB; the shaders work with the square root of light.
		table: [3][256]u8
		linear: [3][256]f32
		for k in 0 ..< 3 do for v in 0 ..< 256 {
			s := f32(v) / 255
			linear[k][v] = clamp((s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4)) * tint[k], 0, 1)
			table[k][v] = u8(math.sqrt(linear[k][v]) * 255 + 0.5)
		}
		colors[i], details[i] = make([]byte, N * N * 4), make([]byte, N * N * 4)
		sum: [3]f64
		for p in 0 ..< N * N {
			from := p * 3
			for k in 0 ..< 3 {
				colors[i][p * 4 + k] = table[k][color[from + k]]
				sum[k] += f64(linear[k][color[from + k]])
			}
			colors[i][p * 4 + 3] = height[from]
			details[i][p * 4 + 0] = normal[from]
			details[i][p * 4 + 1] = normal[from + 1]
			details[i][p * 4 + 2] = arm[from + 1]
			details[i][p * 4 + 3] = arm[from]
		}
		mean := sum / (N * N)
		m.layers[i] = layer_info({f32(mean.x), f32(mean.y), f32(mean.z)}, layer.size, layer.bump.? or_else 1, layer.soft.? or_else 0.25)
		m.sizes[i] = layer.size
	}

	pictures :: proc(label: string, layers: int) -> gpu.Texture {
		return gpu.create_texture({
			label = label, width = LAYER_TEXTURE, height = LAYER_TEXTURE, layers = layers,
			format = .RGBA8, usage = {.Sampled}, cpu_read = true, mips = true,
		})
	}
	m.colors = pictures("ground colors", len(file.layers))
	m.details = pictures("ground details", len(file.layers))
	for i in 0 ..< len(file.layers) {
		gpu.write_texture(m.colors, colors[i], 4, i)
		gpu.write_texture(m.details, details[i], 4, i)
	}
	make_rules(&m, rules)
	m.fresh = true
	return
}

@(private = "file")
layer_info :: proc(mean: [3]f32, size: f64, bump, soft: f32) -> (l: Layer_Info) {
	l.average.rgb, l.average.w = mean, f32(1 / size)
	l.offset.w, l.more.x = bump, clamp(soft, 0.01, 2)
	return
}

@(private = "file")
make_rules :: proc(m: ^Material, rules: [MAX_RULES]Rule) {
	m.rules = gpu.create_buffer("ground rules", size_of(Material_Rules), true)
	(^Material_Rules)(m.rules.mapped)^ = {rules = rules, layers = m.layers}
}

// Must match Ground_Rules in shaders/material.slang.
@(private)
Material_Rules :: struct {
	rules:  [MAX_RULES]Rule,
	layers: [MAX_LAYERS]Layer_Info,
}

destroy_material :: proc(m: ^Material) {
	gpu.wait_idle()
	gpu.destroy_texture(&m.colors)
	gpu.destroy_texture(&m.details)
	gpu.destroy_buffer(&m.rules)
	m^ = {}
}

// Three channels at the size of the layer textures, in the temporary allocator.
@(private)
load_picture :: proc(folder, name: string) -> (pixels: []byte, problem: string) {
	path: string
	for ending in ([?]string{"png", "jpg", "jpeg"}) {
		joined, _ := filepath.join({folder, fmt.tprintf("%s.%s", name, ending)}, context.temp_allocator)
		if os.exists(joined) do path = joined
	}
	if path == "" do return nil, fmt.tprintf("no %s.jpg or .png in %s", name, folder)
	return read_picture(path, 3)
}

// The same for one file, with three or four channels. Without an alpha of its own a picture is solid.
@(private)
read_picture :: proc(path: string, wanted: int) -> (pixels: []byte, problem: string) {
	picture, err := image.load_from_file(path, {}, context.temp_allocator)
	if err != nil do return nil, fmt.tprintf("cannot read %s (%v)", path, err)
	w, h, channels := picture.width, picture.height, picture.channels
	if picture.depth != 8 || w < 1 || h < 1 do return nil, fmt.tprintf("%s needs 8 bits per channel", path)
	raw := picture.pixels[:]
	N :: LAYER_TEXTURE
	pixels = make([]byte, N * N * wanted, context.temp_allocator)
	for y in 0 ..< N do for x in 0 ..< N {
		// Every pixel of a larger picture counts; a smaller one is repeated.
		x0, y0 := x * w / N, y * h / N
		x1, y1 := max(x0 + 1, (x + 1) * w / N), max(y0 + 1, (y + 1) * h / N)
		for k in 0 ..< wanted {
			from := k == 3 ? channels - 1 : channels < 3 ? 0 : k
			if k == 3 && channels % 2 == 1 {
				pixels[(y * N + x) * wanted + k] = 255
				continue
			}
			sum := 0
			for v in y0 ..< y1 do for u in x0 ..< x1 do sum += int(raw[(v * w + u) * channels + from])
			pixels[(y * N + x) * wanted + k] = u8(sum / ((x1 - x0) * (y1 - y0)))
		}
	}
	return
}

// Must match Ground_Layers in shaders/material.slang.
@(private)
Material_Frame :: struct {
	east, north, up: [4]f32,
	layers:          [MAX_LAYERS]Layer_Info,
}

// Where the camera is in the textures. They lie on a plane that touches the
// planet near it.
@(private)
material_frame :: proc(m: ^Material, plane: ^[3][3]f64, camera: [3]f64) -> gpu.Buffer_Slice {
	up := linalg.normalize(camera)
	if plane[2] == {} || linalg.dot(plane[2], up) < math.cos(200_000 / EARTH_RADIUS) {
		plane[0] = linalg.normalize(linalg.cross(abs(up.z) < 0.99 ? [3]f64{0, 0, 1} : [3]f64{0, 1, 0}, up))
		plane[1] = linalg.cross(up, plane[0])
		plane[2] = up
	}
	f := Material_Frame{east = vec4(plane[0], 0), north = vec4(plane[1], 0), up = vec4(plane[2], 0), layers = m.layers}
	for &layer, i in f.layers {
		if m.sizes[i] <= 0 do continue
		// Repeats after 256 sizes, so that every larger copy of the texture does too.
		for k in 0 ..< 3 do layer.offset[k] = f32(wrap(linalg.dot(camera, plane[k]) / m.sizes[i], 256))
	}
	return gpu.upload(&f)
}

@(private)
wrap :: proc(a, size: f64) -> f64 {
	return a - math.floor(a / size) * size
}

// The same as ground_weights in shaders/material.slang, without the noise at the borders.
ground_layers :: proc(m: ^Material, inputs: [Input]f32) -> (w: [MAX_LAYERS]f32) {
	rules := &(^Material_Rules)(m.rules.mapped).rules
	for &rule in rules[:int(rules[0].ramps[11].x)] {
		weight: f32 = 1
		for value, k in inputs {
			ramp := rule.ramps[k]
			if ramp.x < -1e8 do continue
			t := clamp((value - ramp.x) * ramp.y, 0, 1)
			weight *= t * t * (3 - 2 * t)
		}
		for &x, k in w do x = math.lerp(x, k == int(rule.info.x) ? 1 : 0, weight)
	}
	return
}
