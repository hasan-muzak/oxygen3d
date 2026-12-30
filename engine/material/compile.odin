package material

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Turns Slang into Metal beside everything else. slangc runs as a program of its own: it can be stopped when nobody
// waits for it any more, and takes nothing along when it falls over.
//
// What comes out stays in a folder, named after all that went in: the code, every file it includes, the compiler and
// its options. Nothing else counts, so moved nodes and new names compile nothing, and two materials with the same code
// share a shader.

SLANGC  :: "tools/slang/bin/slangc"
OPTIONS := [?]string{"-target", "metal", "-matrix-layout-column-major", "-O2"}

// What the code of a material includes, and what those include.
LIBRARY_FILES := [?]string{"things.slang", "things_common.slang", "material_library.slang", "pages.slang", "material_noise.slang", "material_models.slang", "lighting_common.slang", "common.slang", "crowd_common.slang"}

Key :: distinct u128

Job_State :: enum u8 {
	Waiting,
	Running,
	Done,
	Failed,
	Stopped,
}

Job :: struct {
	key:        Key,
	text:       string, // Slang
	urgent:     bool, // for what somebody is looking at
	first_line: int, // of the surface, see shader_text
	state:      Job_State,
	log:        string, // what the compiler said, when it failed
	path:       string, // of the Metal source
	cached:     bool, // was there already
	seconds:    f64, // the compiler took; 0 when cached
	finishing:  f64, // seconds that `finish` took
	result:     rawptr, // of `finish`
	stop:       bool,
	allocator:  runtime.Allocator, // of all of this
}

Compiler :: struct {
	shaders, cache: string, // folders
	version:        string, // of slangc
	jobs:           [dynamic]^Job, // waiting, running, and finished ones that nobody has taken
	guard:          sync.Mutex,
	wake:           sync.Cond,
	threads:        [dynamic]^thread.Thread,
	quit:           bool,
	// Runs on a worker once the Metal source is there, for making a pipeline from it. A text says what went wrong, and
	// is in the allocator of the heap.
	finish:         proc(data: rawptr, job: ^Job) -> (result: rawptr, problem: string),
	data:           rawptr,
	compiled:       int, // times slangc ran
	hits:           int, // times it did not have to
	files:          map[string]File, // of includes
	files_guard:    sync.Mutex,
	allocator:      runtime.Allocator, // of the one who started it; others may ask from threads with their own
}

@(private)
File :: struct {
	changed: time.Time,
	size:    i64,
	hash:    u128,
	uses:    []string,
}

// `problem` is empty on success and lives in the temporary allocator.
start_compiler :: proc(c: ^Compiler, shaders, cache: string, workers := 2) -> (problem: string) {
	c.allocator = context.allocator
	c.shaders, c.cache = strings.clone(shaders), strings.clone(cache)
	if err := os.make_directory_all(cache); err != nil && !os.is_dir(cache) do return fmt.tprintf("cannot make %s (%v)", cache, err)
	state, out, said, err := os.process_exec({command = {SLANGC, "-v"}}, context.temp_allocator)
	// Without the compiler, what is in the cache can still be used: its version is noted there.
	note := fmt.tprintf("%s/version", cache)
	if err == nil && state.exit_code == 0 {
		c.version = strings.clone(strings.trim_space(len(said) > 0 ? string(said) : string(out)))
		if wrong := os.write_entire_file(note, transmute([]byte)c.version); wrong != nil do return fmt.tprintf("cannot write %s (%v)", note, wrong)
	} else if old, wrong := os.read_entire_file(note, context.temp_allocator); wrong == nil do c.version = strings.clone(string(old))
	else do return fmt.tprintf("%s does not run (%v), and nothing was compiled before", SLANGC, err)
	for _ in 0 ..< workers {
		t := thread.create_and_start_with_data(c, work, context)
		append(&c.threads, t)
	}
	return
}

// Stops what is running. Results that nobody took are lost to the caller, who should take them first.
stop_compiler :: proc(c: ^Compiler) {
	context.allocator = c.allocator
	{
		sync.guard(&c.guard)
		c.quit = true
		for j in c.jobs do intrinsics.atomic_store(&j.stop, true)
		sync.cond_broadcast(&c.wake)
	}
	for t in c.threads {
		thread.join(t)
		thread.destroy(t)
	}
	delete(c.threads)
	for j in c.jobs do destroy_job(j)
	delete(c.jobs)
	for name, f in c.files {
		delete(name)
		for u in f.uses do delete(u)
		delete(f.uses)
	}
	delete(c.files)
	delete(c.shaders)
	delete(c.cache)
	delete(c.version)
	c^ = {}
}

destroy_job :: proc(j: ^Job) {
	context.allocator = j.allocator
	delete(j.text)
	delete(j.log)
	delete(j.path)
	free(j)
}

