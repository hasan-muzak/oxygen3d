package tests

import "../engine/gpu"
import "../engine/render"
import "base:runtime"
import "core:os"
import "core:strings"
import "core:testing"

// A mistake in the file must be named, not drawn.
@(test)
wrong_materials_are_refused :: proc(t: ^testing.T) {
	gpu.autorelease_scope()
	if !testing.expect(t, start_gpu()) do return
	context.allocator = runtime.default_allocator()
	_ = os.make_directory("build/material")
	cases := [][2]string {
		{`{"layers": [], "rules": []}`, "layers"},
		{`{"layers": [{"name": "a", "size": 2}], "rules": [{"layer": "b"}]}`, "unknown layer \"b\""},
		{`{"layers": [{"name": "a", "size": 2}], "rules": [{"layer": "a", "slope": [30, 30]}]}`, "are the same"},
		{`{"layers": [{"name": "a", "size": 0}], "rules": [{"layer": "a"}]}`, "size in metres"},
		{`{"layers": [{"name": "a", "size": 2}], "rules": [{"layer": "a"}]}`, "no color.jpg"},
		{`{"layers": `, "material.json"},
	}
	for c in cases {
		_ = os.write_entire_file("build/material/material.json", transmute([]byte)c[0])
		material, problem := render.load_material("build/material/material.json")
		testing.expectf(t, strings.contains(problem, c[1]), "%s gave \"%s\"", c[0], problem)
		if problem == "" do render.destroy_material(&material)
	}
}
