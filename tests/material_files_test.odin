package tests

import "../engine/material"
import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// Materials as files, and the compiler with its cache. Needs no GPU.

// A folder of its own for each test, empty at the start.
@(private = "file")
fresh_folder :: proc(t: ^testing.T, name: string) -> string {
	folder := fmt.tprintf("build/test_%s_%d", name, os.get_pid())
	os.remove_all(folder)
	testing.expectf(t, os.make_directory_all(folder) == nil, "cannot make %s", folder)
	return folder
}

@(private = "file")
put :: proc(t: ^testing.T, folder, name, text: string) {
	testing.expectf(t, os.write_entire_file(fmt.tprintf("%s/%s", folder, name), transmute([]byte)text) == nil, "cannot write %s", name)
}

@(private = "file")
MASTER :: `{version: 1, nodes: [
	{name: "rough", kind: "Number_Parameter", at: [0, 0], in: {Value: 0.4}},
	{name: "metal", kind: "Number_Parameter", at: [0, 0], in: {Value: 0.1}},
	{name: "out", kind: "Output", at: [0, 0], in: {Roughness: "rough.Out", Metallic: "metal.Out"}},
]}`

// The nearest change counts, one that is dropped gives way to the parent, and all of it survives being saved.
@(test)
instances_follow_their_parents :: proc(t: ^testing.T) {
	folder := fresh_folder(t, "instances")
	defer os.remove_all(folder)
	put(t, folder, "master.json", MASTER)
	put(t, folder, "child.json", `{version: 1, parent: "master", parameters: {rough: 0.6}, switches: {A: true}}`)
	put(t, folder, "grandchild.json", `{version: 1, parent: "child", parameters: {metal: 0.9}, switches: {B: false}}`)
	rough, metal := material.Parameter{name = "rough", usual = 0.4}, material.Parameter{name = "metal", usual = 0.1}
	number :: proc(s: ^material.Set, m: int, p: material.Parameter) -> f32 {
		value, _ := material.parameter_of(s, m, p)
		return value.x
	}
	s: material.Set
	defer material.destroy_set(&s)
	testing.expect_value(t, material.open_set(&s, folder), "")
	last, problem := material.need_material(&s, "grandchild")
	testing.expect_value(t, problem, "")
	if problem != "" do return
	child, master := material.find_material(&s, "child"), material.find_material(&s, "master")
	testing.expect_value(t, material.master_of(&s, last), master)
	testing.expect_value(t, number(&s, last, rough), 0.6)
	testing.expect_value(t, number(&s, last, metal), 0.9)
	testing.expect_value(t, number(&s, child, metal), 0.1)
	switches := material.all_switches(&s, last)
	testing.expect(t, len(switches) == 2 && switches["A"] && !switches["B"])

	before := s.materials[last].version
	material.change_parameter(&s, child, "rough", 0.7)
	testing.expect(t, s.materials[last].version > before)
	testing.expect_value(t, number(&s, last, rough), 0.7)
	material.change_parameter(&s, last, "rough", 0.2)
	testing.expect_value(t, number(&s, last, rough), 0.2)
	testing.expect_value(t, number(&s, child, rough), 0.7)
	testing.expect_value(t, material.save_material(&s, last), "")
	material.drop_parameter(&s, last, "rough")
	testing.expect_value(t, number(&s, last, rough), 0.7)
	testing.expect_value(t, material.reload_material(&s, last), "") // as it was saved
	testing.expect_value(t, number(&s, last, rough), 0.2)
	testing.expect_value(t, number(&s, last, metal), 0.9)
}

