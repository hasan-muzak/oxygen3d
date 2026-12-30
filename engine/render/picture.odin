package render

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:reflect"

// How the camera turns light into a picture: lens, shutter, film and grading.
//
// Only numbers, so that two of them can be mixed. An effect whose amount is 0 records no passes and owns no memory.
// The exposure itself is part of the environment, see environment.Exposure.
Picture :: struct {
	// The camera. The width of what it sees comes from the view, and with the sensor gives the focal length.
	sensor:         f64, // width, mm
	f_stop:         f64,
	blades:         f64, // of the aperture; below 3 it is round
	blade_curve:    f64, // 0: straight blades, 1: a circle again
	squeeze:        f64, // of an anamorphic lens: height of blurred points over their width

	// Depth of field.
	defocus:        f64, // 1: as the lens would do it, more exaggerates
	focus:          f64, // metres; 0 finds what stands in the middle of the picture
	focus_speed:    f64, // share of the way per second, in powers of e
	focus_near:     f64, // limits when it finds it by itself, metres
	focus_far:      f64,

	// Motion blur.
	camera_blur:    f64, // share of the camera's movement that shows
	object_blur:    f64, // the same for things that move by themselves
	shutter:        f64, // degrees; at 360 it stays open for the whole frame
	longest_blur:   f64, // share of the picture's height

	// Light in the lens.
	glare:          f64, // share of the light that it scatters
	flare:          f64, // reflections of the sun between the lenses

	// Local exposure: areas that are too dark or bright are brought closer to the rest.
	open_shadows:   f64, // 0 to 1
	hold_lights:    f64,
	local_contrast: f64, // 0 leaves the detail within an area as it is

	// Grading, of light before it is mapped to the display.
	stops:          f64,
	contrast:       f64, // around middle grey
	saturation:     f64,
	vibrance:       f64, // saturation where there is little of it
	tint:           f64, // -1 green to 1 magenta; the colour temperature is Exposure.white
	pale_lights:    f64, // how far bright colours fade to white
	lift:           [3]f64,
	gamma:          [3]f64,
	gain:           [3]f64,
	shadows:        [3]f64, // colours multiplied into the dark, the middle and the bright parts
	middle:         [3]f64,
	lights:         [3]f64,
	mix_red:        [3]f64, // what the new red is made of
	mix_green:      [3]f64,
	mix_blue:       [3]f64,
	look:           f64, // share of the table from a file, see load_look

	// Only for Tone.Filmic.
	film_contrast:  f64,
	film_shoulder:  f64,
	film_white:     f64, // times middle grey that comes out as white

	// The last step.
	sharpen:        f64,
	fringe:         f64, // colours apart at the corners, in thousandths of the width
	distortion:     f64, // above 0: barrel, below: pincushion
	vignette:       f64,
	vignette_size:  f64, // where it begins, share of the way to the corner
	vignette_round: f64, // 1: a circle, 0: follows the shape of the picture
	vignette_at:    [2]f64, // its middle, from that of the picture
	grain:          f64,
	grain_size:     f64, // pixels at 1080 lines
	grain_color:    f64,
}

// The numbers of a picture in a row.
PICTURE_VALUES :: size_of(Picture) / size_of(f64)

NEUTRAL_PICTURE :: Picture {
	sensor = 36, f_stop = 2.8, blades = 0, squeeze = 1,
	focus_speed = 6, focus_near = 0.3, focus_far = 100_000,
	shutter = 180, longest_blur = 0.04,
	glare = 0.06,
	contrast = 1, saturation = 1,
	gamma = 1, gain = 1, shadows = 1, middle = 1, lights = 1,
	mix_red = {1, 0, 0}, mix_green = {0, 1, 0}, mix_blue = {0, 0, 1},
	film_contrast = 1.35, film_shoulder = 0.97, film_white = 90,
	vignette_size = 0.35, vignette_round = 0.5, grain_size = 1.5,
}

