package script

import wd "../world"
import "base:runtime"
import "core:mem"
import "core:strings"

// Behaviour of single things, written in Odin in the folder scripts/. It is compiled into a library of its own, which the engine loads,
// and loads again when a file has changed, while the game goes on.
//
// A script is a struct that begins with `using me: script.Script`, and procedures that the engine calls. Its other fields are what it
// remembers. The memory of all scripts belongs to the engine, so it outlives the library: after a change of the code, every field that is
// still there under the same name and with the same type has its value.
//
// The library and the engine each have their own copy of this package. So nothing here may be a global variable: everything hangs on Game.

Script :: struct {
	entity: wd.Id,
	id:     Script_Id,
	off:    bool, // no update and no tick as long as this is set; messages and timers still come
}

// Kind and place in it, and how often the place was used.
Script_Id :: struct {
	kind, slot, generation: u32,
}

Message :: struct {
	name:   string, // only valid during the call; compare it
	from:   wd.Id,
	number: f64,
	place:  [3]f64,
}

// What the engine calls. All of them may be missing.
Calls :: struct {
	start:   proc(self: rawptr, g: ^Game), // once, before anything else
	update:  proc(self: rawptr, g: ^Game), // in every picture: input, cameras, effects
	tick:    proc(self: rawptr, g: ^Game), // sixty times in a second whatever the picture does: movement and rules
	message: proc(self: rawptr, g: ^Game, m: Message),
	timer:   proc(self: rawptr, g: ^Game, what: int), // see after
	stop:    proc(self: rawptr, g: ^Game), // when it is removed
	reload:  proc(self: rawptr, g: ^Game), // after the code has changed
}

@(private)
BLOCK :: 256 // scripts of a kind lie together in blocks, which never move

@(private)
Slot :: struct {
	generation: u32,
	used:       bool,
	started:    bool,
	dying:      bool,
}

Kind :: struct {
	name:   string, // of the struct; owned
	type:   ^runtime.Type_Info, // in the newest library: each has its own tables, so a typeid would not do
	size:   int,
	calls:  Calls,
	known:  bool, // by the newest library; the others rest until they come back
	blocks: [dynamic]rawptr,
	slots:  [dynamic]Slot,
	free:   [dynamic]u32,
	count:  int,
}

@(private)
Timer :: struct {
	at:    f64,
	every: f64, // 0 for once
	to:    Script_Id,
	what:  int,
}

@(private)
Letter :: struct {
	to:      wd.Id, // NONE for everybody
	message: Message, // owns its name
}

Level :: enum {
	Info,
	Warning,
	Error,
}

Key :: enum {
	W, A, S, D, Q, E, R, F, C, X, Z, V,
	Up, Down, Left, Right,
	Space, Shift, Control, Enter, Tab,
	One, Two, Three, Four, Five,
	Mouse_Left, Mouse_Right, Mouse_Middle,
}

Input :: struct {
	down:     bit_set[Key; u64],
	pressed:  bit_set[Key; u64], // since the last picture, or in ticks since the last tick
	released: bit_set[Key; u64],
	mouse:    [2]f64, // how far it has moved since the last picture, in points
	wheel:    f64,
}

Camera :: struct {
	place: [3]f64, // in the world
	turn:  quaternion256, // looks along its -z
	taken: bool, // scripts say where it is; otherwise the player flies
}

// What the engine does for scripts beyond the world itself. All may be nil, as on a server.
Services :: struct {
	data:   rawptr,
	log:    proc(data: rawptr, level: Level, text: string),
	ground: proc(data: rawptr, place: [3]f64) -> (height: f64, ok: bool), // of a place above the ground
}

// Everything a script can reach.
Game :: struct {
	world:    wd.World,
	input:    Input,
	camera:   Camera,
	delta:    f64, // seconds since the last update or tick
	now:      f64, // seconds the game has run, in whole ticks
	services: Services,

	kinds:    [dynamic]Kind,
	on:       map[wd.Id][dynamic]Script_Id, // scripts of each thing
	fresh:    [dynamic]Script_Id, // not started yet
	timers:   [dynamic]Timer,
	letters:  [dynamic]Letter,
	doomed:   [dynamic]wd.Id, // things to remove once all scripts had their turn
	leaving:  [dynamic]Script_Id,
	waiting:  Input, // what was pressed since the last tick
	heap:     runtime.Allocator, // of the engine
}

// ---------------------------------------------------------------- for the library

