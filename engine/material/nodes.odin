package material

import "core:fmt"
import "core:strings"

// All kinds of nodes. A new one is one entry in DEFS; nothing else has to know of it, the editor included.

Pin :: struct {
	name:   string,
	type:   Type, // None takes any numbers, and all such pins of a node the widest of them
	usual:  [4]f32,
	help:   string,
	source: Input_Kind, // what flows in when nothing is connected and no number given
	part:   string, // of an output: which part of the result it is
}

Setting_Kind :: enum u8 {
	Choice,
	Number,
	Text,
	Flag,
}

// Something about a node that is fixed in the shader, unlike its inputs.
Setting :: struct {
	name:      string,
	kind:      Setting_Kind,
	usual:     string,
	choices:   []string,
	low, high: f32,
}

Def :: struct {
	kind, group, help: string,
	inputs, outputs:   []Pin,
	settings:          []Setting,
	op:                Op,     // for nodes that are one operation
	call:              string, // or one function of the library
	build:             proc(b: ^Builder, n: ^Node, outs: []Slot), // or something else
}

find_def :: proc(kind: string) -> ^Def {
	for &d in DEFS do if d.kind == kind do return &d
	return nil
}

@(private)
check_setting :: proc(s: Setting, value: string) -> string {
	#partial switch s.kind {
	case .Choice:
		for c in s.choices do if c == value do return ""
		return fmt.tprintf("%s cannot be \"%s\"", s.name, value)
	case .Flag: if value != "true" && value != "false" do return fmt.tprintf("%s must be true or false", s.name)
	}
	return ""
}

// What the renderer knows about a point. `code` is a field of Material_In in shaders/material_library.slang.
Input_Kind :: enum u8 {
	None,
	UV,
	World_Place,
	Object_Place,
	World_Normal,
	Object_Normal,
	Up,
	View,
	Tangent,
	Distance,
	Height,
	Screen,
	Time,
	Body_Color,
	Own,
	Random,
	Weather,
	Air,
	Wind,
	Sun,
}

Input_Info :: struct {
	code:     string,
	type:     Type,
	fragment: bool, // unknown while points are moved
	help:     string,
}

INPUTS := [Input_Kind]Input_Info {
	.None          = {},
	.UV            = {"m.uv", .Vec2, false, "Place in pictures that the mesh brings along"},
	.World_Place   = {"m.place", .Vec3, false, "Metres in the world, starting again every 512; sizes that divide 512 have no seam"},
	.Object_Place  = {"m.rest", .Vec3, false, "Metres in the body, before anything bends it"},
	.World_Normal  = {"m.normal", .Vec3, false, "Away from the surface, as the mesh says"},
	.Object_Normal = {"m.rest_normal", .Vec3, false, "The same in the body"},
	.Up            = {"m.up", .Vec3, false, "Away from the middle of the planet"},
	.View          = {"m.view", .Vec3, false, "Towards the eye"},
	.Tangent       = {"m.tangent", .Vec3, true, "The way u runs, in the world"},
	.Distance      = {"m.distance", .Number, false, "Metres to the eye"},
	.Height        = {"m.height", .Number, false, "Metres above the sea"},
	.Screen        = {"m.screen", .Vec2, true, "Share of the picture from the left and the top"},
	.Time          = {"m.time", .Number, false, "Seconds, starting again every hour"},
	.Body_Color    = {"m.color", .Vec3, false, "The colour of the body"},
	.Own           = {"m.own", .Vec4, false, "Four numbers that each body has for itself"},
	.Random        = {"m.random", .Number, false, "0 to 1, another for each body, always the same"},
	.Weather       = {"world.weather", .Vec4, false, "Rain (mm/h), wetness of the ground, snow (m), storm"},
	.Air           = {"world.air", .Vec4, false, "Temperature (C), humidity, share of the year, sine of the sun's height"},
	.Wind          = {"m.wind", .Vec3, false, "Metres per second"},
	.Sun           = {"m.sun", .Vec3, false, "Towards the sun"},
}

// Functions of shaders/material_library.slang.
Call :: struct {
	name:      string,
	result:    Type,
	args:      int,
	context_:  bool, // takes the point first
	gradients: bool, // after its first argument come its changes to the next pixels
	fragment:  bool,
	taps:      int, // of a look: places that are read; of a reader: 1 for each of those
	extra:     int, // reads besides those
	work:      int, // very roughly, in additions
}

CALLS := [?]Call {
	{name = "look_flat", result = .Look, args = 1, context_ = true, gradients = true, taps = 1, work = 20},
	{name = "look_hex", result = .Look, args = 3, context_ = true, gradients = true, taps = 3, work = 110},
	{name = "look_hex_quick", result = .Look, args = 3, context_ = true, gradients = true, taps = 1, work = 90},
	{name = "look_cells", result = .Look, args = 4, context_ = true, gradients = true, taps = 3, work = 170},
	{name = "look_cells_quick", result = .Look, args = 4, context_ = true, gradients = true, taps = 1, work = 150},
	{name = "look_box", result = .Look, args = 4, context_ = true, gradients = true, taps = 3, work = 60},
	{name = "look_box_quick", result = .Look, args = 4, context_ = true, gradients = true, taps = 1, work = 45},
	{name = "look_box_hex", result = .Look, args = 4, context_ = true, gradients = true, taps = 3, work = 140},
	{name = "look_box_hex_quick", result = .Look, args = 4, context_ = true, gradients = true, taps = 1, work = 120},
	{name = "look_grow", result = .Look, args = 2, context_ = true, work = 15},
	{name = "look_sharpen", result = .Look, args = 3, taps = 1, work = 20},
	{name = "read_colors", result = .Vec4, args = 3, taps = 1, work = 12},
	{name = "read_details", result = .Detail, args = 3, context_ = true, taps = 1, work = 40},
	{name = "look_coarser", result = .Look, args = 2, work = 6},
	{name = "picture_state", result = .Vec2, args = 2, work = 10},
	{name = "world_uv", result = .Vec2, args = 1, context_ = true, work = 4},
	{name = "read_picture", result = .Vec4, args = 2, taps = 1, work = 8},
	{name = "read_bump", result = .Bump, args = 3, context_ = true, taps = 1, work = 30},
	{name = "parallax", result = .Vec2, args = 5, context_ = true, gradients = true, fragment = true, extra = 14, work = 120},
	{name = "value_noise", result = .Number, args = 1, work = 60},
	{name = "gradient_noise", result = .Number, args = 1, work = 100},
	{name = "simplex_noise", result = .Number, args = 1, work = 80},
	{name = "fractal_noise", result = .Number, args = 5, gradients = true, work = 105},
	{name = "ridged_noise", result = .Number, args = 5, gradients = true, work = 110},
	{name = "cell_noise", result = .Vec3, args = 2, work = 600},
	{name = "curl_noise", result = .Vec3, args = 1, work = 300},
	{name = "random_number", result = .Number, args = 1, work = 12},
	{name = "bricks", result = .Vec4, args = 5, gradients = true, work = 40},
	{name = "flakes", result = .Bump, args = 3, context_ = true, gradients = true, work = 60},
	{name = "bump_of_height", result = .Bump, args = 2, context_ = true, gradients = true, fragment = true, work = 25},
	{name = "bump_of_normal", result = .Bump, args = 2, context_ = true, fragment = true, work = 20},
	{name = "bumped_normal", result = .Vec3, args = 1, context_ = true, work = 8},
	{name = "curvature", result = .Number, args = 1, context_ = true, fragment = true, work = 20},
	{name = "facing", result = .Number, args = 3, context_ = true, work = 15},
	{name = "height_share", result = .Number, args = 4, work = 12},
	{name = "turn_uv", result = .Vec2, args = 3, work = 8},
	{name = "turn_about", result = .Vec3, args = 3, work = 20},
	{name = "mirror_uv_tiles", result = .Vec2, args = 1, work = 6},
	{name = "atlas_uv", result = .Vec2, args = 3, work = 8},
	{name = "to_body", result = .Vec3, args = 1, context_ = true, work = 6},
	{name = "to_world", result = .Vec3, args = 1, context_ = true, work = 6},
	{name = "wind_bend", result = .Vec3, args = 3, context_ = true, work = 40},
	{name = "refracted", result = .Vec3, args = 3, work = 15},
	{name = "reflected", result = .Vec3, args = 2, work = 6},
}

