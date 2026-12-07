package main

import "dagda:dagda"
import "dagda:dagda/spelldict"

main :: proc() {
	object := dagda.Object_Info{id = 1, role = "title"}
	target := dagda.Action_Target{id = object.id, base_revision = 0}
	assert(dagda.check_target(target, object, 0) == .None)

	// Core spelling (#158) on wasm32: segmentation, a plain list, the
	// bundled gzip list, suggestions and the frame lookup.
	ranges: [dynamic]dagda.Spell_Range
	defer delete(ranges)
	assert(dagda.spell_words("Teh draft", &ranges) && len(ranges) == 2)
	plain: dagda.Word_List
	assert(dagda.word_list_init(&plain, transmute([]u8)string("the\nreceive\n")))
	defer dagda.word_list_destroy(&plain)
	assert(dagda.word_list_check(&plain, "The") && !dagda.word_list_check(&plain, "teh"))
	bundled: dagda.Word_List
	assert(dagda.word_list_init(&bundled, spelldict.EN_US))
	defer dagda.word_list_destroy(&bundled)
	s := dagda.word_list_suggest(&bundled, "recieve", 3)
	defer dagda.spell_suggestions_destroy(s)
	assert(len(s) > 0 && s[0] == "receive")
	_, found := dagda.spelling_of({}, 1)
	assert(!found)
}