// Parents in a circle are refused, and the material from before stays.
@(test)
circles_of_parents_are_refused :: proc(t: ^testing.T) {
	folder := fresh_folder(t, "circles")
	defer os.remove_all(folder)
	put(t, folder, "master.json", MASTER)
	put(t, folder, "a.json", `{version: 1, parent: "master"}`)
	put(t, folder, "b.json", `{version: 1, parent: "a"}`)
	put(t, folder, "x.json", `{version: 1, parent: "y"}`)
	put(t, folder, "y.json", `{version: 1, parent: "x"}`)
	s: material.Set
	defer material.destroy_set(&s)
	testing.expect_value(t, material.open_set(&s, folder), "")
	_, problem := material.need_material(&s, "x")
	testing.expect(t, problem != "")
	b: int
	b, problem = material.need_material(&s, "b")
	testing.expect_value(t, problem, "")
	put(t, folder, "a.json", `{version: 1, parent: "b"}`)
	testing.expect(t, material.reload_material(&s, material.find_material(&s, "a")) != "")
	testing.expect_value(t, material.master_of(&s, b), material.find_material(&s, "master"))
}

@(private = "file")
SMALL :: `#include "%s"
RWStructuredBuffer<float> o;
[shader("compute")] [numthreads(1, 1, 1)] void main() {{ o[0] = value() + %d; }}
`

@(private = "file")
wait_for :: proc(t: ^testing.T, c: ^material.Compiler, count: int) -> (jobs: [dynamic]^material.Job) {
	start := time.tick_now()
	for len(jobs) < count && time.duration_seconds(time.tick_since(start)) < 30 {
		if j, ok := material.take(c); ok do append(&jobs, j)
		else do time.sleep(time.Millisecond)
	}
	testing.expect_value(t, len(jobs), count)
	return
}

@(private = "file")
free_jobs :: proc(jobs: [dynamic]^material.Job) {
	for j in jobs do material.destroy_job(j)
	delete(jobs)
}

// Only what includes a changed file, directly or through others, is compiled again. What was compiled before is found.
@(test)
changed_files_reach_only_their_users :: proc(t: ^testing.T) {
	folder := fresh_folder(t, "cache")
	defer os.remove_all(folder)
	put(t, folder, "deep.slang", "float deep() { return 1; }\n")
	put(t, folder, "user.slang", "#include \"deep.slang\"\nfloat value() { return deep(); }\n")
	put(t, folder, "other.slang", "float value() { return 2; }\n")
	c: material.Compiler
	testing.expect_value(t, material.start_compiler(&c, folder, fmt.tprintf("%s/cache", folder)), "")
	defer material.stop_compiler(&c)
	user, other := fmt.tprintf(SMALL, "user.slang", 0), fmt.tprintf(SMALL, "other.slang", 0)
	a, b := material.submit(&c, user), material.submit(&c, other)
	jobs := wait_for(t, &c, 2)
	for j in jobs do testing.expectf(t, j.state == .Done && !j.cached, "%v: %s", j.state, j.log)
	free_jobs(jobs)

	put(t, folder, "deep.slang", "float deep() { return 1.5; }\n")
	testing.expect(t, material.key_of(&c, user) != a)
	testing.expect_value(t, material.key_of(&c, other), b)
	_, _ = material.submit(&c, user), material.submit(&c, other)
	jobs = wait_for(t, &c, 2)
	for j in jobs do testing.expectf(t, j.state == .Done && j.cached == (j.key == b), "%v: %s", j.state, j.log)
	free_jobs(jobs)
	testing.expect_value(t, c.compiled, 3)

	// A mistake is told, leaves nothing in the cache, and is gone with the file as it was.
	put(t, folder, "deep.slang", "float deep() { return nothing_like_this; }\n")
	broken := material.submit(&c, user)
	jobs = wait_for(t, &c, 1)
	for j in jobs do testing.expectf(t, j.state == .Failed && strings.contains(j.log, "nothing_like_this"), "%v: %s", j.state, j.log)
	free_jobs(jobs)
	testing.expect(t, !os.exists(material.cache_path(&c, broken)))
	put(t, folder, "deep.slang", "float deep() { return 1; }\n")
	testing.expect_value(t, material.key_of(&c, user), a)
}