@(private)
NUMBER :: []Pin{{name = "Out", type = .Number}}
@(private)
ANY :: []Pin{{name = "Out"}}
@(private)
VEC3 :: []Pin{{name = "Out", type = .Vec3}}
@(private)
ONE :: [4]f32{1, 1, 1, 1}
@(private)
TYPES :: []string{"Number", "Vec2", "Vec3", "Vec4", "Bool", "Bump", "Look", "Surface"}

@(private)
BOX_SETTINGS :: []Setting{{name = "Space", kind = .Choice, usual = "Object", choices = {"Object", "World"}}, {name = "Way", kind = .Choice, usual = "Three", choices = {"Three", "One_By_Chance", "Hexagons"}}}

DEFS := [?]Def {
	// ---- what comes out
	{kind = "Output", group = "Output", help = "What the material is. Whatever does not lead here costs nothing.", outputs = {},
		settings = {{name = "Model", kind = .Choice, usual = "Standard", choices = {"Standard", "Leaf", "Clear_Coat", "Anisotropic", "Cloth", "Subsurface", "Unlit", "Glass", "Decal"}}, {name = "Cutoff", kind = .Number, usual = "0.5", high = 1}, {name = "Thin", kind = .Flag, usual = "false"}}},
	{kind = "Surface", group = "Surface", help = "A whole surface in one connection, for mixing", outputs = {{name = "Surface", type = .Surface}}, build = build_make_surface},
	{kind = "Split_Surface", group = "Surface", help = "The properties of a surface", inputs = {{name = "Surface", type = .Surface}}, build = build_split_surface},
	{kind = "Mix_Surfaces", group = "Surface", help = "Everything of A where Share is 0, of B where it is 1", inputs = {{name = "A", type = .Surface}, {name = "B", type = .Surface}, {name = "Share", type = .Number, usual = 0.5, help = "0 to 1"}}, outputs = {{name = "Surface", type = .Surface}, {name = "Share", type = .Number}}, build = build_mix_surfaces,
		settings = {{name = "Heights", kind = .Choice, usual = "Off", choices = {"Off", "On"}}, {name = "Contrast", kind = .Number, usual = "0.2", low = 0.01, high = 1}}},
	{kind = "Function", group = "Surface", help = "A graph from the folder of functions; one that gives a surface is a layer", settings = {{name = "File", kind = .Text}}},
	{kind = "Function_Input", group = "Surface", help = "Comes from outside the function; its name is that of the pin", inputs = {{name = "Usual"}}, outputs = ANY, settings = {{name = "Type", kind = .Choice, usual = "Number", choices = TYPES}}, build = build_function_input},
	{kind = "Function_Output", group = "Surface", help = "Leaves the function", inputs = {{name = "Value"}}, outputs = ANY, settings = {{name = "Type", kind = .Choice, usual = "Number", choices = TYPES}}, build = build_function_output},

	// ---- numbers
	{kind = "Number", group = "Numbers", help = "A fixed number", inputs = {{name = "Value", type = .Number}}, outputs = NUMBER, build = build_pass},
	{kind = "Vector", group = "Numbers", help = "Three fixed numbers", inputs = {{name = "Value", type = .Vec3}}, outputs = VEC3, build = build_pass},
	{kind = "Color", group = "Numbers", help = "A fixed colour, linear", inputs = {{name = "Value", type = .Vec3, usual = {0.5, 0.5, 0.5, 0}}}, outputs = VEC3, build = build_pass},
	{kind = "Number_Parameter", group = "Parameters", help = "Can be changed for every instance, at any time, without a new shader", inputs = {{name = "Value", type = .Number}}, outputs = NUMBER, build = build_parameter, settings = PARAMETER_SETTINGS},
	{kind = "Color_Parameter", group = "Parameters", help = "The same for a colour", inputs = {{name = "Value", type = .Vec3, usual = {0.5, 0.5, 0.5, 0}}}, outputs = VEC3, build = build_parameter, settings = PARAMETER_SETTINGS},
	{kind = "Vector_Parameter", group = "Parameters", help = "The same for four numbers", inputs = {{name = "Value", type = .Vec4}}, outputs = {{name = "Out", type = .Vec4}}, build = build_parameter, settings = PARAMETER_SETTINGS},
	{kind = "Shared_Parameter", group = "Parameters", help = "A number from shared.json that all materials have in common", outputs = {{name = "Out", type = .Vec4}, {name = "X", type = .Number}}, build = build_shared, settings = {{name = "Name", kind = .Text}}},
	{kind = "Static_Switch", group = "Parameters", help = "Takes On or Off when the shader is made; the other costs nothing. Each setting in use is a shader of its own", inputs = {{name = "On"}, {name = "Off"}}, outputs = ANY, build = build_static_switch, settings = {{name = "Name", kind = .Text}, {name = "On", kind = .Flag, usual = "false"}}},
	{kind = "Switch", group = "Parameters", help = "Takes On where Test is above 0.5; both are worked out", inputs = {{name = "Test", type = .Number}, {name = "On"}, {name = "Off"}}, outputs = ANY, build = build_switch},
	{kind = "Quality_Switch", group = "Parameters", help = "Another input for each quality; only one is in the shader", inputs = {{name = "Low"}, {name = "Medium"}, {name = "High"}, {name = "Ultra"}}, outputs = ANY, build = build_quality_switch},
	{kind = "Level_Switch", group = "Parameters", help = "Near in the full shader, Far in the one for small and distant bodies", inputs = {{name = "Near"}, {name = "Far"}}, outputs = ANY, build = build_level_switch},

	// ---- mathematics
	{kind = "Add", group = "Math", help = "A + B; also puts one bump on another", inputs = {{name = "A"}, {name = "B"}}, outputs = ANY, op = .Add},
	{kind = "Subtract", group = "Math", help = "A - B", inputs = {{name = "A"}, {name = "B"}}, outputs = ANY, op = .Sub},
	{kind = "Multiply", group = "Math", help = "A * B; a bump times a number is stronger or weaker", inputs = {{name = "A", usual = ONE}, {name = "B", usual = ONE}}, outputs = ANY, op = .Mul},
	{kind = "Divide", group = "Math", help = "A / B, large but not infinite where B is 0", inputs = {{name = "A"}, {name = "B", usual = ONE}}, outputs = ANY, op = .Div},
	{kind = "Power", group = "Math", help = "A to the power of B; A below 0 counts as 0", inputs = {{name = "A"}, {name = "B", usual = ONE}}, outputs = ANY, op = .Pow},
	{kind = "Square_Root", group = "Math", inputs = {{name = "A"}}, outputs = ANY, op = .Sqrt},
	{kind = "Absolute", group = "Math", inputs = {{name = "A"}}, outputs = ANY, op = .Abs},
	{kind = "Minimum", group = "Math", inputs = {{name = "A"}, {name = "B"}}, outputs = ANY, op = .Min},
	{kind = "Maximum", group = "Math", inputs = {{name = "A"}, {name = "B"}}, outputs = ANY, op = .Max},
	{kind = "Clamp", group = "Math", inputs = {{name = "A"}, {name = "Low"}, {name = "High", usual = ONE}}, outputs = ANY, op = .Clamp},
	{kind = "Saturate", group = "Math", help = "Between 0 and 1", inputs = {{name = "A"}}, outputs = ANY, op = .Saturate},
	{kind = "Lerp", group = "Math", help = "A where Share is 0, B where it is 1", inputs = {{name = "A"}, {name = "B", usual = ONE}, {name = "Share"}}, outputs = ANY, op = .Lerp},
	{kind = "Smoothstep", group = "Math", help = "0 below From, 1 above To, a soft way between", inputs = {{name = "From"}, {name = "To", usual = ONE}, {name = "A"}}, outputs = ANY, op = .Smoothstep},
	{kind = "Step", group = "Math", help = "1 where A is at least Edge", inputs = {{name = "Edge"}, {name = "A"}}, outputs = ANY, op = .Step},
	{kind = "Floor", group = "Math", inputs = {{name = "A"}}, outputs = ANY, op = .Floor},
	{kind = "Ceil", group = "Math", inputs = {{name = "A"}}, outputs = ANY, op = .Ceil},
	{kind = "Fraction", group = "Math", inputs = {{name = "A"}}, outputs = ANY, op = .Fract},
	{kind = "Modulo", group = "Math", help = "What is left of A after taking away whole Bs", inputs = {{name = "A"}, {name = "B", usual = ONE}}, outputs = ANY, op = .Mod},
	{kind = "One_Minus", group = "Math", inputs = {{name = "A"}}, outputs = ANY, build = build_one_minus},
	{kind = "Remap", group = "Math", help = "From the range In to the range Out, without going beyond", inputs = {{name = "A"}, {name = "In_Low"}, {name = "In_High", usual = ONE}, {name = "Out_Low"}, {name = "Out_High", usual = ONE}}, outputs = ANY, build = build_remap},
	{kind = "Sine", group = "Math", help = "Of radians", inputs = {{name = "A"}}, outputs = ANY, op = .Sin},
	{kind = "Cosine", group = "Math", help = "Of radians", inputs = {{name = "A"}}, outputs = ANY, op = .Cos},
	{kind = "Exponential", group = "Math", inputs = {{name = "A"}}, outputs = ANY, op = .Exp},
	{kind = "Logarithm", group = "Math", help = "Natural; of numbers above 0", inputs = {{name = "A", usual = ONE}}, outputs = ANY, op = .Log},

	// ---- vectors
	{kind = "Normalize", group = "Vector", inputs = {{name = "A", usual = ONE}}, outputs = ANY, op = .Normalize},
	{kind = "Dot", group = "Vector", inputs = {{name = "A"}, {name = "B"}}, outputs = NUMBER, op = .Dot},
	{kind = "Cross", group = "Vector", inputs = {{name = "A", type = .Vec3}, {name = "B", type = .Vec3}}, outputs = VEC3, op = .Cross},
	{kind = "Length", group = "Vector", inputs = {{name = "A"}}, outputs = NUMBER, op = .Length},
	{kind = "Distance", group = "Vector", inputs = {{name = "A"}, {name = "B"}}, outputs = NUMBER, build = build_distance},
	{kind = "Reflect", group = "Vector", inputs = {{name = "A", type = .Vec3}, {name = "Normal", type = .Vec3, source = .World_Normal}}, outputs = VEC3, call = "reflected"},
	{kind = "Refract", group = "Vector", help = "Ratio is that of the refractive indices, outside to inside", inputs = {{name = "A", type = .Vec3}, {name = "Normal", type = .Vec3, source = .World_Normal}, {name = "Ratio", type = .Number, usual = 0.667}}, outputs = VEC3, call = "refracted"},
	{kind = "To_World", group = "Vector", help = "Turns a direction of the body into the world", inputs = {{name = "A", type = .Vec3}}, outputs = VEC3, call = "to_world"},
	{kind = "To_Body", group = "Vector", help = "Turns a direction of the world into the body", inputs = {{name = "A", type = .Vec3}}, outputs = VEC3, call = "to_body"},
	{kind = "Turn_About", group = "Vector", help = "Turns A around an axis, in turns", inputs = {{name = "A", type = .Vec3}, {name = "Axis", type = .Vec3, usual = {0, 1, 0, 0}}, {name = "Turns", type = .Number}}, outputs = VEC3, call = "turn_about"},
	{kind = "Join", group = "Vector", help = "Numbers to a vector", inputs = {{name = "X", type = .Number}, {name = "Y", type = .Number}, {name = "Z", type = .Number}, {name = "W", type = .Number}}, outputs = {{name = "XY", type = .Vec2}, {name = "XYZ", type = .Vec3}, {name = "XYZW", type = .Vec4}}, build = build_join},
	{kind = "Split", group = "Vector", help = "The numbers of a vector", inputs = {{name = "A"}}, outputs = {{name = "X", type = .Number}, {name = "Y", type = .Number}, {name = "Z", type = .Number}, {name = "W", type = .Number}}, build = build_split},
	{kind = "Swizzle", group = "Vector", help = "Parts of a vector in any order, such as zx", inputs = {{name = "A"}}, outputs = ANY, settings = {{name = "Parts", kind = .Text, usual = "xy"}}, build = build_swizzle},

	// ---- places in pictures
	{kind = "UV", group = "Places", help = "Where the mesh lies in pictures, larger or smaller, moved, turned (in turns) and running (per second)", inputs = {{name = "UV", type = .Vec2, source = .UV}, {name = "Scale", type = .Vec2, usual = ONE}, {name = "Move", type = .Vec2}, {name = "Turn", type = .Number, help = "Turns around Pivot"}, {name = "Pivot", type = .Vec2, usual = {0.5, 0.5, 0, 0}}, {name = "Speed", type = .Vec2}}, outputs = {{name = "Out", type = .Vec2}}, build = build_uv, settings = {{name = "Mirror", kind = .Flag, usual = "false"}}},
	{kind = "Atlas", group = "Places", help = "One field of a picture with many", inputs = {{name = "UV", type = .Vec2, source = .UV}, {name = "Fields", type = .Vec2, usual = {4, 4, 0, 0}}, {name = "Number", type = .Number, help = "From the top left"}}, outputs = {{name = "Out", type = .Vec2}}, call = "atlas_uv"},
	{kind = "Distort", group = "Places", help = "Moves places by a noise", inputs = {{name = "UV", type = .Vec2, source = .UV}, {name = "Scale", type = .Number, usual = 4}, {name = "Amount", type = .Number, usual = 0.05}}, outputs = {{name = "Out", type = .Vec2}}, build = build_distort},
	{kind = "Box_Look", group = "Places", help = "Projects pictures from three sides, so no mesh needs places of its own. One_By_Chance reads one side per pixel, Hexagons also hides repetition", inputs = {{name = "Place", type = .Vec3, source = .Object_Place}, {name = "Size", type = .Number, usual = 1, help = "Metres that a picture covers"}, {name = "Sharpness", type = .Number, usual = 6, help = "How suddenly sides change"}}, outputs = {{name = "Look", type = .Look}}, settings = BOX_SETTINGS, build = build_box},
	{kind = "Hexagon_Look", group = "Places", help = "Hides that a picture repeats: hexagons with their own shift and turn, mixed at their edges", inputs = {{name = "UV", type = .Vec2, source = .UV}, {name = "Turn", type = .Number, usual = 1, help = "0 for pictures with a direction"}, {name = "Sharpness", type = .Number, usual = 7}}, outputs = {{name = "Look", type = .Look}}, build = build_hexagons},
	{kind = "Cell_Look", group = "Places", help = "Texture bombing: scattered pieces of a picture with their own shift, turn and size", inputs = {{name = "UV", type = .Vec2, source = .UV}, {name = "Turn", type = .Number, usual = 1}, {name = "Vary_Size", type = .Number, usual = 0.3}, {name = "Sharpness", type = .Number, usual = 8}}, outputs = {{name = "Look", type = .Look}}, build = build_cells},
	{kind = "Grow_Look", group = "Places", help = "Pictures four times as large take over with distance, so that they never become a grid", inputs = {{name = "Look", type = .Look}, {name = "From", type = .Number, usual = 14, help = "Metres"}}, outputs = {{name = "Look", type = .Look}}, call = "look_grow"},
	{kind = "Coarser_Look", group = "Places", help = "Reads pictures so many mips coarser, or finer below 0. Coarser ones need less memory", inputs = {{name = "Look", type = .Look}, {name = "Mips", type = .Number, usual = 1}}, outputs = {{name = "Look", type = .Look}}, call = "look_coarser"},
	{kind = "World_UV", group = "Places", help = "Places in pictures by where something is in the world, seen from above, so that they go on from body to body. Sizes that divide 512 have no seam. Where the planet lies askew to its axes, pictures are longer one way; Box_Look in the World hides that", inputs = {{name = "Size", type = .Number, usual = 4, help = "Metres that a picture covers"}}, outputs = {{name = "Out", type = .Vec2}}, call = "world_uv"},
	{kind = "Sharpen_Look", group = "Places", help = "Where places are mixed, what is higher in the pictures wins", inputs = {{name = "Look", type = .Look}, {name = "Contrast", type = .Number, usual = 0.3}}, outputs = {{name = "Look", type = .Look}}, settings = PICTURES_SETTINGS, build = build_sharpen},
	{kind = "Parallax", group = "Places", help = "Shifts places as if the pictures had depth. Near only", inputs = {{name = "UV", type = .Vec2, source = .UV}, {name = "Depth", type = .Number, usual = 0.04, help = "Share of the width of the picture"}, {name = "Steps", type = .Number, usual = 24, help = "At flat angles"}, {name = "Fade", type = .Number, usual = 12, help = "Metres until it is gone"}}, outputs = {{name = "Out", type = .Vec2}}, settings = PICTURES_SETTINGS, build = build_parallax},

	// ---- pictures
	{kind = "Pictures", group = "Pictures", help = "A folder with color, normal, arm and height, read with two reads per place", inputs = {{name = "Look", type = .Look}, {name = "Bump", type = .Number, usual = 1, help = "Strength of the normals"}, {name = "Keep_Contrast", type = .Number, help = "1 gives back what mixing several places takes"}}, outputs = {{name = "Color", type = .Vec3}, {name = "Bump", type = .Bump}, {name = "Roughness", type = .Number}, {name = "Occlusion", type = .Number}, {name = "Height", type = .Number}}, settings = PICTURES_SETTINGS, build = build_pictures},
	{kind = "Picture", group = "Pictures", help = "A single file. Colours are turned from sRGB to linear, data is taken as it is", inputs = {{name = "Look", type = .Look}}, outputs = {{name = "RGB", type = .Vec3}, {name = "R", type = .Number}, {name = "G", type = .Number}, {name = "B", type = .Number}, {name = "A", type = .Number}}, settings = PICTURE_SETTINGS, build = build_picture},
	{kind = "Picture_State", group = "Pictures", help = "How much of a folder of pictures is in memory at this spot: mips that it is coarser than it should be, and 1 where there is anything at all", inputs = {{name = "Look", type = .Look}}, outputs = {{name = "Coarser", type = .Number}, {name = "There", type = .Number}}, settings = PICTURES_SETTINGS, build = build_picture_state},
	{kind = "Normal_Picture", group = "Pictures", help = "A normal map, OpenGL style", inputs = {{name = "Look", type = .Look}, {name = "Strength", type = .Number, usual = 1}}, outputs = {{name = "Bump", type = .Bump}}, settings = {{name = "File", kind = .Text}, {name = "Name", kind = .Text}}, build = build_normal_picture},

	// ---- what is known about the point
	{kind = "World_Place", group = "Point", outputs = VEC3, build = build_input},
	{kind = "Object_Place", group = "Point", outputs = VEC3, build = build_input},
	{kind = "World_Normal", group = "Point", outputs = VEC3, build = build_input},
	{kind = "Object_Normal", group = "Point", outputs = VEC3, build = build_input},
	{kind = "Tangent", group = "Point", outputs = VEC3, build = build_input},
	{kind = "Up", group = "Point", outputs = VEC3, build = build_input},
	{kind = "View", group = "Point", outputs = VEC3, build = build_input},
	{kind = "Sun", group = "Point", outputs = VEC3, build = build_input},
	{kind = "Distance_To_Eye", group = "Point", outputs = NUMBER, build = proc(b: ^Builder, n: ^Node, outs: []Slot) { outs[0].id = input(b, .Distance) }},
	{kind = "Altitude", group = "Point", outputs = NUMBER, build = proc(b: ^Builder, n: ^Node, outs: []Slot) { outs[0].id = input(b, .Height) }},
	{kind = "Screen", group = "Point", outputs = {{name = "Out", type = .Vec2}}, build = build_input},
	{kind = "Time", group = "Point", outputs = NUMBER, build = build_input},
	{kind = "Body_Color", group = "Point", outputs = VEC3, build = build_input},
	{kind = "Own", group = "Point", help = "Body.own: four numbers that each body has for itself", outputs = {{name = "Out", type = .Vec4}, {name = "X", type = .Number}, {name = "Y", type = .Number}, {name = "Z", type = .Number}, {name = "W", type = .Number}}, build = proc(b: ^Builder, n: ^Node, outs: []Slot) { put_parts(b, input(b, .Own), outs) }},
	{kind = "Random", group = "Point", help = "Another number from 0 to 1 for each body", outputs = NUMBER, build = build_input},
	{kind = "Weather", group = "Point", help = "The weather at the camera, the same that wets the ground", outputs = {{name = "Rain", type = .Number}, {name = "Wet", type = .Number}, {name = "Snow", type = .Number}, {name = "Storm", type = .Number}, {name = "Temperature", type = .Number}, {name = "Humidity", type = .Number}, {name = "Year", type = .Number}, {name = "Sun_Height", type = .Number}, {name = "Wind", type = .Vec3}}, build = build_weather},

	// ---- masks
	{kind = "Fresnel", group = "Masks", help = "0 when looked at straight on, 1 at the edge", inputs = {{name = "Power", type = .Number, usual = 5}, {name = "Least", type = .Number}, {name = "Bump", type = .Bump}}, outputs = NUMBER, call = "facing"},
	{kind = "Slope", group = "Masks", help = "1 where the surface is flatter than From degrees, 0 where it is steeper than To", inputs = {{name = "From", type = .Number, usual = 30}, {name = "To", type = .Number, usual = 45}, {name = "Bump", type = .Bump}}, outputs = NUMBER, build = build_slope},
	{kind = "Distance_Fade", group = "Masks", help = "1 near the eye, 0 beyond To", inputs = {{name = "From", type = .Number, usual = 10, help = "Metres"}, {name = "To", type = .Number, usual = 30, help = "Metres"}}, outputs = NUMBER, build = build_distance_fade},
	{kind = "Curvature", group = "Masks", help = "Above 0 at edges, below 0 in hollows; from neighbouring pixels", inputs = {{name = "Strength", type = .Number, usual = 1}}, outputs = NUMBER, call = "curvature"},
	{kind = "Height_Mix", group = "Masks", help = "Share of B when both have heights: B comes up between the stones of A first", inputs = {{name = "Share", type = .Number, usual = 0.5, help = "0 only A, 1 only B"}, {name = "Height_A", type = .Number, usual = 0.5}, {name = "Height_B", type = .Number, usual = 0.5}, {name = "Contrast", type = .Number, usual = 0.2, help = "Width of the edge"}}, outputs = NUMBER, call = "height_share"},

	// ---- patterns
	{kind = "Noise", group = "Patterns", help = "0 to 1, 0.5 on average. Finer parts end where pixels could not show them", inputs = {{name = "Place", type = .Vec3, source = .Object_Place}, {name = "Scale", type = .Number, usual = 1, help = "Waves per metre"}, {name = "Rough", type = .Number, usual = 0.5, help = "How strong each finer part is"}}, outputs = NUMBER, settings = {{name = "Kind", kind = .Choice, usual = "Fractal", choices = {"Fractal", "Ridged", "Gradient", "Simplex", "Value"}}, {name = "Octaves", kind = .Number, usual = "5", low = 1, high = 8}}, build = build_noise},
	{kind = "Cells", group = "Patterns", help = "Voronoi: distance to the nearest point, to the edge between two, and a number for each cell", inputs = {{name = "Place", type = .Vec3, source = .Object_Place}, {name = "Scale", type = .Number, usual = 4}, {name = "Disorder", type = .Number, usual = 1, help = "0 is a grid"}}, outputs = {{name = "Distance", type = .Number}, {name = "Edge", type = .Number}, {name = "Random", type = .Number}}, build = build_cell_noise},
	{kind = "Curl", group = "Patterns", help = "A flow without sources, for warping", inputs = {{name = "Place", type = .Vec3, source = .Object_Place}, {name = "Scale", type = .Number, usual = 1}}, outputs = VEC3, build = build_curl},
	{kind = "Random_Of", group = "Patterns", help = "A number that jumps with every whole step of Place", inputs = {{name = "Place", type = .Vec3}}, outputs = NUMBER, call = "random_number"},
	{kind = "Bricks", group = "Patterns", help = "Rows of bricks: how far inside one is, a number for each, and place in it", inputs = {{name = "UV", type = .Vec2, source = .UV}, {name = "Count", type = .Vec2, usual = {4, 12, 0, 0}}, {name = "Gap", type = .Number, usual = 0.06, help = "Share of the height of a row"}, {name = "Shift", type = .Number, usual = 0.5, help = "Of every other row"}, {name = "Soft", type = .Number, usual = 0.04}}, outputs = {{name = "Inside", type = .Number, part = ".x"}, {name = "Random", type = .Number, part = ".y"}, {name = "Place", type = .Vec2, part = ".zw"}}, call = "bricks"},
	{kind = "Flakes", group = "Patterns", help = "Tiny mirrors that lie at random, as in the paint of cars", inputs = {{name = "Place", type = .Vec3, source = .Object_Place}, {name = "Size", type = .Number, usual = 0.002, help = "Metres"}, {name = "Strength", type = .Number, usual = 0.2}}, outputs = {{name = "Bump", type = .Bump}}, call = "flakes"},

	// ---- bumps
	{kind = "Bump_From_Height", group = "Bumps", help = "Tilts the surface as a height in metres would", inputs = {{name = "Height", type = .Number, help = "Metres"}, {name = "Strength", type = .Number, usual = 1}}, outputs = {{name = "Bump", type = .Bump}}, call = "bump_of_height"},
	{kind = "Bump_From_Normal", group = "Bumps", help = "From a normal in the space of the pictures, z up", inputs = {{name = "Normal", type = .Vec3, usual = {0, 0, 1, 0}}, {name = "Strength", type = .Number, usual = 1}}, outputs = {{name = "Bump", type = .Bump}}, call = "bump_of_normal"},
	{kind = "Normal_From_Bump", group = "Bumps", help = "The normal in the world with a bump on it", inputs = {{name = "Bump", type = .Bump}}, outputs = VEC3, call = "bumped_normal"},

	// ---- others
	{kind = "Specular_From_Index", group = "Others", help = "For Specular, from an index of refraction: water 1.33, glass 1.5, diamond 2.4", inputs = {{name = "Index", type = .Number, usual = 1.5}}, outputs = NUMBER, build = build_specular},
	{kind = "Wind_Bend", group = "Others", help = "For World_Offset: bends what stands on y = 0 with the wind", inputs = {{name = "Amount", type = .Number, usual = 1}, {name = "Stiffness", type = .Number, usual = 2, help = "How much of it is at the top"}, {name = "Flutter", type = .Number, usual = 0.3}}, outputs = VEC3, call = "wind_bend"},
	{kind = "Reroute", group = "Others", help = "Only leads a line around", inputs = {{name = "In"}}, outputs = ANY, build = build_reroute},
	{kind = "Comment", group = "Others", help = "A frame with a title around other nodes", settings = {{name = "Text", kind = .Text, usual = "Comment"}}},
}

