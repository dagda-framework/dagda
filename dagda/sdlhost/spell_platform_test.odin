package sdlhost

import "core:log"
import "core:os"
import "core:slice"
import "core:testing"
import "dagda:dagda"

// #158 native-provider smoke: the platform checker itself (Enchant on Linux,
// NSSpellChecker on macOS, the Windows Spell Checking API), not the bundled
// list. It needs an installed English dictionary, so it only runs when
// DAGDA_SPELL_NATIVE_SMOKE is set; "require" makes a missing provider a
// failure (CI). DAGDA_SPELL_NATIVE_SMOKE_LEARN=1 also exercises Add to
// Dictionary, which writes to the person's real word list: CI runners only.
// Run under ODIN_TEST_FAIL_ON_BAD_MEMORY so open/destroy must not leak; on
// Windows the test also proves COM is balanced (see spell_com_balanced).
@(test)
test_spell_platform_provider_smoke :: proc(t: ^testing.T) {
	mode := os.get_env("DAGDA_SPELL_NATIVE_SMOKE", context.allocator)
	defer delete(mode)
	if len(mode) == 0 {
		return
	}
	learn_env := os.get_env("DAGDA_SPELL_NATIVE_SMOKE_LEARN", context.allocator)
	defer delete(learn_env)
	// Twice: a second open after a full destroy must work the same way.
	for round in 0 ..< 2 {
		c, ok := spell_platform_open("en-US")
		if !ok {
			testing.expectf(t, mode != "require", "no platform spell checker for en-US (round %d)", round)
			log.infof("spell smoke: no platform provider for en-US")
			return
		}
		log.infof("spell smoke: provider %q", c.name)
		testing.expect(t, c.check(c.ctx, "hello"), "hello marked misspelled")
		testing.expect(t, c.check(c.ctx, "world"), "world marked misspelled")
		testing.expect(t, !c.check(c.ctx, "recieve"), "recieve accepted")
		sugg := c.suggest(c.ctx, "recieve", 5, context.allocator)
		log.infof("spell smoke: recieve -> %v", sugg)
		testing.expectf(t, slice.contains(sugg, "receive"), "receive not suggested for recieve: %v", sugg)
		dagda.spell_suggestions_destroy(sugg, context.allocator)
		if learn_env == "1" && round == 0 {
			word := "dagdaspellsmoke"
			testing.expect(t, !c.check(c.ctx, word))
			testing.expect(t, c.learn(c.ctx, word), "learn failed")
			testing.expect(t, c.check(c.ctx, word), "learned word still misspelled")
		}
		c.destroy(c.ctx)
		testing.expect(t, spell_com_balanced(), "COM initialisation not balanced after destroy")
	}
}