// How the brightness of the scene becomes that of the display.
Tone :: enum u32 { // the order matches shaders/grade.slang
	AgX,     // polynomial fit of the transform by Troy Sobotka
	ACES,    // fit of the ACES 1 output transform by Stephen Hill, not the transform itself
	Neutral, // Khronos PBR Neutral: colours stay what they are up to 80 percent
	Filmic,  // after Lottes 2016, shaped by film_contrast, film_shoulder and film_white
	Clipped, // no mapping at all, to check values
}

// A place in the world that changes the picture.
Volume :: struct {
	center:   [3]f64, // planet-centred, metres
	radius:   f64, // fully inside; 0 for everywhere
	fade:     f64, // metres beyond the radius until nothing is left
	weight:   f64,
	priority: f64, // later ones are laid over those with less
	set:      [PICTURE_VALUES]bool, // the numbers it changes
	values:   Picture,
}

@(private)
MAX_VOLUMES :: 64

@(private)
row :: proc "contextless" (p: ^Picture) -> ^[PICTURE_VALUES]f64 {
	return (^[PICTURE_VALUES]f64)(p)
}

// The picture at a place: the base with every volume over it, by priority. Equal ones keep their order.
mix_picture :: proc(base: Picture, volumes: []Volume, camera: [3]f64) -> Picture {
	out := base
	order: [MAX_VOLUMES]int
	n := 0
	for v, i in volumes {
		if n == MAX_VOLUMES do break
		at := n
		for at > 0 && volumes[order[at - 1]].priority > v.priority {
			order[at] = order[at - 1]
			at -= 1
		}
		order[at] = i
		n += 1
	}
	for i in order[:n] {
		v := volumes[i]
		share := clamp(v.weight, 0, 1)
		if v.radius > 0 {
			outside := linalg.length(camera - v.center) - v.radius
			x := v.fade > 0 ? clamp(1 - outside / v.fade, 0, 1) : outside <= 0 ? 1 : 0
			share *= x * x * (3 - 2 * x)
		}
		if share <= 0 do continue
		to, from := row(&out), row(&v.values)
		for on, k in v.set do if on do to[k] += (from[k] - to[k]) * share
	}
	return out
}

@(private)
Limits :: struct {
	name:      string,
	low, high: f64,
}

@(private)
PICTURE_LIMITS := [?]Limits {
	{"sensor", 4, 100}, {"f_stop", 0.7, 64}, {"blades", 0, 12}, {"blade_curve", 0, 1}, {"squeeze", 0.5, 3},
	{"defocus", 0, 20}, {"focus", 0, 1e7}, {"focus_speed", 0.1, 1000}, {"focus_near", 0.05, 1e6}, {"focus_far", 0.1, 1e7},
	{"camera_blur", 0, 1}, {"object_blur", 0, 1}, {"shutter", 0, 360}, {"longest_blur", 0, 0.1},
	{"glare", 0, 1}, {"flare", 0, 4}, {"open_shadows", 0, 1}, {"hold_lights", 0, 1}, {"local_contrast", -1, 2},
	{"stops", -10, 10}, {"contrast", 0.2, 3}, {"saturation", 0, 3}, {"vibrance", -1, 1}, {"tint", -1, 1}, {"pale_lights", 0, 1},
	{"lift", -0.5, 0.5}, {"gamma", 0.2, 5}, {"gain", 0, 5}, {"shadows", 0, 4}, {"middle", 0, 4}, {"lights", 0, 4},
	{"mix_red", -2, 3}, {"mix_green", -2, 3}, {"mix_blue", -2, 3}, {"look", 0, 1},
	{"film_contrast", 0.8, 3}, {"film_shoulder", 0.5, 1}, {"film_white", 5, 5000},
	{"sharpen", 0, 1}, {"fringe", 0, 20}, {"distortion", -0.3, 0.5}, {"vignette", 0, 1}, {"vignette_size", 0, 0.95}, {"vignette_round", 0, 1},
	{"vignette_at", -0.5, 0.5}, {"grain", 0, 1}, {"grain_size", 1, 8}, {"grain_color", 0, 1},
}

// Where the numbers of a field begin and how many there are.
@(private)
picture_field :: proc(name: string) -> (first, count: int, ok: bool) {
	f := reflect.struct_field_by_name(Picture, name)
	if f.type == nil do return
	return int(f.offset) / size_of(f64), f.type.size / size_of(f64), true
}