@(private)
PARAMETER_SETTINGS :: []Setting{{name = "Name", kind = .Text}, {name = "Group", kind = .Text}, {name = "Low", kind = .Number, usual = "0", low = -1000, high = 1000}, {name = "High", kind = .Number, usual = "1", low = -1000, high = 1000}}
@(private)
PICTURES_SETTINGS :: []Setting{{name = "Folder", kind = .Text}, {name = "Name", kind = .Text}}
@(private)
PICTURE_SETTINGS :: []Setting{{name = "File", kind = .Text}, {name = "Name", kind = .Text}, {name = "Holds", kind = .Choice, usual = "Colors", choices = {"Colors", "Data"}}}

// The pins of Output and of its relatives come from ATTRIBUTES, so that they cannot differ.
@(init, private)
fill_surface_pins :: proc "contextless" () {
	@(static) output, surface, split: [len(Attribute) + 1]Pin
	for a, i in ATTRIBUTES {
		surface[int(i)] = a
		output[int(i) + 1] = a
		split[int(i)] = a
		split[int(i)].usual = 0
	}
	output[0] = {name = "Surface", type = .Surface, help = "Stands for every property that is not connected"}
	for &d in DEFS do switch d.kind {
	case "Output":        d.inputs = output[:]
	case "Surface":       d.inputs = surface[:len(Attribute)]
	case "Split_Surface": d.outputs = split[:len(Attribute)]
	}
}

