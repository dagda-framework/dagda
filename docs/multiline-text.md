# Editable multiline text

Editable single-line and multiline fields automatically show the system text cursor. It stays visible throughout a selection drag. The SDL host rechecks the last pointer position when the frame or menus change. The control command `window-info` reports the resolved `cursor` on headless backends as well.

A single-line field refuses line breaks. A field listed in
`sdlhost.App.multiline_text_targets` accepts hard line breaks
instead, while everything else about editing stays the same:
the host owns the caret, selection and IME composition, and the
app owns the committed text, its revision and its undo history.

This guide uses [examples/multiline-text](../examples/multiline-text/)
as its source. Its window holds an editable body (ID 1) and an
editable title (ID 2). Both IDs are editable; only the body is
multiline, so the title keeps refusing Enter and multi-line
pastes.

## Caret and editing colors

The insertion caret takes the field’s text color and spans one logical pixel (two output pixels at 2×). A keypress, selection change or IME input makes it immediately visible. It stays solid after ten seconds of inactivity and disappears when the window loses keyboard focus. Blinking repaints the window without calling the app’s canvas builder or changing the driver frame.

Dagda uses the Windows caret blink time, the macOS insertion-point blink preferences, or the GNOME desktop cursor settings when available. The fallback is 530 ms per phase. Set `DAGDA_CARET_BLINK=0` before launch for a steady caret.

Set any of the following on `sdlhost.App.editing_colors` when configuring the window. Each field accepts an SDL color. Omitted colors follow the field palette.

```odin
app.editing_colors.text               = sdl.Color{240, 244, 250, 255}
app.editing_colors.background         = sdl.Color{34, 41, 56, 255}
app.editing_colors.caret              = sdl.Color{255, 255, 255, 255}
app.editing_colors.selection          = sdl.Color{50, 87, 145, 255}
app.editing_colors.preedit_background = sdl.Color{60, 71, 102, 255}
app.editing_colors.focus_border       = sdl.Color{110, 174, 250, 255}
app.editing_colors.border             = sdl.Color{56, 65, 84, 255} // unfocused border; alpha 0 hides it
```

### Per-field colors

Supply `App.field_editing_colors` to change the foreground, background, or
unfocused border of individual editable labels. For example, a slide editor
can keep a two-entry array in its app state and refresh it in the canvas builder:

```odin
// In the app state:
field_colors: [2]sdlhost.Field_Editing_Colors,

// In the host-thread builder, using the current slide design:
state.field_colors = {
    {id = TITLE_ID, text = state.title_color, background = state.slide_background},
    {id = BODY_ID,  text = state.body_color,  background = state.slide_background},
}

// When constructing sdlhost.App:
field_editing_colors = state.field_colors[:],
```

`run` borrows the array at its original address and length until it returns.
When the design changes, request a rebuild and update the entries in the
host-thread builder. The next paint uses the new colors for focused and
unfocused fields. A palette-only rebuild preserves bounds, insertion point,
selection direction and IME composition, and makes no text edit.

Each entry accepts `Maybe(sdl.Color)` for `text`, `background`, and `border`
(the unfocused outline). An omitted component inherits `editing_colors`, then
`App.palette` (`label_border` for the unfocused border), and then the host
default. Setting `border` (or `App.palette.label_border`) with alpha `0` skips
drawing the unfocused outline completely; translucent borders composite over
what is already drawn. To remove an override, clear its components or assign
`{}` to the entry. Empty entries are skipped. For duplicate IDs the first
nonempty entry wins, including for ID zero. Explicit inline span colors still
override the field foreground.

Omitted editing accents follow the field colors. The host uses contrasting
ink for the caret, selected glyphs, and IME marks when needed. Explicit
window-wide caret, selection, focus border and preedit background colors
still take precedence. An editable field with no override keeps the
window's original appearance. Read-only labels use `App.label_styles`.

## Wiring