// What a shader is stored under. Depends on nothing but what decides how it comes out.
key_of :: proc(c: ^Compiler, text: string) -> Key {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s\n%v\n", c.version, OPTIONS)
	names := make([dynamic]string, context.temp_allocator)
	for name in includes_of(text) do gather(c, name, &names)
	slice.sort(names[:])
	{
		sync.guard(&c.files_guard)
		for name in names do fmt.sbprintf(&b, "%s %x\n", name, c.files[name].hash)
	}
	strings.write_string(&b, text)
	return Key(xxhash.XXH3_128(transmute([]byte)strings.to_string(b)))
}

cache_path :: proc(c: ^Compiler, key: Key, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/%032x.metal", c.cache, u128(key), allocator = allocator)
}

// Adds a file and all it includes. One that did not change on disk is not read again.
@(private)
gather :: proc(c: ^Compiler, name: string, names: ^[dynamic]string) {
	context.allocator = c.allocator
	if slice.contains(names[:], name) do return
	append(names, name)
	path := fmt.tprintf("%s/%s", c.shaders, name)
	info, err := os.stat(path, context.temp_allocator)
	uses: []string
	{
		sync.guard(&c.files_guard)
		old, known := c.files[name]
		if !known || old.changed != info.modification_time || old.size != info.size {
			f := File{changed = info.modification_time, size = info.size}
			if err == nil do if text, wrong := os.read_entire_file(path, context.temp_allocator); wrong == nil {
				f.hash = xxhash.XXH3_128(text)
				found := includes_of(string(text))
				f.uses = make([]string, len(found))
				for u, i in found do f.uses[i] = strings.clone(u)
			}
			for u in old.uses do delete(u)
			delete(old.uses)
			if known do c.files[name] = f
			else do c.files[strings.clone(name)] = f
			old = f
		}
		// Another thread may read the file again and free these.
		uses = make([]string, len(old.uses), context.temp_allocator)
		for u, i in old.uses do uses[i] = strings.clone(u, context.temp_allocator)
	}
	for u in uses do gather(c, u, names)
}

@(private)
includes_of :: proc(text: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		s := strings.trim_space(line)
		if !strings.has_prefix(s, "#include") do continue
		from := strings.index_byte(s, '"')
		to := strings.last_index_byte(s, '"')
		if from >= 0 && to > from do append(&out, s[from + 1:to])
	}
	return out[:]
}

// Asks for a shader. The same one asked for twice is compiled once.
submit :: proc(c: ^Compiler, text: string, urgent := false, first_line := 0) -> Key {
	key := key_of(c, text)
	context.allocator = c.allocator
	sync.guard(&c.guard)
	for j in c.jobs do if j.key == key && !intrinsics.atomic_load(&j.stop) {
		j.urgent ||= urgent
		return key
	}
	append(&c.jobs, new_clone(Job{key = key, text = strings.clone(text), urgent = urgent, first_line = first_line, allocator = c.allocator}))
	sync.cond_signal(&c.wake)
	return key
}

// Nobody waits for this one any more.
cancel :: proc(c: ^Compiler, key: Key) {
	sync.guard(&c.guard)
	for j in c.jobs do if j.key == key && j.state <= .Running do intrinsics.atomic_store(&j.stop, true)
}

// A finished job, if there is one; the caller destroys it. Never waits for a compiler.
take :: proc(c: ^Compiler) -> (job: ^Job, ok: bool) {
	sync.guard(&c.guard)
	for j, i in c.jobs do if j.state >= .Done {
		ordered_remove(&c.jobs, i)
		return j, true
	}
	return
}

// How many are not finished.
busy :: proc(c: ^Compiler) -> (n: int) {
	sync.guard(&c.guard)
	for j in c.jobs do if j.state <= .Running do n += 1
	return
}

@(private)
work :: proc(data: rawptr) {
	c := (^Compiler)(data)
	for {
		job: ^Job
		{
			sync.guard(&c.guard)
			for {
				if c.quit do return
				for j in c.jobs do if j.state == .Waiting && (job == nil || j.urgent && !job.urgent) do job = j
				if job != nil do break
				sync.cond_wait(&c.wake, &c.guard)
			}
			job.state = .Running
		}
		state := run(c, job)
		if state == .Done && c.finish != nil {
			start := time.tick_now()
			problem: string
			job.result, problem = c.finish(c.data, job)
			job.finishing = time.duration_seconds(time.tick_since(start))
			if problem != "" {
				job.log = problem
				state = .Failed
			}
		}
		sync.lock(&c.guard)
		job.state = state
		sync.unlock(&c.guard)
		free_all(context.temp_allocator)
	}
}