// ---------------------------------------------------------------- nodes with code of their own

@(private)
build_make_surface :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	s: Surface
	for a in Attribute do s[a] = lazy(b, n, a)
	outs[0] = put_surface(b, s)
}

// While points are moved only the offset is of interest, and the rest may not even be known.
@(private)
lazy :: proc(b: ^Builder, n: ^Node, a: Attribute) -> Id {
	if (b.stage == .Vertex) != (a == .World_Offset) do return constant(b, ATTRIBUTES[a].type, ATTRIBUTES[a].usual)
	return get(b, n, ATTRIBUTES[a].name)
}

@(private)
build_split_surface :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	s := get_surface(b, n, "Surface")
	for a in Attribute do outs[int(a)].id = s[a]
}

@(private)
build_mix_surfaces :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	x, y, share := get_surface(b, n, "A"), get_surface(b, n, "B"), op(b, .Saturate, get(b, n, "Share"))
	if setting(n, "Heights") == "On" do share = call(b, "height_share", share, x[.Height], y[.Height], number(b, setting_number(n, "Contrast")))
	s: Surface
	for a in Attribute do s[a] = op(b, .Lerp, x[a], y[a], convert(b, share, ATTRIBUTES[a].type))
	outs[0] = put_surface(b, s)
	outs[1].id = share
}