```odin
package main

import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

BODY_ID :: dagda.Object_Id(1)
TITLE_ID :: dagda.Object_Id(2)

Field :: struct {
	text: string,
	rev:  dagda.Revision,
	undo: [dynamic]string,
}

Note_App :: struct {
	body:         Field,
	title:        Field,
	editable_ids: [2]dagda.Object_Id,
	body_ids:     [1]dagda.Object_Id,
	elements:     [2]dagda.Canvas_Element,
}

replace :: proc(f: ^Field, new_text: string) -> bool {
	cloned, clone_err := strings.clone(new_text)
	if clone_err != nil || (len(new_text) > 0 && len(cloned) != len(new_text)) {
		delete(cloned)
		return false
	}
	prev_len := len(f.undo)
	if _, push_err := append(&f.undo, f.text); push_err != nil || len(f.undo) != prev_len + 1 {
		delete(cloned)
		return false
	}
	f.text = cloned
	f.rev += 1
	return true
}

note_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	n := (^Note_App)(user_data)
	f := id == BODY_ID ? &n.body : &n.title
	acceptable := id == BODY_ID ? (utf8.valid_string(new_text) && !strings.contains_rune(new_text, '\r')) : dagda.valid_single_line(new_text)
	if !acceptable || new_text == f.text {
		return false
	}
	return replace(f, new_text)
}

note_undo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	n := (^Note_App)(user_data)
	f := id == BODY_ID ? &n.body : &n.title
	if len(f.undo) == 0 {
		return false
	}
	delete(f.text)
	f.text = pop(&f.undo)
	f.rev += 1
	return true
}

note_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	n := (^Note_App)(user_data)
	n.elements = {
		{info = {id = BODY_ID, role = "note.body"}, kind = .Label, text = n.body.text, bounds = {x = 80, y = 40, width = 800, height = 280}},
		{info = {id = TITLE_ID, role = "note.title"}, kind = .Label, text = n.title.text, bounds = {x = 80, y = 350, width = 800, height = 64}},
	}
	return {size = {width = 960, height = 540}, elements = n.elements[:]}
}

main :: proc() {
	state := Note_App{
		body         = {text = strings.clone("")},
		title        = {text = strings.clone("Title")},
		editable_ids = {BODY_ID, TITLE_ID},
		body_ids     = {BODY_ID},
	}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	app := sdlhost.App{
		title                  = "Dagda — Note",
		width                  = 960,
		height                 = 540,
		user_data              = &state,
		canvas                 = note_canvas,
		text_edit              = {enabled = true, on_commit = note_commit, on_undo = note_undo},
		editable_text_targets  = state.editable_ids[:],
		multiline_text_targets = state.body_ids[:],
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
```

Two lists, two jobs:

- `editable_text_targets` names every field the person can
  edit — here both document IDs, `{BODY_ID, TITLE_ID}`.
- `multiline_text_targets` names the subset that may contain
  hard line breaks — here only `{BODY_ID}`. Listing an ID here
  alone does not make it editable; it must also be editable.

Both slices come from arrays stored in the app state itself
(`state.editable_ids`, `state.body_ids`). That storage is the
stable backing the host borrows: `sdlhost.run` copies each
slice descriptor (base address and length) at startup and
reads the backing array until it returns, so keep those arrays
at a stable address for the whole run and only refresh their
entries from the host-thread builder. Reassigning a local
variable to a new slice after startup changes nothing.

## Word movement and word deletion

A focused field, single-line or multiline, moves and deletes by words:

| Action | Linux and Windows | macOS |
| --- | --- | --- |
| Previous word start / next word end | Ctrl+Left / Ctrl+Right | Option+Left / Option+Right |
| Extend the selection by words | add Shift | add Shift |
| Delete back to the previous word start | Ctrl+Backspace | Option+Backspace |
| Delete forward to the next word end | Ctrl+Delete | Option+Delete |
| Start / end of the text | Ctrl+Home / Ctrl+End | Command+Home / End, Command+Up / Down |
| Start of this paragraph, or of the previous one when already there | Ctrl+Up | Option+Up |
| Start of the next paragraph (end of text in the last one) | Ctrl+Down | Option+Down |
| Extend the selection by paragraphs | add Shift | add Shift |

