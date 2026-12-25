package sdlhost

import "base:runtime"

// Host-owned temporary storage.
//
// The host decides how long `context.temp_allocator` memory lives, so an app
// that runs for hours does not grow. There are two lifetimes:
//
// - Generation memory. Everything allocated from the temp allocator while a
//   window rebuilds (the app's view or canvas builder, and the host's
//   resolve passes) comes from one of two arenas owned by that window. Each
//   rebuild switches to the other arena and frees what it held, so the data
//   of a rebuild stays valid through every paint-only frame that follows it,
//   through the next rebuild (which may still read the frame it replaces),
//   and until the rebuild after that. Destroying the window frees both,
//   after its frame.
// - Pass memory. Everything else the loop allocates from the temp allocator
//   (event handling, callbacks outside a rebuild, driver commands, timers,
//   painting and present) comes from one arena per loop, freed at the end of
//   each pass of the loop.
//
// A view that formats its labels with `fmt.tprintf` is therefore valid until
// the next rebuild, as the docs promise. Text that has to outlive that, such
// as a string an event handler stores in the app's model, needs storage the
// app owns.
//
// Build with `-define:DAGDA_TEMP_CHECK=true` to fill freed temp memory with
// 0xDB bytes instead of reusing it at once, so a read after its lifetime
// shows up as garbage text in tests rather than passing by luck.
TEMP_CHECK :: #config(DAGDA_TEMP_CHECK, false)

TEMP_GENERATION_BLOCK :: 64 * 1024
TEMP_PASS_BLOCK :: 64 * 1024

// One growing arena. In check mode the memory of the last reset stays
// allocated, filled with 0xDB, until the reset after it.
Temp_Arena :: struct {
	arena:    runtime.Arena,
	poisoned: runtime.Arena,
}

@(private = "package")
temp_arena_allocator :: proc(a: ^Temp_Arena, block: uint) -> runtime.Allocator {
	if a.arena.backing_allocator.procedure == nil {
		a.arena.backing_allocator = runtime.heap_allocator()
		a.arena.minimum_block_size = block
	}
	return runtime.arena_allocator(&a.arena)
}

@(private = "package")
temp_arena_reset :: proc(a: ^Temp_Arena) {
	when TEMP_CHECK {
		runtime.arena_destroy(&a.poisoned)
		for b := a.arena.curr_block; b != nil; b = b.prev {
			runtime.memset(b.base, 0xDB, int(b.used))
		}
		a.poisoned = a.arena
		backing, block := a.arena.backing_allocator, a.arena.minimum_block_size
		a.arena = {}
		a.arena.backing_allocator = backing
		a.arena.minimum_block_size = block
	} else {
		runtime.arena_free_all(&a.arena)
	}
}

@(private = "package")
temp_arena_destroy :: proc(a: ^Temp_Arena) {
	runtime.arena_destroy(&a.arena)
	runtime.arena_destroy(&a.poisoned)
}

// Bytes the arena holds from the heap (not counting check-mode poison).
@(private = "package")
temp_arena_capacity :: proc(a: ^Temp_Arena) -> uint {
	return a.arena.total_capacity
}

Temp_Generations :: struct {
	arenas:  [2]Temp_Arena,
	current: int,
	started: bool,
	count:   u64, // generations begun, for tests
}

// temp_generation_begin switches to the other arena, frees the generation it
// held (the one before the frame being replaced) and returns its allocator.
@(private = "package")
temp_generation_begin :: proc(g: ^Temp_Generations) -> runtime.Allocator {
	if g.started {
		g.current = 1 - g.current
	}
	g.started = true
	g.count += 1
	temp_arena_reset(&g.arenas[g.current])
	return temp_arena_allocator(&g.arenas[g.current], TEMP_GENERATION_BLOCK)
}

@(private = "package")
temp_generations_destroy :: proc(g: ^Temp_Generations) {
	temp_arena_destroy(&g.arenas[0])
	temp_arena_destroy(&g.arenas[1])
	g^ = {}
}

// temp_generations_capacity is the bytes both arenas hold from the heap.
@(private = "package")
temp_generations_capacity :: proc(g: ^Temp_Generations) -> uint {
	return temp_arena_capacity(&g.arenas[0]) + temp_arena_capacity(&g.arenas[1])
}

Temp_Pass :: struct {
	arena:  Temp_Arena,
	resets: u64,
}

@(private = "package")
temp_pass_allocator :: proc(p: ^Temp_Pass) -> runtime.Allocator {
	return temp_arena_allocator(&p.arena, TEMP_PASS_BLOCK)
}

// temp_pass_end frees everything the pass allocated.
@(private = "package")
temp_pass_end :: proc(p: ^Temp_Pass) {
	temp_arena_reset(&p.arena)
	p.resets += 1
}

@(private = "package")
temp_pass_destroy :: proc(p: ^Temp_Pass) {
	temp_arena_destroy(&p.arena)
	p^ = {}
}