@(private)
run :: proc(c: ^Compiler, job: ^Job) -> Job_State {
	if intrinsics.atomic_load(&job.stop) do return .Stopped
	job.path = cache_path(c, job.key, context.allocator)
	if os.exists(job.path) {
		job.cached = true
		intrinsics.atomic_add(&c.hits, 1)
		return .Done
	}
	// Written under other names first, since another program may be looking for the same shader.
	base := fmt.tprintf("%s/%032x.%d", c.cache, u128(job.key), os.get_pid())
	source, half, said := fmt.tprintf("%s.slang", base), fmt.tprintf("%s.half", base), fmt.tprintf("%s.log", base)
	defer {
		os.remove(source)
		os.remove(half)
		os.remove(said)
	}
	if err := os.write_entire_file(source, transmute([]byte)job.text); err != nil {
		job.log = fmt.aprintf("cannot write %s (%v)", source, err)
		return .Failed
	}
	log, wrong := os.open(said, {.Write, .Create, .Trunc})
	if wrong != nil {
		job.log = fmt.aprintf("cannot write %s (%v)", said, wrong)
		return .Failed
	}
	command := make([dynamic]string, context.temp_allocator)
	append(&command, SLANGC, source, "-I", c.shaders)
	append(&command, ..OPTIONS[:])
	append(&command, "-o", half)
	start := time.tick_now()
	process, err := os.process_start({command = command[:], stderr = log, stdout = log})
	os.close(log)
	if err != nil {
		job.log = fmt.aprintf("%s does not run (%v)", SLANGC, err)
		return .Failed
	}
	state: os.Process_State
	for {
		state, err = os.process_wait(process, 5 * time.Millisecond)
		if state.exited do break
		if err != nil && err != os.General_Error.Timeout {
			job.log = fmt.aprintf("lost %s (%v)", SLANGC, err)
			return .Failed
		}
		if intrinsics.atomic_load(&job.stop) {
			_ = os.process_kill(process)
			_, _ = os.process_wait(process)
			return .Stopped
		}
	}
	job.seconds = time.duration_seconds(time.tick_since(start))
	intrinsics.atomic_add(&c.compiled, 1)
	if state.exit_code != 0 || !os.exists(half) {
		text, _ := os.read_entire_file(said, context.temp_allocator)
		job.log = len(text) > 0 ? strings.clone(string(text)) : fmt.aprintf("%s stopped with %d", SLANGC, state.exit_code)
		return .Failed
	}
	if strings.contains(job.text, "#define SIDE 1\n") {
		if problem := name_clip_distance(half); problem != "" {
			job.log = strings.clone(problem)
			return .Failed
		}
	}
	if moved := os.rename(half, job.path); moved != nil {
		job.log = fmt.aprintf("cannot write %s (%v)", job.path, moved)
		return .Failed
	}
	return .Done
}

// Slang (2026) knows clip distances but writes them without their name, and hands them to the fragments, where Metal has
// none. build_shaders.sh does the same for the other shaders.
@(private)
name_clip_distance :: proc(path: string) -> (problem: string) {
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return fmt.tprintf("cannot read %s (%v)", path, err)
	b := strings.builder_make(context.temp_allocator)
	named := false
	rest := string(text)
	for line in strings.split_lines_iterator(&rest) {
		s := line
		if strings.has_prefix(s, "    float clip_") && strings.has_suffix(s, " [[]];") {
			s = fmt.tprintf("%s [[clip_distance]];", s[:len(s) - 6])
			named = true
		} else if strings.has_prefix(s, "[[fragment]]") do if at := strings.index(s, " float clip_"); at >= 0 {
			if end := strings.index_byte(s[at:], ','); end >= 0 do s = fmt.tprintf("%s%s", s[:at], s[at + end + 1:])
		}
		strings.write_string(&b, s)
		strings.write_byte(&b, '\n')
	}
	if !named do return fmt.tprintf("%s has no clip distance where one was expected", path)
	if wrong := os.write_entire_file(path, transmute([]byte)strings.to_string(b)); wrong != nil do return fmt.tprintf("cannot write %s (%v)", path, wrong)
	return
}

// The node that a complaint of the compiler is about, or -1. They look like "file.slang(12): error 30015: ...".
node_of_complaint :: proc(log: string, first_line: int, origins: []Origin) -> int {
	rest := log
	for line in strings.split_lines_iterator(&rest) {
		if !strings.contains(line, "error") do continue
		at := strings.index(line, ".slang(")
		if at < 0 do continue
		n := 0
		for ch in line[at + 7:] {
			if ch < '0' || ch > '9' do break
			n = n * 10 + int(ch - '0')
		}
		for o in origins do if o.line == n - first_line do return o.node
	}
	return -1
}