// Handed to `scripts` in the library, which adds all kinds.
Registry :: struct {
	kinds: [dynamic]Kind,
	begin: proc(g: ^Game), // makes the world when a game begins; not called again when the code has changed
}

// The library refuses to work with an engine whose data looks different.
Shape_Of_Data :: struct {
	game, world, entity, kind: int,
	version:                   int,
}

SHAPE :: Shape_Of_Data{size_of(Game), size_of(wd.World), size_of(wd.Entity), size_of(Kind), 1}

add_kind :: proc(
	r: ^Registry, $T: typeid,
	start: proc(self: ^T, g: ^Game) = nil, update: proc(self: ^T, g: ^Game) = nil, tick: proc(self: ^T, g: ^Game) = nil,
	message: proc(self: ^T, g: ^Game, m: Message) = nil, timer: proc(self: ^T, g: ^Game, what: int) = nil,
	stop: proc(self: ^T, g: ^Game) = nil, reload: proc(self: ^T, g: ^Game) = nil,
) where offset_of(T, me) == 0 {
	append(&r.kinds, Kind {
		name = kind_name(T), type = type_info_of(T), size = size_of(T), known = true,
		calls = {
			start = auto_cast start, update = auto_cast update, tick = auto_cast tick, message = auto_cast message,
			timer = auto_cast timer, stop = auto_cast stop, reload = auto_cast reload,
		},
	})
}

@(private)
kind_name :: proc(t: typeid) -> string {
	info := type_info_of(t)
	named, ok := info.variant.(^runtime.Type_Info_Named)
	return ok ? named.name : ""
}

// ---------------------------------------------------------------- for scripts

// Puts a script on a thing. Its fields can be set through what comes back; `start` comes later in the same turn.
add :: proc(g: ^Game, entity: wd.Id, $T: typeid) -> ^T {
	return cast(^T)add_named(g, entity, kind_name(T))
}

// Nothing when there is no such kind or no such thing.
add_named :: proc(g: ^Game, entity: wd.Id, name: string) -> rawptr {
	if wd.get(&g.world, entity) == nil do return nil
	number := find_kind(g, name)
	if number < 0 || !g.kinds[number].known do return nil
	k := &g.kinds[number]
	slot: u32
	if len(k.free) > 0 do slot = pop(&k.free)
	else {
		slot = u32(len(k.slots))
		append(&k.slots, Slot{})
		if int(slot) / BLOCK >= len(k.blocks) do append(&k.blocks, new_block(g, k.size))
	}
	s := &k.slots[slot]
	s^ = {generation = s.generation + 1, used = true}
	k.count += 1
	at := place_of(k, int(slot))
	mem.zero(at, k.size)
	id := Script_Id{u32(number), slot, s.generation}
	me := cast(^Script)at
	me.entity, me.id = entity, id
	if entity not_in g.on {
		list: [dynamic]Script_Id
		list.allocator = g.heap
		g.on[entity] = list
	}
	append(&g.on[entity], id)
	append(&g.fresh, id)
	return at
}

// The first script of a kind on a thing, or nil.
get :: proc(g: ^Game, entity: wd.Id, $T: typeid) -> ^T {
	number := find_kind(g, kind_name(T))
	if number < 0 do return nil
	for id in g.on[entity] do if int(id.kind) == number do return cast(^T)find_script(g, id)
	return nil
}

find_script :: proc(g: ^Game, id: Script_Id) -> rawptr {
	if int(id.kind) >= len(g.kinds) do return nil
	k := &g.kinds[id.kind]
	if int(id.slot) >= len(k.slots) do return nil
	s := k.slots[id.slot]
	return s.used && s.generation == id.generation ? place_of(k, int(id.slot)) : nil
}

// All of a kind: for d in script.each(g, Door, &at) { }, with `at` an int that begins at 0.
each :: proc(g: ^Game, $T: typeid, at: ^int) -> (^T, bool) {
	number := find_kind(g, kind_name(T))
	if number < 0 do return nil, false
	k := &g.kinds[number]
	for at^ < len(k.slots) {
		slot := at^
		at^ += 1
		if k.slots[slot].used do return cast(^T)place_of(k, slot), true
	}
	return nil, false
}

// Goes once all scripts had their turn, so nobody loses the ground under their feet.
remove :: proc {
	remove_entity,
	remove_script,
}

remove_entity :: proc(g: ^Game, entity: wd.Id) {
	append(&g.doomed, entity)
}

remove_script :: proc(g: ^Game, id: Script_Id) {
	append(&g.leaving, id)
}

