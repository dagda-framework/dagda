// spell-native-smoke drives the platform spell checker (#158) the way the
// host does: on the process's main thread. That matters on macOS, where
// AppKit and NSSpellChecker belong to the main thread (the Odin test runner
// runs tests on worker threads). It fails unless the platform provider
// opens for en-US and answers correctly:
//
//	open, under this platform's provider name (enchant:*, macos, windows)
//	check: hello and world correct, recieve misspelled
//	suggest: receive among the suggestions for recieve
//	learn (with --learn): a new word is correct at once on the same checker,
//	                      and reaches the platform's own dictionary: a
//	                      fresh checker in round 1 accepts it (polled for up
//	                      to 5 s, pumping messages, since Windows applies Add
//	                      asynchronously). Writes the person's real word
//	                      list, so CI only (on Linux, with a fresh
//	                      ENCHANT_CONFIG_DIR)
//	destroy, then all of it again: a second open after a full destroy
//	no leaks (tracking allocator); Windows: COM balanced after destroy;
//	macOS: the app-wide checker's language, set by "another user", survives
//
// Usage: odin run tests/spell-native-smoke -collection:dagda=. -- [--learn]
package main

import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

failures := 0

// A new word for every run: a self-hosted runner keeps the platform
// dictionary, so a fixed word is already known after the first run.
learn_word_buf: [18]u8
LEARN_WORD: string

expect :: proc(ok: bool, format: string, args: ..any) {
	if !ok {
		failures += 1
		fmt.eprint("FAIL: ")
		fmt.eprintfln(format, ..args)
	}
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	learn := slice.contains(os.args[1:], "--learn")
	copy(learn_word_buf[:], "dagdasmoke")
	for i in 10 ..< len(learn_word_buf) {
		learn_word_buf[i] = 'a' + u8(rand.int_max(26))
	}
	LEARN_WORD = string(learn_word_buf[:])
	FAMILY :: "macos" when ODIN_OS == .Darwin else "windows" when ODIN_OS == .Windows else "enchant"
	probe_ok := language_probe_begin()
	expect(probe_ok, "could not set up the shared-language probe")

	for round in 0 ..< 2 {
		c, ok := sdlhost.spell_platform_open("en-US")
		if !ok {
			expect(false, "no platform spell checker for en-US (round %d)", round)
			break
		}
		fmt.printfln("round %d: provider %q", round, c.name)
		expect(c.name == FAMILY || strings.has_prefix(c.name, FAMILY + ":"), "provider %q is not this platform's (%s)", c.name, FAMILY)
		expect(c.check(c.ctx, "hello") && c.check(c.ctx, "world"), "a correct word was marked")
		expect(!c.check(c.ctx, "recieve"), "recieve was accepted")
		sugg := c.suggest(c.ctx, "recieve", 5, context.allocator)
		fmt.printfln("round %d: recieve -> %v", round, sugg)
		expect(slice.contains(sugg, "receive"), "receive not suggested for recieve: %v", sugg)
		dagda.spell_suggestions_destroy(sugg)
		if learn && round == 0 {
			expect(!c.check(c.ctx, LEARN_WORD), "%s was already known", LEARN_WORD)
			expect(c.learn(c.ctx, LEARN_WORD), "learn failed")
			expect(c.check(c.ctx, LEARN_WORD), "the learned word is still misspelled on the same checker")
		}
		if learn && round == 1 {
			// A fresh checker has no memory of round 0: only the platform's
			// dictionary can accept the word now.
			start := time.tick_now()
			native := false
			for time.tick_since(start) < 5 * time.Second {
				pump_messages()
				if native = c.check(c.ctx, LEARN_WORD); native {
					break
				}
				time.sleep(50 * time.Millisecond)
			}
			fmt.printfln("round 1: learned word in the platform dictionary: %v after %v", native, time.tick_since(start))
			expect(native, "the word learned in round 0 never reached the platform dictionary")
		}
		if probe_ok {
			expect(language_probe_unchanged(), "opening the provider changed the shared checker's language")
		}
		c.destroy(c.ctx)
		expect(com_balanced(), "COM initialisation not balanced after destroy")
		if probe_ok {
			expect(language_probe_unchanged(), "destroying the provider changed the shared checker's language")
		}
	}
	language_probe_end()

	for _, leak in track.allocation_map {
		expect(false, "leaked %d bytes at %v", leak.size, leak.location)
	}
	for bad in track.bad_free_array {
		expect(false, "bad free at %v", bad.location)
	}
	if failures > 0 {
		fmt.eprintfln("spell native smoke: %d failure(s)", failures)
		os.exit(1)
	}
	fmt.println("spell native smoke: ok")
}