- **Words:** Unicode word boundaries (UAX #29) on grapheme boundaries.
  Whitespace and punctuation between words are skipped, so in
  `Quarterly review — café notes` with the caret at the end, word Left stops
  at the start of `notes`. A hard line break separates words; a soft wrap
  does not. Han and Kana have no dictionary segmentation: each ideograph is a
  word.
- **Bidirectional text:** word movement follows the same convention as plain
  Left and Right. By default it is visual: word Left goes to the next word
  edge to the left as painted, so on `Hello مرحبا بالعالم world` it visits the
  Arabic words right to left. With `App.text_caret_movement = .Logical` it
  goes to the previous word start in text order. Word deletion is always
  logical.
- **Paragraphs (#270):** a paragraph is the text between hard line breaks
  (`\n`). Soft wraps don't count, so Ctrl+Up from the third visual line of a
  wrapped paragraph goes to the paragraph's start, not the line's. A
  single-line field is one paragraph: Ctrl+Up goes to its start and Ctrl+Down
  to its end. Motion is in logical order in every field, plain or styled,
  including bidirectional text. With Shift the anchor stays put, so with the
  caret mid-paragraph Ctrl+Shift+Up selects from the caret back to the
  paragraph start. `App.on_text_selection` reports the directional selection.
- **One edit:** a word deletion is one proposal and one `on_commit`, so one
  undo restores it. Its `Text_Edit_Proposal.source` is `.Backspace` or
  `.Delete`, with `range_start`/`range_end` covering the word. With a
  selection, both delete the selection.
- **Precedence:** an open menu and an active IME composition see these keys
  first, as with every editing key. The focused field consumes the chords, so
  `App.on_key` doesn't receive them; Ctrl+Alt (AltGr) and other modifier
  combinations are not word chords.

`examples/word-editing` is the fixture. Its acceptance test injects the
chords as `word+left`, `word+shift+right`, `word+backspace` (Ctrl, or Option on
macOS) and `ctrl+end` or `cmd+end`:

```sh
SDL_VIDEODRIVER=dummy python3 examples/word-editing/tests/e2e_word_editing.py
```

`examples/paragraph-nav` is the paragraph fixture: a soft-wrapped plain
field, a styled field, a single-line field and a bidi field. Its acceptance
test sends the platform chords (`ctrl+shift+up`, or `alt+shift+up` on macOS)
and the portable `paragraph+up` / `paragraph+shift+down` names, which mean
Ctrl, or Option on macOS. It sends them over `--control-stdin` and from a
separate client through the driver `input` op, and checks that a composition
blocks them:

```sh
SDL_VIDEODRIVER=dummy python3 examples/paragraph-nav/tests/e2e_paragraph_nav.py
SDL_VIDEODRIVER=offscreen python3 examples/paragraph-nav/tests/e2e_paragraph_nav.py
```

## Routing Undo and Redo

For a focused field, wire `App.text_edit.on_undo` and `App.on_text_redo`.
Each receives the app's user data and the focused field ID. Outside a text
field, the shortcuts call `App.on_undo` and `App.on_redo` with user data.
Return true when the operation changed the model to request a rebuild.
A focused field retains the shortcut when its handler is absent or declines.
Open menus and active IME composition take precedence.

Undo uses Command+Z on macOS and Ctrl+Z on Linux and Windows. Redo adds
Shift to that shortcut. Windows also accepts Ctrl+Y. Apps can call the same
history operations from their menu handlers. In a collaborative editor the
app supplies the writer identity and decides which transaction is eligible.

## What `on_commit` must do

The host never hands the app a keystroke. When an action
would change the committed text, it builds the **full
proposed replacement** for the field's text — the selection
and any preedit already folded in — and calls
`on_commit(user_data, id, new_text)` with that proposed
change to the committed text. Caret moves, selection changes
and preedit updates alone produce no document edit and no
`on_commit` call; they only shape the next proposal.

Before returning `true`, the app must:

1. Validate the whole proposal under its own rules (the
   example accepts a body only as valid UTF-8 with LF-only
   line breaks and at most a configured line count; the title
   must satisfy `dagda.valid_single_line`).
2. Clone the bytes it will keep, and check the clone really
   holds them: the example's `replace` compares the cloned
   length with the requested length whenever the proposal is
   non-empty, because an allocator can report success with
   empty storage. The proposal borrows host storage; do not
   retain the slice itself.
3. Append the field's previous text to its undo history and
   verify the history actually grew by one entry before
   publishing anything.

Only then install the clone, advance the revision, and
return `true`. In this app's policy, one accepted edit is
one revision and one undo entry, however many lines it
touched; other apps may version differently, but this guide
and its example follow that rule throughout. Because both
fallible steps are checked before the swap, a failed clone or
history append returns `false` with text, revision and undo
depth exactly as they were.

Returning `false` refuses the edit. The committed text,
revision and undo history stay exactly as they were, and the
host preserves the person's caret, selection and any active
composition so they can keep typing or retry.

## Enter, then X: the `ab|cd` walkthrough

Start with the body holding `abcd` and the caret between `b`
and `c` — written `ab|cd`. Pressing Enter does not send the
app an "Enter event". The host proposes the whole replacement
`ab\ncd`, which one accepted commit stores as one revision
and one undo entry, leaving the caret at the start of the new
second line. Typing `X` next proposes `ab\nXcd` — again one
full replacement, one revision, one undo entry. Even when
Enter and `X` arrive queued in the same input batch, the app
sees those two complete proposals in order, never fragments.

## Hard breaks, paste, and refusals

- **Hard line breaks.** Enter inserts a real LF (`\n`) into
  the document. Nothing about wrapping is stored: lines are
  separated only by the LFs the edits put there, and the
  multiline field keeps refusing a raw CR in a proposal.
- **Paste.** The host normalizes clipboard CRLF and lone CR
  to LF before proposing, so pasting `one\r\ntwo\rthree`
  reaches the app as the single proposal `one\ntwo\nthree`.
  Under this app's policy, one accepted paste is one edit —
  one revision and one undo entry for the whole pasted text,
  not one per line.
- **Refusals.** If the app returns `false` — say the body
  already has the maximum line count a new break would
  exceed — the proposal is discarded whole: text, revision,
  undo depth, caret and selection all stay put. In the
  example's `--max-lines 2` scenario the body `ab\ncd` refuses
  `ab\nc\nd`, and the next `X` still lands where the caret
  was, committing `ab\ncXd`.

The title shows the contrast: not being in
`multiline_text_targets`, it refuses Enter and a two-line
paste outright, and typing continues on its one line.

## Driver edits

An agent's `replace_text` edit arrives through the app's
driver edit handler, not `on_commit`. For the order of the
revision and composition checks, read `note_edit` in
[examples/multiline-text/main.odin](../examples/multiline-text/main.odin):
it resolves the field, checks `base_revision` against the
field's current revision (`Stale_Revision`), stands aside
while that same field is composing (`Busy_Composing`), and
only then applies the same acceptance rule and one-step
replacement as a keyboard commit.

## Structured editing: opt-in Tab and pre-commit hook

Apps that implement list continuation, indentation, or other structured text policies can opt specific multiline fields into Tab/Shift+Tab editing and inspect or transform pending user edits before `on_commit`:

- **`App.tab_text_targets`**: lists multiline editable field IDs where `Tab` and `Shift+Tab` are consumed by the field instead of moving keyboard focus. Listing an ID here alone does not enable editing or multiline mode; single-line fields and unlisted fields keep default Tab/Shift+Tab focus traversal. Active IME composition retains precedence over `Tab` and `Shift+Tab`. Borrowed under the same slice-borrowing rules as `editable_text_targets` and `multiline_text_targets`.
- **`App.on_text_before_commit`**: called on the host thread before `on_commit` with a `sdlhost.Text_Edit_Proposal` containing `field_id`, `source` (`Typing`, `IME_Commit`, `Return`, `Tab`, `Shift_Tab`, `Paste`, `Cut`, `Backspace`, `Delete`), `current_text`, `range_start`, `range_end`, directional `anchor`/`caret`, `inserted_text`, `proposed_text`, and `proposed_caret`. Return a `sdlhost.Text_Edit_Decision`:
  - `.Accept` (zero value): commit the host's proposal as-is.
  - `.Refuse`: discard the edit without calling `on_commit`, leaving text, caret, selection, focus, and any active IME composition untouched.
  - `.Replace`: supply replacement `text` plus `caret` (and directional `anchor` when `has_selection = true`). The host validates UTF-8, line-break rules, and grapheme cluster boundaries and clones `text` immediately before calling `on_commit` once, so app-owned scratch storage need not outlive the callback. Invalid text or offsets are treated as `.Refuse`.

See [examples/bullet-text](../examples/bullet-text/) for a runnable bullet-list consumer that keeps all bullet policy in the app while verifying Enter continuation, empty-bullet removal, Tab/Shift+Tab indent/dedent, directional selection across rebuilds, paste vs. Return vs. IME distinction, and unchanged unopted fields on both `dummy` and `offscreen` SDL drivers:

```sh
./scripts/odin.sh test examples/bullet-text -collection:dagda=.
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/bullet-text/tests/e2e_bullet_text.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/bullet-text/tests/e2e_bullet_text.py
```


## Keeping text focus on chrome clicks

By default, a left mouse press on a non-editable element or empty space blurs the focused editable field and cancels any active IME preedit. To keep live text focus when the user clicks app chrome (such as a toolbar or status bar), set `sdlhost.App.keep_text_focus_on_press`:

```odin
app.keep_text_focus_on_press = proc(user_data: rawptr, hit: sdlhost.Hover_Event) -> bool {
	return hit.point.y >= BAR_TOP_Y
}
```

- Called on the host thread only when an editable field is focused and a left press enters the blur path (non-editable target or empty space). `hit` carries canvas coordinates (or logical window coordinates for flow layout), `has_target`, and `target_id`.
- Returning `true` suppresses only the blur: the press and release still route normally (so an enabled button activates once with `Action_Origin.Local`), while the focused field's caret, directional selection, and active IME preedit stay live without blurring and restoring.
- Returning `false` or leaving the callback `nil` preserves the default blur behavior.
- Pressing a different editable field follows existing field-switch and IME rules without calling the hook; open menu popups and captured pointer gestures retain precedence.

See [examples/chrome-focus](../examples/chrome-focus/) for a runnable example with two fields and a status-bar region containing empty space and an actionable button.

## Run the example (Linux acceptance run)

From a clean Linux checkout, with the pinned compiler
installed (`bash scripts/setup-odin.sh` if needed):

```sh
MULTILINE=1 python3 examples/multiline-text/tests/e2e_multiline_text.py
```

This is the Linux acceptance run for the example. It builds
the fixture and the driver client in a temporary directory
under SDL's dummy video driver and drives the real window
process through the scenarios above — hard breaks,
LF-normalized pastes, refusals, compositions and driver
edits — injecting the Control shortcuts the scenarios name
(`ctrl+a`, `ctrl+v`, `ctrl+z`, …). On a Darwin host those
same actions use the Command modifier instead; this script's
injected Control chords are its Linux form. A passing run
ends with all 25 scenarios marked `PASS`.


## Selection for formatting commands

A formatting toolbar needs the active field ID, anchor, and caret as soon as the user changes the selection, including when the document bytes stay the same. Anchor and caret refer to grapheme boundaries in committed UTF-8 text. Their order preserves the direction of the selection. A collapsed selection identifies the insertion point for subsequent typing. Losing the editing target clears the selection reported to the app. The IME's cursor inside temporary marked text is separate.

The acceptance case starts with `Sales grew 20%`. Drag backward from the end to the start of `grew`. The app should observe anchor 14 and caret 6 before any edit is committed. Activating a formatting control that preserves text focus should leave those endpoints intact. An unchanged rebuild should produce no additional selection notification. The same contract applies when the user changes the selection with the keyboard.

### API: `App.on_text_selection`

```odin
on_text_selection: proc(user_data: rawptr, selection: sdlhost.Text_Selection) -> bool

Text_Selection :: struct {
	active:        bool,           // false: no editable field has text focus; the rest is zero
	id:            dagda.Object_Id, // may be 0, a valid ID; test active
	anchor:        int,            // committed UTF-8 bytes, grapheme boundaries,
	caret:         int,            // caret < anchor is a backward selection
	composing:     bool,
	preedit_start: int,            // UTF-8 bytes into the preedit text itself,
	preedit_end:   int,            // zero unless composing
}
```

The observer is opt-in. When it is nil, nothing changes for existing apps.

- **When it runs.** The host calls it on the host thread after the event, driver poll, or rebuild that changed the value. That includes pointer drags, Shift+arrow and other keyboard moves, and clicks that only move the caret, none of which commit text.
- **Driver commands.** When several driver commands arrive in one socket write, the host runs the observer after each applied command, including any rebuild the observer asks for. The next command, such as an `inspect`, therefore already sees the new selection and the repainted toolbar.
- **No repeats.** It is never called twice in a row with the same value. An unchanged rebuild produces no call, and neither does a click on a control that keeps text focus through `keep_text_focus_on_press`.
- **Losing the field.** When the field loses text focus or leaves the frame, the host calls it once with `active = false`. Switching straight from one field to another produces one call, carrying the new field.
- **Repainting.** Return true to rebuild the frame, for example to repaint a toolbar. The host compares again after that rebuild, so an observer that repaints does not call itself again. If the app's own rebuilds keep moving the selection, the host stops after four rounds in one pass and reports what remains at the next one.
- **Preedit.** Anchor and caret never include an IME preedit. `composing` and the preedit offsets describe the IME's cursor or target clause inside its temporary marked text. A preedit update changes them; committing the text moves the caret.
- **Toolbar commands.** A command reads the same committed selection with `sdlhost.saved_text_focus()`, as the example's Bold button does.
- **Restoring focus.** `restore_text_focus` returns false inside the observer.
- **Shutdown.** The observer is not called at shutdown.

`examples/selection-observer` shows the toolbar pattern. Its acceptance test covers the backward drag (anchor 14, caret 6 on field 0), the Bold toolbar click, unchanged rebuilds, keyboard moves, preedit, blur, removal, and switching fields. Run it on both video drivers:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/selection-observer/tests/e2e_selection_observer.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/selection-observer/tests/e2e_selection_observer.py
```