// Calls `timer` with a number of your own after so many seconds of the game; again and again with `every`. It is only data, so it goes on
// when the code has changed.
after :: proc(g: ^Game, self: ^Script, seconds: f64, what := 0) {
	append(&g.timers, Timer{at = g.now + seconds, to = self.id, what = what})
}

every :: proc(g: ^Game, self: ^Script, seconds: f64, what := 0) {
	step := max(seconds, wd.TICK)
	append(&g.timers, Timer{at = g.now + step, every = step, to = self.id, what = what})
}

forget_timers :: proc(g: ^Game, self: ^Script, what: int) {
	#reverse for t, i in g.timers do if t.to == self.id && t.what == what do ordered_remove(&g.timers, i)
}

// To all scripts of a thing, or of everything with NONE. It arrives in the next tick, in the order in which it was sent.
send :: proc(g: ^Game, to: wd.Id, name: string, from := wd.NONE, number := 0.0, place := [3]f64{}) {
	append(&g.letters, Letter{to, {strings.clone(name, g.heap), from, number, place}})
}

log :: proc(g: ^Game, text: string, level := Level.Info) {
	if g.services.log != nil do g.services.log(g.services.data, level, text)
}

// How high a place is above the ground.
above_ground :: proc(g: ^Game, place: [3]f64) -> (height: f64, ok: bool) {
	if g.services.ground == nil do return
	return g.services.ground(g.services.data, place)
}

// ---------------------------------------------------------------- running them

init :: proc(g: ^Game, origin: [3]f64 = {}, forward: [3]f64 = {0, 0, -1}) {
	g^ = {heap = context.allocator, camera = {turn = 1}}
	wd.init(&g.world, origin, forward)
	// The first append may come from the library, whose own allocator is not to be the one that is kept.
	g.kinds.allocator, g.fresh.allocator, g.timers.allocator = g.heap, g.heap, g.heap
	g.letters.allocator, g.doomed.allocator, g.leaving.allocator = g.heap, g.heap, g.heap
	g.on = make(map[wd.Id][dynamic]Script_Id, allocator = g.heap)
}

destroy :: proc(g: ^Game) {
	context.allocator = g.heap
	for &k in g.kinds {
		for b in k.blocks do mem.free(b, g.heap)
		delete(k.blocks)
		delete(k.slots)
		delete(k.free)
		delete(k.name)
	}
	delete(g.kinds)
	for _, list in g.on do delete(list)
	delete(g.on)
	for l in g.letters do delete(l.message.name)
	delete(g.letters)
	delete(g.fresh)
	delete(g.timers)
	delete(g.doomed)
	delete(g.leaving)
	wd.destroy(&g.world)
	g^ = {}
}

// Goes on by so many seconds: as many ticks as are due, then one update. Must not be called from a script.
advance :: proc(g: ^Game, seconds: f64, input: Input) {
	context.allocator = g.heap
	g.waiting.pressed += input.pressed
	g.waiting.released += input.released
	g.waiting.down = input.down
	g.waiting.mouse += input.mouse
	g.waiting.wheel += input.wheel
	due := wd.ticks_due(&g.world, seconds) // asked once: a loop asks for its end again in every round
	for _ in 0 ..< due {
		g.input = g.waiting
		g.waiting = {down = input.down}
		tick(g)
	}
	g.input, g.delta = input, seconds
	start_fresh(g)
	run(g, .Update)
	tidy(g)
}

@(private)
tick :: proc(g: ^Game) {
	wd.begin_tick(&g.world)
	g.delta = wd.TICK
	g.now = f64(g.world.tick) * wd.TICK
	start_fresh(g)

	// What scripts send while they read comes in the next tick, so two that answer each other never hang.
	for letters := len(g.letters); letters > 0; letters -= 1 {
		l := g.letters[0]
		ordered_remove(&g.letters, 0)
		if l.to != wd.NONE do deliver(g, l.to, l.message)
		else do for number in 0 ..< len(g.kinds) {
			if g.kinds[number].calls.message == nil do continue
			for slot := 0; slot < len(g.kinds[number].slots); slot += 1 {
				if k := &g.kinds[number]; k.slots[slot].used && k.slots[slot].started do k.calls.message(place_of(k, slot), g, l.message)
			}
		}
		delete(l.message.name, g.heap)
	}
	for i := 0; i < len(g.timers); {
		t := g.timers[i]
		if t.at > g.now + 1e-9 {
			i += 1
			continue
		}
		at := find_script(g, t.to)
		if t.every > 0 && at != nil {
			g.timers[i].at += t.every
			i += 1
		} else do ordered_remove(&g.timers, i)
		if at != nil do if call := g.kinds[t.to.kind].calls.timer; call != nil do call(at, g, t.what)
	}
	run(g, .Tick)
	tidy(g)
	wd.end_tick(&g.world)
}