// Brings every number into the range that works. Returns what it changed, in the temporary allocator.
validate_picture :: proc(p: ^Picture) -> (changed: []string) {
	out := make([dynamic]string, context.temp_allocator)
	for l in PICTURE_LIMITS {
		first, count, _ := picture_field(l.name)
		for &x in row(p)[first:first + count] {
			old := x
			x = math.is_nan(old) ? l.low : clamp(old, l.low, l.high)
			if x != old do append(&out, fmt.tprintf("%s: %v is outside %v to %v", l.name, old, l.low, l.high))
		}
	}
	return out[:]
}

// What a file holds. Volumes name only the numbers they change:
// {"tone": "AgX", "picture": {"contrast": 1.1}, "volumes": [{"center": [0, 0, 0], "radius": 50, "set": {"stops": -1}}]}
Picture_File :: struct {
	tone:    Tone,
	picture: Picture,
	volumes: [dynamic]Volume,
	probes:  [dynamic]Reflection_Probe, // for reflections
}

// Reads a file over `out`; what the file leaves out keeps its value. Volumes replace the ones there were. `problem` is
// empty on success and lives in the temporary allocator.
load_picture_file :: proc(path: string, out: ^Picture_File) -> (problem: string) {
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return fmt.tprintf("cannot read %s (%v)", path, err)
	value, wrong := json.parse(text, allocator = context.temp_allocator)
	if wrong != nil do return fmt.tprintf("%s: %v", path, wrong)
	root, is_object := value.(json.Object)
	if !is_object do return fmt.tprintf("%s: has to be an object", path)

	number :: proc(v: json.Value) -> (x: f64, ok: bool) {
		#partial switch n in v {
		case json.Float:   return n, true
		case json.Integer: return f64(n), true
		}
		return
	}
	numbers :: proc(v: json.Value, out: []f64) -> bool {
		if len(out) == 1 {
			x, ok := number(v)
			if ok do out[0] = x
			return ok
		}
		list, ok := v.(json.Array)
		if !ok || len(list) != len(out) do return false
		for item, i in list {
			x := number(item) or_return
			out[i] = x
		}
		return true
	}
	fill :: proc(v: json.Value, p: ^Picture, set: ^[PICTURE_VALUES]bool) -> (problem: string) {
		object, ok := v.(json.Object)
		if !ok do return "the numbers have to be an object"
		for name, item in object {
			first, count, known := picture_field(name)
			if !known do return fmt.tprintf("\"%s\" is unknown", name)
			if !numbers(item, row(p)[first:first + count]) do return fmt.tprintf("\"%s\" needs %d number%s", name, count, count > 1 ? "s" : "")
			if set != nil do for &on in set[first:first + count] do on = true
		}
		if changed := validate_picture(p); len(changed) > 0 do return changed[0]
		return ""
	}

	tone, picture := out.tone, out.picture
	if v, given := root["tone"]; given {
		name, _ := v.(json.String)
		known: bool
		if tone, known = reflect.enum_from_name(Tone, name); !known do return fmt.tprintf("%s: the tone \"%s\" is unknown", path, name)
	}
	if v, given := root["picture"]; given do if bad := fill(v, &picture, nil); bad != "" do return fmt.tprintf("%s: %s", path, bad)
	volumes := make([dynamic]Volume, context.temp_allocator)
	if v, given := root["volumes"]; given {
		list, ok := v.(json.Array)
		if !ok || len(list) > MAX_VOLUMES do return fmt.tprintf("%s: \"volumes\" has to be a list of at most %d", path, MAX_VOLUMES)
		for item, i in list {
			object, is := item.(json.Object)
			if !is do return fmt.tprintf("%s: volume %d has to be an object", path, i)
			one := Volume{weight = 1, values = NEUTRAL_PICTURE}
			for name, x in object {
				ok = true
				switch name {
				case "center":   ok = numbers(x, one.center[:])
				case "radius":   one.radius, ok = number(x)
				case "fade":     one.fade, ok = number(x)
				case "weight":   one.weight, ok = number(x)
				case "priority": one.priority, ok = number(x)
				case "set":
					if bad := fill(x, &one.values, &one.set); bad != "" do return fmt.tprintf("%s: volume %d: %s", path, i, bad)
				case: ok = false
				}
				if !ok || one.radius < 0 || one.fade < 0 do return fmt.tprintf("%s: volume %d: \"%s\" is wrong", path, i, name)
			}
			append(&volumes, one)
		}
	}
	probes := make([dynamic]Reflection_Probe, context.temp_allocator)
	if v, given := root["probes"]; given {
		list, ok := v.(json.Array)
		if !ok do return fmt.tprintf("%s: \"probes\" has to be a list", path)
		for item, i in list {
			object, is := item.(json.Object)
			if !is do return fmt.tprintf("%s: probe %d has to be an object", path, i)
			one := Reflection_Probe{turn = 1}
			for name, x in object {
				ok = true
				switch name {
				case "place":    ok = numbers(x, one.place[:])
				case "turn":
					q: [4]f64
					ok = numbers(x, q[:])
					one.turn = quaternion(x = q.x, y = q.y, z = q.z, w = q.w)
					ok &&= abs(linalg.quaternion_length(one.turn) - 1) < 0.01
				case "size":     ok = numbers(x, one.size[:])
				case "eye":      ok = numbers(x, one.eye[:])
				case "fade":     one.fade, ok = number(x)
				case "priority": one.priority, ok = number(x)
				case "ball":     one.ball, ok = x.(json.Boolean)
				case "moving":   one.moving, ok = x.(json.Boolean)
				case: ok = false
				}
				if !ok || one.size.x < 0 || one.fade < 0 do return fmt.tprintf("%s: probe %d: \"%s\" is wrong", path, i, name)
			}
			append(&probes, one)
		}
	}
	out.tone, out.picture = tone, picture
	clear(&out.volumes)
	append(&out.volumes, ..volumes[:])
	clear(&out.probes)
	append(&out.probes, ..probes[:])
	return ""
}

