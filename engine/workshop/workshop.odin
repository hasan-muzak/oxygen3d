package workshop

import "../script"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Builds the scripts whenever a file of theirs has changed, on a thread of its own, and gives them to a game that is running.

Workshop :: struct {
	folder:  string, // of the scripts
	out:     string, // for the libraries
	thread:  ^thread.Thread,
	mutex:   sync.Mutex,
	ready:   string, // a library that waits to be taken over; owned
	problem: string, // what the compiler said about the last change; owned, empty when all is well
	news:    bool,
	busy:    bool,
	ending:  bool,
	builds:  int,

	// Only the thread of the game touches these.
	loaded:  [dynamic]dynlib.Library, // never unloaded while the game runs: scripts may remember texts that lie in them
	seconds: f64, // the last build took
}

// Must match what scripts/register.odin exports.
@(private)
Shape_Call :: #type proc() -> script.Shape_Of_Data
@(private)
Scripts_Call :: #type proc(r: ^script.Registry)

// Must not move until close.
open :: proc(w: ^Workshop, folder, out: string) {
	w.folder, w.out = strings.clone(folder), strings.clone(out)
	_ = os.make_directory_all(out)
	w.busy = true
	w.thread = thread.create_and_start_with_data(w, watch, context)
}

// After the game is destroyed.
close :: proc(w: ^Workshop) {
	sync.atomic_store(&w.ending, true)
	thread.join(w.thread)
	thread.destroy(w.thread)
	for l in w.loaded do dynlib.unload_library(l)
	delete(w.loaded)
	delete(w.ready)
	delete(w.problem)
	delete(w.folder)
	delete(w.out)
	w^ = {}
}

// Between two frames. `told` is something to show, empty most of the time, in the temporary allocator.
step :: proc(w: ^Workshop, g: ^script.Game) -> (told: string, ok: bool) {
	ready, problem: string
	news: bool
	seconds: f64
	{
		sync.guard(&w.mutex)
		news, w.news = w.news, false
		ready, w.ready = w.ready, ""
		problem = strings.clone(w.problem, context.temp_allocator)
		seconds = w.seconds
	}
	if !news do return "", true
	if problem != "" do return problem, false
	defer delete(ready)
	began := time.tick_now()
	first := len(w.loaded) == 0
	lost: int
	if lost, problem = load(w, g, ready); problem != "" do return problem, false
	return fmt.tprintf("scripts %s: %d kinds, built in %.2f s, taken over in %.1f ms%s", first ? "loaded" : "changed", len(g.kinds), seconds,
		time.duration_milliseconds(time.tick_since(began)), lost > 0 ? fmt.tprintf("; %d fields began anew", lost) : ""), true
}

// Also for a finished game, which has a library and no workshop.
load :: proc(w: ^Workshop, g: ^script.Game, path: string) -> (lost: int, problem: string) {
	// Without a folder, the system would look in its own places.
	full, _ := os.get_absolute_path(path, context.temp_allocator)
	library, ok := dynlib.load_library(full)
	if !ok do return 0, fmt.tprintf("%s cannot be loaded: %s", path, dynlib.last_error())
	shape, shape_there := dynlib.symbol_address(library, "oxygen_shape")
	scripts, scripts_there := dynlib.symbol_address(library, "oxygen_scripts")
	if !shape_there || !scripts_there {
		dynlib.unload_library(library)
		return 0, fmt.tprintf("%s has no scripts; see scripts/register.odin", path)
	}
	if (cast(Shape_Call)shape)() != script.SHAPE {
		dynlib.unload_library(library)
		return 0, fmt.tprintf("%s was built for another version of the engine; build both again", path)
	}
	r: script.Registry
	defer delete(r.kinds)
	(cast(Scripts_Call)scripts)(&r)
	append(&w.loaded, library)
	first := len(w.loaded) == 1
	lost = script.adopt(g, &r)
	if first && r.begin != nil {
		context.allocator = g.heap
		r.begin(g)
	}
	return
}

// ---------------------------------------------------------------- the thread

@(private)
watch :: proc(data: rawptr) {
	w := cast(^Workshop)data
	known: i64 = -1
	for !sync.atomic_load(&w.ending) {
		free_all(context.temp_allocator)
		if now := newest(w.folder); now != known {
			known = now
			sync.atomic_store(&w.busy, true)
			build(w)
			sync.atomic_store(&w.busy, false)
		}
		time.sleep(100 * time.Millisecond)
	}
}

// Changes whenever a file is saved, added or removed.
@(private)
newest :: proc(folder: string) -> (sum: i64) {
	files, err := os.read_directory_by_path(folder, 0, context.temp_allocator)
	if err != nil do return
	for f in files do if strings.has_suffix(f.name, ".odin") {
		sum = sum * 31 + time.to_unix_nanoseconds(f.modification_time) + f.size
		for c in f.name do sum = sum * 31 + i64(c)
	}
	return
}

@(private)
build :: proc(w: ^Workshop) {
	began := time.tick_now()
	w.builds += 1
	// A new name each time, as the system gives back the old library for an old name.
	path := fmt.tprintf("%s/scripts_%d_%d.dylib", w.out, os.get_pid(), w.builds)
	state, _, errors, err := os.process_exec({command = {"odin", "build", w.folder, "-build-mode:dll", fmt.tprintf("-out:%s", path), "-o:speed"}}, context.temp_allocator)
	problem: string
	if err != nil do problem = fmt.tprintf("the compiler does not start: %v", err)
	else if state.exit_code != 0 do problem = strings.trim_space(string(errors))
	sync.guard(&w.mutex)
	delete(w.problem)
	delete(w.ready)
	w.problem, w.ready = strings.clone(problem), problem == "" ? strings.clone(path) : ""
	w.seconds = time.duration_seconds(time.tick_since(began))
	w.news = true
}