@(private)
deliver :: proc(g: ^Game, to: wd.Id, m: Message) {
	for i := 0; i < len(g.on[to]); i += 1 {
		id := g.on[to][i]
		k := &g.kinds[id.kind]
		if k.calls.message != nil && k.slots[id.slot].started do k.calls.message(place_of(k, int(id.slot)), g, m)
	}
}

@(private)
Turn :: enum {
	Update,
	Tick,
}

@(private)
run :: proc(g: ^Game, turn: Turn) {
	// By number: a script may add others, which moves the lists but never the scripts.
	for number in 0 ..< len(g.kinds) {
		call := turn == .Tick ? g.kinds[number].calls.tick : g.kinds[number].calls.update
		if call == nil do continue
		for slot := 0; slot < len(g.kinds[number].slots); slot += 1 {
			k := &g.kinds[number]
			if !k.slots[slot].used || !k.slots[slot].started do continue
			at := place_of(k, slot)
			if !(cast(^Script)at).off do call(at, g)
		}
	}
}

@(private)
start_fresh :: proc(g: ^Game) {
	for i := 0; i < len(g.fresh); i += 1 {
		id := g.fresh[i]
		at := find_script(g, id)
		if at == nil || g.kinds[id.kind].slots[id.slot].started do continue
		g.kinds[id.kind].slots[id.slot].started = true
		if call := g.kinds[id.kind].calls.start; call != nil do call(at, g)
	}
	clear(&g.fresh)
}

@(private)
tidy :: proc(g: ^Game) {
	// `stop` may remove more.
	for len(g.leaving) > 0 || len(g.doomed) > 0 {
		if len(g.leaving) > 0 do take_away(g, pop_front(&g.leaving))
		else {
			id := pop_front(&g.doomed)
			bury(g, id)
			wd.remove(&g.world, id)
		}
	}
}

// The scripts of a thing and of all below it.
@(private)
bury :: proc(g: ^Game, id: wd.Id) {
	e := wd.get(&g.world, id)
	if e == nil do return
	for i := 0; ; i += 1 {
		e = wd.get(&g.world, id)
		if e == nil || i >= len(e.children) do break
		bury(g, e.children[i])
	}
	for len(g.on[id]) > 0 do take_away(g, g.on[id][len(g.on[id]) - 1])
	if list, there := g.on[id]; there {
		delete(list)
		delete_key(&g.on, id)
	}
}

@(private)
take_away :: proc(g: ^Game, id: Script_Id) {
	at := find_script(g, id)
	if at == nil || g.kinds[id.kind].slots[id.slot].dying do return
	g.kinds[id.kind].slots[id.slot].dying = true
	if call := g.kinds[id.kind].calls.stop; call != nil && g.kinds[id.kind].slots[id.slot].started do call(at, g)
	entity := (cast(^Script)at).entity
	if list, there := &g.on[entity]; there do for other, i in list do if other == id {
		ordered_remove(list, i)
		break
	}
	k := &g.kinds[id.kind]
	k.slots[id.slot].used = false
	k.count -= 1
	append(&k.free, id.slot)
}

// ---------------------------------------------------------------- memory

@(private)
new_block :: proc(g: ^Game, size: int) -> rawptr {
	p, _ := mem.alloc(size * BLOCK, 16, g.heap)
	return p
}

@(private)
place_of :: proc(k: ^Kind, slot: int) -> rawptr {
	return rawptr(uintptr(k.blocks[slot / BLOCK]) + uintptr(slot % BLOCK * k.size))
}

find_kind :: proc(g: ^Game, name: string) -> int {
	for k, i in g.kinds do if k.name == name do return i
	return -1
}

