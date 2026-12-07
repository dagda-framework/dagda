#+test
#+build !js
package dagda

import "core:testing"

@(test)
test_fuzzy_score_matches_and_ranks :: proc(t: ^testing.T) {
	// Every word must match as a subsequence, in any order, ignoring case.
	_, ok := fuzzy_score("", "Anything")
	testing.expect(t, ok)
	_, ok = fuzzy_score("mu", "Move Up")
	testing.expect(t, ok)
	_, ok = fuzzy_score("up move", "Move Up")
	testing.expect(t, ok)
	_, ok = fuzzy_score("MOVE", "move up")
	testing.expect(t, ok)
	_, ok = fuzzy_score("mx", "Move Up")
	testing.expect(t, !ok)
	_, ok = fuzzy_score("up zz", "Move Up")
	testing.expect(t, !ok, "every word must match")
	_, ok = fuzzy_score("ésu", "Résumé")
	testing.expect(t, ok, "non-ASCII")

	// Word starts beat letters inside words; a prefix beats both.
	starts, _ := fuzzy_score("mu", "Move Up")
	inside, _ := fuzzy_score("mu", "Summary")
	testing.expectf(t, starts > inside, "word starts %d > inside %d", starts, inside)
	prefix, _ := fuzzy_score("sa", "Save")
	later, _ := fuzzy_score("sa", "Save As")
	mid, _ := fuzzy_score("sa", "Close All Saved")
	testing.expect(t, prefix >= later && later > mid)
	// Consecutive letters beat scattered ones.
	run, _ := fuzzy_score("slide", "Go to Slide")
	scattered, _ := fuzzy_score("slide", "Select Line Indent Delete Entry")
	testing.expectf(t, run > scattered, "run %d > scattered %d", run, scattered)
	// camelCase and dotted names start words too.
	camel, _ := fuzzy_score("mu", "outline.moveUp")
	flat, _ := fuzzy_score("mu", "outline.moveup")
	testing.expect(t, camel > flat)
}