@(private)
build_pass :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	outs[0].id = get(b, n, "Value")
}

@(private)
build_reroute :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	if p := n.inputs[0]; p.from >= 0 do outs[0] = build_output(b, p.from, p.pin)
	else do outs[0].id = number(b, 0)
}

@(private)
build_parameter :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	name := setting(n, "Name")
	outs[0].id = parameter_value(b, {
		name = name != "" ? name : n.name, group = setting(n, "Group"), type = n.def.inputs[0].type,
		usual = n.inputs[0].given ? n.inputs[0].value : n.def.inputs[0].usual, low = setting_number(n, "Low"), high = setting_number(n, "High"),
	})
}

@(private)
build_shared :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	name := setting(n, "Name")
	for p, i in b.shared do if p.name == name {
		p := p
		p.kind, p.type, p.register = .Shared, .Vec4, i
		id := parameter_value(b, p)
		outs[0].id, outs[1].id = id, member(b, id, ".x", .Number)
		return
	}
	complain(b, fmt.tprintf("shared.json has no \"%s\"", name))
	outs[0].id, outs[1].id = constant(b, .Vec4, 0), number(b, 0)
}

// Only goes on into the input that is taken.
@(private)
take_pin :: proc(b: ^Builder, n: ^Node, name: string, outs: []Slot) {
	if p := n.inputs[pin_of(n, name)]; p.from >= 0 do outs[0] = build_output(b, p.from, p.pin)
	else do outs[0].id = get(b, n, name)
}