// Takes over the kinds of a library. What scripts remember goes along. The library before it has to stay loaded: texts and tables that
// scripts point to may lie in it. Returns how many fields had to be left behind.
adopt :: proc(g: ^Game, r: ^Registry) -> (lost: int) {
	context.allocator = g.heap
	again := len(g.kinds) > 0
	for &k in g.kinds do k.known = false
	for fresh in r.kinds {
		number := find_kind(g, fresh.name)
		if number < 0 {
			k := fresh
			k.name = strings.clone(fresh.name)
			k.blocks = make([dynamic]rawptr)
			k.slots = make([dynamic]Slot)
			k.free = make([dynamic]u32)
			append(&g.kinds, k)
			continue
		}
		k := &g.kinds[number]
		if k.type != fresh.type {
			blocks := make([dynamic]rawptr)
			for _ in k.blocks do append(&blocks, new_block(g, fresh.size))
			old := k^
			k.blocks, k.size, k.type = blocks, fresh.size, fresh.type
			moves: [dynamic][3]int // from, to, bytes
			defer delete(moves)
			if len(old.blocks) > 0 do lost += match_fields(old.type, fresh.type, &moves)
			for s, slot in k.slots do if s.used {
				from, to := place_of(&old, slot), place_of(k, slot)
				mem.zero(to, k.size)
				for m in moves do mem.copy(rawptr(uintptr(to) + uintptr(m[1])), rawptr(uintptr(from) + uintptr(m[0])), m[2])
			}
			for b in old.blocks do mem.free(b, g.heap)
			delete(old.blocks)
		}
		k.calls, k.known = fresh.calls, true
	}
	for &k in g.kinds do if !k.known do k.calls = {}
	if again do for number in 0 ..< len(g.kinds) {
		call := g.kinds[number].calls.reload
		if call == nil do continue
		for slot := 0; slot < len(g.kinds[number].slots); slot += 1 {
			if k := &g.kinds[number]; k.slots[slot].used && k.slots[slot].started do call(place_of(k, slot), g)
		}
	}
	return
}

@(private)
match_fields :: proc(old, new: ^runtime.Type_Info, moves: ^[dynamic][3]int) -> (lost: int) {
	a := runtime.type_info_base(old).variant.(^runtime.Type_Info_Struct)
	b := runtime.type_info_base(new).variant.(^runtime.Type_Info_Struct)
	next: for i in 0 ..< a.field_count {
		for j in 0 ..< b.field_count do if a.names[i] == b.names[j] && same_type(a.types[i], b.types[j]) {
			append(moves, [3]int{int(a.offsets[i]), int(b.offsets[j]), a.types[i].size})
			continue next
		}
		lost += 1
	}
	return
}

// Whether bytes of one mean the same as bytes of the other, down to the last field.
@(private)
same_type :: proc(a, b: ^runtime.Type_Info) -> bool {
	if a == nil || b == nil do return a == b
	if a.size != b.size || a.align != b.align do return false
	#partial switch x in a.variant {
	case ^runtime.Type_Info_Named:
		y := b.variant.(^runtime.Type_Info_Named) or_return
		return x.name == y.name && same_type(x.base, y.base)
	case ^runtime.Type_Info_Struct:
		y := b.variant.(^runtime.Type_Info_Struct) or_return
		if x.field_count != y.field_count do return false
		for i in 0 ..< x.field_count do if x.names[i] != y.names[i] || x.offsets[i] != y.offsets[i] || !same_type(x.types[i], y.types[i]) do return false
		return true
	case ^runtime.Type_Info_Enum:
		// Its values are only names for numbers; those must not have changed their meaning.
		y := b.variant.(^runtime.Type_Info_Enum) or_return
		if len(x.names) > len(y.names) do return false
		for name, i in x.names do if name != y.names[i] || x.values[i] != y.values[i] do return false
		return true
	case ^runtime.Type_Info_Array:
		y := b.variant.(^runtime.Type_Info_Array) or_return
		return x.count == y.count && same_type(x.elem, y.elem)
	case ^runtime.Type_Info_Dynamic_Array:
		y := b.variant.(^runtime.Type_Info_Dynamic_Array) or_return
		return same_type(x.elem, y.elem)
	case ^runtime.Type_Info_Slice:
		y := b.variant.(^runtime.Type_Info_Slice) or_return
		return same_type(x.elem, y.elem)
	case ^runtime.Type_Info_Pointer:
		// What it points to may point back, so only the name is asked.
		y := b.variant.(^runtime.Type_Info_Pointer) or_return
		return x.elem != nil && y.elem != nil && x.elem.id == y.elem.id && x.elem.size == y.elem.size
	case ^runtime.Type_Info_Map:
		y := b.variant.(^runtime.Type_Info_Map) or_return
		return same_type(x.key, y.key) && same_type(x.value, y.value)
	}
	return a.id == b.id
}