save_picture_file :: proc(path: string, f: Picture_File) -> (problem: string) {
	context.allocator = context.temp_allocator
	out: struct {
		tone:    Tone,
		picture: Picture,
		volumes: [dynamic]json.Value,
		probes:  [dynamic]json.Value,
	}
	out.tone, out.picture = f.tone, f.picture
	for p in f.probes {
		list :: proc(values: ..f64) -> (a: json.Array) {
			for x in values do append(&a, json.Float(x))
			return
		}
		one: json.Object
		one["place"], one["size"], one["eye"] = list(p.place.x, p.place.y, p.place.z), list(p.size.x, p.size.y, p.size.z), list(p.eye.x, p.eye.y, p.eye.z)
		one["turn"] = p.turn == {} ? list(0, 0, 0, 1) : list(p.turn.x, p.turn.y, p.turn.z, p.turn.w)
		one["fade"], one["priority"], one["ball"], one["moving"] = json.Float(p.fade), json.Float(p.priority), json.Boolean(p.ball), json.Boolean(p.moving)
		append(&out.probes, one)
	}
	for v in f.volumes {
		values := v.values
		set: json.Object
		for l in PICTURE_LIMITS {
			first, count, _ := picture_field(l.name)
			if !v.set[first] do continue
			if count == 1 do set[l.name] = json.Float(row(&values)[first])
			else {
				list: json.Array
				for x in row(&values)[first:first + count] do append(&list, json.Float(x))
				set[l.name] = list
			}
		}
		one: json.Object
		center: json.Array
		for x in v.center do append(&center, json.Float(x))
		one["center"], one["radius"], one["fade"], one["weight"], one["priority"], one["set"] = center, json.Float(v.radius), json.Float(v.fade), json.Float(v.weight), json.Float(v.priority), set
		append(&out.volumes, one)
	}
	text, wrong := json.marshal(out, {pretty = true, use_enum_names = true})
	if wrong != nil do return fmt.tprintf("cannot write %s (%v)", path, wrong)
	if err := os.write_entire_file(path, text); err != nil do return fmt.tprintf("cannot write %s (%v)", path, err)
	return ""
}