@(private)
build_static_switch :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	name := setting(n, "Name")
	if name == "" do name = n.name
	on := setting(n, "On") == "true"
	known := false
	for p in b.known_switches do known ||= p.name == name
	if !known do append(&b.known_switches, Parameter{name = name, type = .Bool, usual = on ? 1 : 0})
	if other, there := b.switches[name]; there do on = other
	take_pin(b, n, on ? "On" : "Off", outs)
}

@(private)
build_quality_switch :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	take_pin(b, n, n.def.inputs[clamp(b.quality, 0, 3)].name, outs)
}

@(private)
build_level_switch :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	take_pin(b, n, b.level == .Far ? "Far" : "Near", outs)
}

@(private)
build_switch :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	both := [2]Id{get(b, n, "On"), get(b, n, "Off")}
	same_type(b, both[:])
	outs[0].id = op(b, .Select, op(b, .Greater, get(b, n, "Test"), number(b, 0.5)), both[0], both[1])
}

@(private)
build_one_minus :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	a := [1]Id{get(b, n, "A")}
	type := same_type(b, a[:])
	outs[0].id = op(b, .Sub, constant(b, type, 1), a[0])
}

@(private)
build_remap :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	v := [5]Id{get(b, n, "A"), get(b, n, "In_Low"), get(b, n, "In_High"), get(b, n, "Out_Low"), get(b, n, "Out_High")}
	same_type(b, v[:])
	share := op(b, .Saturate, op(b, .Div, op(b, .Sub, v[0], v[1]), op(b, .Sub, v[2], v[1])))
	outs[0].id = op(b, .Lerp, v[3], v[4], share)
}

