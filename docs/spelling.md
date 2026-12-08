# Spell checking in editable fields

Dagda can check the spelling of editable fields (#158). It is off unless an
app lists the fields to check. Misspelled words get a wavy red underline, and
the person corrects one from a menu of suggestions with the mouse or the
keyboard. `examples/spell-check` is the complete example.

## Turning it on

```odin
import "dagda:dagda/spelldict"

spelled := [?]dagda.Object_Id{TITLE_ID, BODY_ID}
words := [?]string{"Dagda"}

sdlhost.run({
	// ...
	text_edit             = {enabled = true, on_commit = commit},
	editable_text_targets = editable[:],
	text_version_of       = version_of, // recommended: see "Edits from elsewhere"
	spell_check           = {
		targets     = spelled[:],            // fields to check (also editable targets)
		language    = spelldict.EN_US_LANGUAGE, // BCP 47; "en-US" when empty
		fallback    = spelldict.EN_US,       // the bundled word list
		words       = words[:],              // the app's own words, always accepted
		on_add_word = add_word,              // optional: Add to Dictionary was chosen
	},
}, opts)
```

`App.spell_check` fields:

| Field | Meaning |
| --- | --- |
| `targets` | The fields to check. Each must also be in `editable_text_targets`. Empty: spell checking is off. |
| `language` | A BCP 47 tag such as `en-US`. The platform checker is asked for this language. |
| `provider` | `.Auto` (default): the platform checker when it has the language, else the fallback. `.Platform`: only the platform checker. `.Bundled`: only the fallback, the same on every machine. |
| `fallback` | A word list for the bundled checker: `spelldict.EN_US`, or your own list in the same format. Without one, a machine with no platform checker marks nothing. |
| `words` | Words always accepted, compared without case: product names, jargon. |
| `max_suggestions` | Menu suggestions: 5 when zero, at most 8. |
| `on_add_word` | Called after Add to Dictionary, with the field and the word. `sdlhost.current_action_origin()` says whether a person or the driver chose it. |

The environment variable `DAGDA_SPELL_PROVIDER=auto|platform|bundled`
overrides `provider` at run time. The tests use `bundled` so their results
do not depend on the machine.

## What the person sees and does

- A misspelled word in a listed field gets a wavy underline in the
  field's text, in single-line, multiline and styled fields.
- **Pointer:** a right-click on a misspelled word focuses the field, puts
  the caret in the word (a selection that contains the click is kept) and
  opens the spelling menu at the word.
- **Keyboard:** with the caret in a misspelled word, Shift+F10 or the Menu
  key opens the same menu.
- **Fields with their own context menu.** When the field also has a
  `sdlhost.Context_Menu`, the spelling rows and the field's menu are one
  menu, opened at the pointer or below the caret. The spelling rows come
  first, then a separator, then the field's own items with their submenus,
  checks, disabled rows and shortcuts. See
  [Editable fields](object-context-menus.md#editable-fields).
- In the menu, Up/Down, Home/End and Enter or Space choose a row, as does
  a click. Escape or Tab closes it without a change, as does a click
  outside it.
- The rows are up to five suggestions, or "No suggestions", then
  **Ignore** and **Add to Dictionary**.
  - **A suggestion** replaces the word. The capitals of the misspelled word
    carry over, so "Teh" becomes "The".
  - **Ignore** stops marking that word, in any capitalisation, until the app
    quits.
  - **Add to Dictionary** asks the platform checker to learn the word.
    That is the person's own word list, shared with other apps. The host
    also stops marking the word, then calls `on_add_word`.

Which words are checked:

- A word is letters, combining marks and digits. An apostrophe (`'` or
  `’`) followed by a letter belongs to the word, so "don't" is one word.
- Not checked:
  - single letters;
  - words with digits;
  - ALL CAPS, which are usually acronyms;
  - camelCase;
  - scripts other than Latin;
  - anything in a chunk that looks like an address: it contains `@` or
    `://`, or a `.` followed by a letter, such as `file.txt` or a URL.

## Edits, composition and edits from elsewhere

- **Typing.** Only committed text is checked. The word being typed is
  not underlined until the caret leaves it, for example after a space.
- **IME.** While a field composes, its underlines are hidden and the menu
  does not open. A menu already open cannot write anything.
- **Edits from elsewhere.** A menu belongs to the text it was opened on.
  Any change to the field closes it, whoever made the change, and the
  underlines follow the new text.
- **Revalidation.** A choice can still race an edit that the host has not
  seen yet: a collaborator, a worker, or a driver acting on an older frame.
  So before Ignore, Add or a replacement does anything, the host pulls the
  app's live state (a rebuild), whether the choice came from the pointer,
  the keyboard or the driver. It then checks that the field:
  - still exists, is focused and is not composing;
  - has the same text the menu was opened on, with the same word at the
    same place;
  - for a field with `App.text_version_of`, still has the same version.

  If any check fails, nothing happens: no edit, no undo step, no dictionary
  change, no callback. Give fields a version (`text_version_of`) when two
  edits can produce identical text: the version tells them apart where the
  text cannot.
- **Running out of memory.** Every copy a choice needs is made before
  anything else. If one fails, the choice does nothing.
- **Through the app.** A replacement is an ordinary edit. It reaches
  `App.on_text_before_commit` with source `.Spelling` and the word's byte
  range, then `text_edit.on_commit`, so the app's undo, validation and
  collaboration see it like typing.

## Providers by platform

| Platform | Platform checker | Notes |
| --- | --- | --- |
| Linux | Enchant 2 (`libenchant-2.so.2`, loaded at run time) with whatever backend has the language, usually Hunspell. | Needs a dictionary package, for example `hunspell-en-us` on Debian/Ubuntu or `hunspell-en_us` on Arch. Enchant is optional: without it, or without the language, `.Auto` uses the fallback. libenchant is loaded once per process and stays loaded: it registers GLib types that do not survive being unloaded. Inspect names the provider `enchant:<backend>`. |
| macOS | `NSSpellChecker` with the system's languages. | The language is found read-only in `availableLanguages`: an exact match first, ignoring case and `-`/`_`, else the bare language ("en" is how macOS lists US English). It is passed to every call, and the app-wide checker's own language is never changed. Add to Dictionary uses `learnWord:`, the person's macOS word list. Each host has its own spell document tag. Provider `macos`. |
| Windows 8 and later | The Spell Checking API (`ISpellCheckerFactory`), with the languages installed in Settings. | Add to Dictionary uses `ISpellChecker::Add`, the person's Windows word list. COM is initialised as apartment-threaded on the host thread; each successful `CoInitializeEx` is matched by one `CoUninitialize` when the checker is destroyed, or when opening it fails. Provider `windows`. |
| Any | The bundled checker (`fallback`). | Provider `bundled`. |

The provider in use is shown in `dagda-client PATH inspect` (below).

## The bundled en-US dictionary

- **Package and size.** `dagda/spelldict` embeds `en_US.words.gz`, about
  355 KB, which loads to about 110,000 words. Only apps that import
  `dagda:dagda/spelldict` contain it.
- **Source.** The official en_US Hunspell dictionary from SCOWL 2026.02.25,
  size 60, with American spelling. It is expanded through its affix rules
  and ordered from common to rare, and suggestion ranking uses that order.
- **Licence.** SCOWL's licence and the affix file's BSD notice are in
  `LICENSES/SCOWL-en_US.txt`. `docs/packaging.md` ships every file in
  `LICENSES/` with an app.
- **Checking.**
  - Exact match, or the lower-case form for a capitalised word: "Receive"
    is accepted, and "africa" is marked because only "Africa" is listed.
  - Typographic apostrophes are treated as ASCII ones.
- **Suggestions.**
  - Candidates are words within two edits: insert, delete, substitute or
    swap adjacent letters.
  - They are ranked by edit distance, then a typo bonus for a swap or a
    doubled letter, then the same first letter, then how common the word
    is.
  - On a typical machine, loading takes about 50 ms and a suggestion
    query 3–5 ms in an optimised build. Loading happens once per host, on
    first use.
- **Regenerating.** `python3 tools/spell/make_en_us.py` downloads the two
  pinned inputs, checks their sha256 and rebuilds the file byte for byte. It
  needs Hunspell's `unmunch`. CI does not run it.
- **Your own list.** For another language or a custom list, pass any word
  list as `fallback`: UTF-8, one word per line, most common first, plain or
  gzip.

## Driver and tests

- `inspect` adds a `spelling` object to each checked field:

  ```json
  "spelling":{"provider":"bundled","misspelled":[{"start":0,"end":7,"word":"Recieve"}]}
  ```

  `start` and `end` are byte offsets into the field's committed text.
  Fields that are not checked have no `spelling` key. In Odin it is
  `dagda.spelling_of(frame, id)`.
- **Menu rows.** While the menu is open, alone or at the top of a field's
  context menu, its rows are elements with roles `spelling.suggestion`,
  `spelling.none`, `spelling.ignore` and `spelling.add`. Invoking one (`invoke <id> activate`) does the same thing
  as clicking it, with the same revalidation. The row IDs last only as long
  as that menu, so find them again by role.
- **control-stdin.** `key shift+f10` and `key menu` open the menu;
  `right-click X Y` opens it at a point.
- **Tests.**
  - `examples/spell-check/tests/e2e_spell_check.py` exercises everything
    with real input: the underline in pixels, pointer, keyboard, Ignore,
    Add, the typing hold, IME, a remote edit with a stale menu, and the
    driver.
  - `examples/spell-check/tests/native_smoke.py` runs the example on the
    platform checker.
  - `examples/field-menu/tests/e2e_field_menu.py` exercises the menu merged
    with a field's own context menu.
  - `tests/spell-native-smoke` exercises the platform provider directly,
    on the main thread as the host does (AppKit expects it; the Odin test
    runner's worker threads would not do). It fails unless the provider
    opens for en-US under this platform's name and checks and suggests
    correctly, twice over. It also checks that there are no leaks, that COM
    is balanced on Windows, and that on macOS the app-wide checker's
    language survives. Run it with `./scripts/odin.sh run
    tests/spell-native-smoke -collection:dagda=.`. Add `-- --learn` to also
    exercise Add to Dictionary, which writes to the real personal word
    list: on Linux, point `ENCHANT_CONFIG_DIR` at a fresh temporary
    directory so that list is a throwaway.

## Limits

- One language per app. Words in other scripts are skipped, not checked.
- The underline style and colour are fixed.
- Ignore lasts only until the app quits. To keep a word, use Add to
  Dictionary, or save it from `on_add_word` and list it in `words` the
  next time.
- There is no grammar checking, autocorrect or check-as-you-type
  replacement.
- Text in a field that is not focused is checked, but the menu needs the
  field focused. A right-click or a key focuses it.