// Many threads ask for the same few shaders at once.
@(test)
shaders_are_compiled_side_by_side :: proc(t: ^testing.T) {
	folder := fresh_folder(t, "threads")
	defer os.remove_all(folder)
	put(t, folder, "one.slang", "float value() { return 1; }\n")
	c: material.Compiler
	testing.expect_value(t, material.start_compiler(&c, folder, fmt.tprintf("%s/cache", folder), 4), "")
	defer material.stop_compiler(&c)
	KINDS :: 6
	ask :: proc(c: ^material.Compiler) {
		for i in 0 ..< KINDS do material.submit(c, fmt.tprintf(SMALL, "one.slang", i))
		free_all(context.temp_allocator)
	}
	threads: [4]^thread.Thread
	for &h in threads do h = thread.create_and_start_with_poly_data(&c, ask)
	for h in threads {
		thread.join(h)
		thread.destroy(h)
	}
	start := time.tick_now()
	for material.busy(&c) > 0 && time.duration_seconds(time.tick_since(start)) < 30 do time.sleep(time.Millisecond)
	seen: map[material.Key]bool
	defer delete(seen)
	for {
		j, ok := material.take(&c)
		if !ok do break
		testing.expectf(t, j.state == .Done && os.exists(j.path), "%v: %s", j.state, j.log)
		seen[j.key] = true
		material.destroy_job(j)
	}
	testing.expect_value(t, len(seen), KINDS)
	testing.expect_value(t, intrinsics.atomic_load(&c.compiled), KINDS)
}

// What is not wanted any more stops, and leaves neither a result nor half a file.
@(test)
unwanted_shaders_are_dropped :: proc(t: ^testing.T) {
	folder := fresh_folder(t, "cancel")
	defer os.remove_all(folder)
	put(t, folder, "one.slang", "float value() { return 1; }\n")
	c: material.Compiler
	testing.expect_value(t, material.start_compiler(&c, folder, fmt.tprintf("%s/cache", folder), 1), "")
	defer material.stop_compiler(&c)
	keys: [5]material.Key
	for &k, i in keys do k = material.submit(&c, fmt.tprintf(SMALL, "one.slang", i))
	for k in keys[1:] do material.cancel(&c, k)
	jobs := wait_for(t, &c, 5)
	defer free_jobs(jobs)
	for j in jobs do if j.key != keys[0] {
		testing.expect_value(t, j.state, material.Job_State.Stopped)
		testing.expect(t, !os.exists(material.cache_path(&c, j.key)))
	}
}

// A file read again with a mistake in it leaves the old material alone, and nothing is freed twice or lost.
@(test)
broken_files_leave_the_old_material :: proc(t: ^testing.T) {
	folder := fresh_folder(t, "broken")
	defer os.remove_all(folder)
	put(t, folder, "master.json", MASTER)
	s: material.Set
	defer material.destroy_set(&s)
	testing.expect_value(t, material.open_set(&s, folder), "")
	m, problem := material.need_material(&s, "master")
	testing.expect_value(t, problem, "")
	old := s.materials[m].graph
	for text in ([?]string{
		`{version: 1, nodes: [`,
		`{version: 1, nodes: [{name: "a", kind: "Nothing_Like_This", at: [0, 0]}]}`,
		`{version: 1, nodes: [{name: "out", kind: "Output", at: [0, 0], in: {Roughness: "nobody.Out"}}]}`,
		`{version: 1, nodes: [{name: "n", kind: "Number_Parameter", at: [0, 0]}, {name: "out", kind: "Output", at: [0, 0], in: {Roughness: "n.Nowhere"}}]}`,
		`{version: 1, nodes: [{name: "f", kind: "Function", at: [0, 0], set: {File: "missing"}}]}`,
		`{version: 1, nodes: [{name: "out", kind: "Output", at: [0, 0]}], parameters: {rough: "a", metal: {}}}`,
		`{version: 1, nodes: [{name: "out", kind: "Output", at: [0, 0]}], switches: {A: 3}}`,
	}) {
		put(t, folder, "master.json", text)
		problem = material.reload_material(&s, m)
		testing.expectf(t, problem != "", "accepted: %s", text)
		testing.expect(t, s.materials[m].graph == old)
	}
}