@(private)
build_distance :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	v := [2]Id{get(b, n, "A"), get(b, n, "B")}
	same_type(b, v[:])
	outs[0].id = op(b, .Length, op(b, .Sub, v[0], v[1]))
}

@(private)
build_join :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	x, y, z, w := get(b, n, "X"), get(b, n, "Y"), get(b, n, "Z"), get(b, n, "W")
	outs[0].id, outs[1].id, outs[2].id = join(b, .Vec2, x, y), join(b, .Vec3, x, y, z), join(b, .Vec4, x, y, z, w)
}

@(private)
PARTS := [4]string{".x", ".y", ".z", ".w"}

// The whole in the first output, its numbers in the others.
@(private)
put_parts :: proc(b: ^Builder, id: Id, outs: []Slot) {
	outs[0].id = id
	for i in 0 ..< 4 do outs[i + 1].id = member(b, id, PARTS[i], .Number)
}

@(private)
build_split :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	a := [1]Id{get(b, n, "A")}
	size := size_of_type(same_type(b, a[:]))
	for i in 0 ..< 4 do outs[i].id = i >= size ? number(b, 0) : size == 1 ? a[0] : member(b, a[0], PARTS[i], .Number)
}

@(private)
build_swizzle :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	a := [1]Id{get(b, n, "A")}
	size := size_of_type(same_type(b, a[:]))
	parts := setting(n, "Parts")
	ok := len(parts) >= 1 && len(parts) <= 4
	for c in parts do if at := strings.index_rune("xyzw", c); at < 0 || at >= size do ok = false
	if !ok {
		complain(b, fmt.tprintf("a vector of %d numbers has no parts \"%s\"", size, parts))
		outs[0].id = number(b, 0)
		return
	}
	types := [4]Type{.Number, .Vec2, .Vec3, .Vec4}
	outs[0].id = size == 1 ? convert(b, a[0], types[len(parts) - 1]) : member(b, a[0], fmt.tprintf(".%s", parts), types[len(parts) - 1])
}

@(private)
build_input :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	for info, kind in INPUTS do if info.type != .None && fmt.tprint(kind) == n.def.kind do outs[0].id = input(b, kind)
}

@(private)
build_weather :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	w, a := input(b, .Weather), input(b, .Air)
	for i in 0 ..< 4 do outs[i].id, outs[i + 4].id = member(b, w, PARTS[i], .Number), member(b, a, PARTS[i], .Number)
	outs[8].id = input(b, .Wind)
}

@(private)
build_uv :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	uv := op(b, .Mul, get(b, n, "UV"), get(b, n, "Scale"))
	move := get(b, n, "Move")
	speed := get(b, n, "Speed")
	if !all_are(b, speed, 0) do move = op(b, .Add, move, op(b, .Mul, speed, convert(b, input(b, .Time), .Vec2)))
	uv = op(b, .Add, uv, move)
	if turn := get(b, n, "Turn"); !all_are(b, turn, 0) do uv = call(b, "turn_uv", uv, turn, get(b, n, "Pivot"))
	if setting(n, "Mirror") == "true" do uv = call(b, "mirror_uv_tiles", uv)
	outs[0].id = uv
}

@(private)
build_distort :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	uv := get(b, n, "UV")
	p := convert(b, op(b, .Mul, uv, convert(b, get(b, n, "Scale"), .Vec2)), .Vec3)
	x := call(b, "gradient_noise", p)
	y := call(b, "gradient_noise", op(b, .Add, p, constant(b, .Vec3, {17.3, 5.1, 9.7, 0})))
	way := op(b, .Sub, join(b, .Vec2, x, y), constant(b, .Vec2, 0.5))
	outs[0].id = op(b, .Add, uv, op(b, .Mul, way, convert(b, get(b, n, "Amount"), .Vec2)))
}

// Far away, and at low quality, one place chosen by chance stands for all; the filter over time mixes them.
@(private)
by_chance :: proc(b: ^Builder) -> bool {
	return b.level == .Far || b.quality == 0
}

@(private)
build_box :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	in_world := setting(n, "Space") == "World"
	place := !linked(n, "Place") && in_world ? input(b, .World_Place) : get(b, n, "Place")
	p := op(b, .Div, place, convert(b, get(b, n, "Size"), .Vec3))
	name: string
	switch setting(n, "Way") {
	case "Hexagons":      name = by_chance(b) ? "look_box_hex_quick" : "look_box_hex"
	case "One_By_Chance": name = "look_box_quick"
	case:                 name = by_chance(b) ? "look_box_quick" : "look_box"
	}
	outs[0].id = call(b, name, p, input(b, in_world ? .World_Normal : .Object_Normal), get(b, n, "Sharpness"), number(b, in_world ? 0 : 1))
}

@(private)
build_hexagons :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	outs[0].id = call(b, by_chance(b) ? "look_hex_quick" : "look_hex", get(b, n, "UV"), get(b, n, "Turn"), get(b, n, "Sharpness"))
}

@(private)
build_cells :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	outs[0].id = call(b, by_chance(b) ? "look_cells_quick" : "look_cells", get(b, n, "UV"), get(b, n, "Turn"), get(b, n, "Vary_Size"), get(b, n, "Sharpness"))
}

// The first layer of a folder of pictures, as a number that may change.
@(private)
picture_layer :: proc(b: ^Builder, n: ^Node, key: string, kind: Parameter_Kind) -> Id {
	path, name := setting(n, key), setting(n, "Name")
	if path == "" do complain(b, fmt.tprintf("%s is missing", key))
	return parameter_value(b, {name = name != "" ? name : path != "" ? path : n.name, type = .Number, kind = kind, path = path})
}

@(private)
build_sharpen :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	look := get(b, n, "Look")
	// One place alone has nothing to win against.
	outs[0].id = taps_of(b, look) < 2 ? look : call(b, "look_sharpen", look, picture_layer(b, n, "Folder", .Pictures), get(b, n, "Contrast"))
}

@(private)
build_parallax :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	uv := get(b, n, "UV")
	if by_chance(b) || b.stage == .Vertex do outs[0].id = uv
	else do outs[0].id = call(b, "parallax", uv, picture_layer(b, n, "Folder", .Pictures), get(b, n, "Depth"), get(b, n, "Steps"), get(b, n, "Fade"))
}

@(private)
build_pictures :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	look, layer := get(b, n, "Look"), picture_layer(b, n, "Folder", .Pictures)
	keep_contrast := taps_of(b, look) < 2 ? number(b, 0) : get(b, n, "Keep_Contrast")
	color := call(b, "read_colors", look, layer, keep_contrast)
	detail := call(b, "read_details", look, layer, get(b, n, "Bump"))
	outs[0].id = member(b, color, ".xyz", .Vec3)
	outs[1].id = member(b, detail, ".bump", .Bump)
	outs[2].id = member(b, detail, ".roughness", .Number)
	outs[3].id = member(b, detail, ".occlusion", .Number)
	outs[4].id = member(b, color, ".w", .Number)
}

@(private)
build_picture :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	// Colours are kept as their square roots; see materials.odin.
	v := call(b, "read_picture", get(b, n, "Look"), picture_layer(b, n, "File", setting(n, "Holds") == "Colors" ? .Picture : .Data))
	if setting(n, "Holds") == "Colors" {
		rgb := member(b, v, ".xyz", .Vec3)
		v = join(b, .Vec4, ..split_all(b, op(b, .Mul, rgb, rgb), member(b, v, ".w", .Number)))
	}
	outs[0].id = member(b, v, ".xyz", .Vec3)
	for i in 0 ..< 4 do outs[i + 1].id = member(b, v, PARTS[i], .Number)
}

@(private)
split_all :: proc(b: ^Builder, rgb, a: Id) -> []Id {
	out := make([]Id, 4, context.temp_allocator)
	for i in 0 ..< 3 do out[i] = member(b, rgb, PARTS[i], .Number)
	out[3] = a
	return out
}

@(private)
build_picture_state :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	v := call(b, "picture_state", get(b, n, "Look"), picture_layer(b, n, "Folder", .Pictures))
	for i in 0 ..< 2 do outs[i].id = member(b, v, PARTS[i], .Number)
}

@(private)
build_normal_picture :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	outs[0].id = call(b, "read_bump", get(b, n, "Look"), picture_layer(b, n, "File", .Data), get(b, n, "Strength"))
}

@(private)
build_slope :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	degrees :: proc(b: ^Builder, id: Id) -> Id { return op(b, .Cos, op(b, .Mul, id, number(b, 0.017453293))) }
	bump := get(b, n, "Bump")
	normal := all_are(b, bump, 0) ? input(b, .World_Normal) : call(b, "bumped_normal", bump)
	outs[0].id = op(b, .Smoothstep, degrees(b, get(b, n, "To")), degrees(b, get(b, n, "From")), op(b, .Dot, normal, input(b, .Up)))
}

@(private)
build_distance_fade :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	outs[0].id = op(b, .Sub, number(b, 1), op(b, .Smoothstep, get(b, n, "From"), get(b, n, "To"), input(b, .Distance)))
}

@(private)
scaled_place :: proc(b: ^Builder, n: ^Node) -> Id {
	return op(b, .Mul, get(b, n, "Place"), convert(b, get(b, n, "Scale"), .Vec3))
}

@(private)
build_noise :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	p := scaled_place(b, n)
	octaves := clamp(int(setting_number(n, "Octaves")), 1, 8)
	drawn := by_chance(b) ? (octaves + 1) / 2 : octaves // the others count with their average
	switch setting(n, "Kind") {
	case "Value":    outs[0].id = call(b, "value_noise", p)
	case "Gradient": outs[0].id = call(b, "gradient_noise", p)
	case "Simplex":  outs[0].id = call(b, "simplex_noise", p)
	case "Ridged":   outs[0].id = call(b, "ridged_noise", p, number(b, f32(octaves)), number(b, f32(drawn)), get(b, n, "Rough"), number(b, 2.03))
	case:            outs[0].id = call(b, "fractal_noise", p, number(b, f32(octaves)), number(b, f32(drawn)), get(b, n, "Rough"), number(b, 2.03))
	}
}

@(private)
build_cell_noise :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	v := call(b, "cell_noise", scaled_place(b, n), get(b, n, "Disorder"))
	for i in 0 ..< 3 do outs[i].id = member(b, v, PARTS[i], .Number)
}

@(private)
build_curl :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	outs[0].id = call(b, "curl_noise", scaled_place(b, n))
}

// ((n - 1) / (n + 1))^2 is what is mirrored at right angles; Specular is that over 8 %.
@(private)
build_specular :: proc(b: ^Builder, n: ^Node, outs: []Slot) {
	i := get(b, n, "Index")
	f := op(b, .Div, op(b, .Sub, i, number(b, 1)), op(b, .Add, i, number(b, 1)))
	outs[0].id = op(b, .Saturate, op(b, .Div, op(b, .Mul, f, f), number(b, 0.08)))
}

// How many places a look asks for.
@(private)
taps_of :: proc(b: ^Builder, look: Id) -> int {
	if look < 0 do return 1
	v := b.values[look]
	if v.op != .Call do return 1
	switch CALLS[v.index].name {
	case "look_grow", "look_sharpen", "look_coarser": return taps_of(b, v.args[0])
	}
	return max(CALLS[v.index].taps, 1)
}
