# Menu mnemonics, Alt-tap focus and KeyTips

Dagda's `sdlhost` supports keyboard mnemonics on menu bars and menu items,
Alt-tap menu bar focus (or `Ctrl+F2` on macOS), and a KeyTip hint layer for
app toolbar controls and `Named_Action`s (issue #245, `examples/keytips`).

## Menu mnemonics

Mark a menu or menu item's access key inline with `&` in its label:

```odin
file_items := [?]sdlhost.Menu_Item{
	{info = {id = 100, role = "file.new"}, text = "&New", enabled = true},
	{info = {id = 101, role = "file.save_as"}, text = "Save &As", enabled = true},
}
edit_items := [?]sdlhost.Menu_Item{
	{info = {id = 200, role = "edit.cut_paste"}, text = "Cut && &Paste", enabled = true},
}
menus := [?]sdlhost.Menu{
	{text = "&File", items = file_items[:]},
	{text = "&Edit", items = edit_items[:]},
}
```

- `&&` escapes a literal `&` (`"Cut && &Paste"` displays as `"Cut & Paste"` with
  access key `p`).
- Long and multi-byte UTF-8 labels are unescaped without truncation.
- To specify or override an access key without `&` in the label (while keeping
  `Menu` and `Menu_Item` struct shapes unchanged), pass `App.menu_access_keys`:

```odin
access_keys := [?]sdlhost.Menu_Access_Key{
	{target = .Menu, menu_index = 1, key = 'd'},
	{target = .Item, item_id = 200, key = 't'},
}
```

### Underlines

Mnemonic underlines are drawn:
- While menu-bar focus / KeyTip mode is active (`Alt` tap on Linux/Windows,
  `Ctrl+F2` on macOS).
- Inside menus opened via keyboard (`Alt+<letter>`, `Alt` tap, `F10`, `Ctrl+F2`).
- Always when the platform setting requests it (Windows `SPI_GETKEYBOARDCUES`),
  or when `DAGDA_ALWAYS_SHOW_ACCESS_KEYS=1` is set in the environment.

## Platform behaviour

- **Linux and Windows:**
  - `Alt+<letter>` opens the matching top-level menu. With a menu open, typing
    an enabled item's mnemonic chooses it (opens a submenu if it is one, or
    cycles highlight if multiple enabled items share the same letter).
  - Pressing and releasing `Alt` alone enters menu-bar focus + KeyTip mode:
    `Left`/`Right` move between menus, `Down`/`Enter`/`Space` open the focused
    menu, and `Escape`, `Backspace` (at root), or another `Alt` tap leaves.
  - Any chord that includes `Alt` (such as `Alt+F`, `Alt+Left`, or a mouse
    click while `Alt` is held) disarms `Alt`-tap so releasing `Alt` does not
    show hints.
- **macOS:**
  - `Option` (`Alt`) keeps its platform typing and navigation behaviour and
    never opens menus or triggers hints.
  - `Ctrl+F2` toggles menu-bar focus and KeyTip mode.

## KeyTip hints for app controls

Declare short alphanumeric sequences (1 to `KEYTIP_MAX_KEYS` characters,
case-insensitive) on `App.key_tips`:

```odin
key_tips := [?]sdlhost.Key_Tip{
	{id = ID_BTN_BOLD, keys = "HB"},
	{id = ID_BTN_ITALIC, keys = "HI"},
	{action = "format.underline", keys = "BF2"},
}
```

- When `action` is empty, completing the sequence activates `id` through
  `App.handle` / `App.action_controls`.
- When `action` is non-empty, completing the sequence invokes that
  `Named_Action` through `App.on_action`. Its badge anchors to `id` if present
  in the frame, or to the first visible `App.action_controls` element bound to
  that action.
- Typing a sequence prefix (such as `H`) narrows the visible badges to matching
  suffixes (`B`, `I`). `Escape` or `Backspace` removes the last typed key.
- Disabled buttons and disabled `Named_Action`s are skipped and cannot be
  invoked.

### Levels: a tip that opens more tips

A ribbon needs tips in levels: `Alt` shows a letter on each tab, typing one
opens that tab, and the commands on it then show their own tips. A tip can
only be typed while its element is in the frame, so the commands of a tab
that is not shown cannot be reached by one flat sequence. `Key_Tip.level` and
`Key_Tip.opens` do this (issue #322, `examples/keytip-levels`):

```odin
LEVEL_HOME :: 1
LEVEL_INSERT :: 2
LEVEL_SHAPES :: 3

key_tips := [?]sdlhost.Key_Tip{
	{id = ID_TAB_HOME, keys = "H", opens = LEVEL_HOME},
	{id = ID_TAB_INSERT, keys = "N", opens = LEVEL_INSERT},
	{id = ID_BOLD, keys = "B", level = LEVEL_HOME},
	{id = ID_PICTURE, keys = "P", level = LEVEL_INSERT},
	// A group collapsed to one button: its tip opens the group's list.
	{id = ID_SHAPES, keys = "SH", level = LEVEL_INSERT, opens = LEVEL_SHAPES},
	{id = ID_SHAPE_RECT, keys = "R", level = LEVEL_SHAPES},
}
```

- `level` is the level a tip belongs to. KeyTip mode starts at level 0 and
  shows and matches only the current level's tips. Level numbers other than 0
  are the app's own; they only have to match between `opens` and `level`.
- `opens` is the level to show after the tip runs. Completing a tip whose
  `opens` is not 0 runs its target, rebuilds, and stays in KeyTip mode at
  that level with nothing typed. The new level's tips are resolved against
  the rebuilt frame, so the tab's commands are on screen by then. No second
  `Alt` is needed.
- A tip with `opens` left at 0 runs its target and leaves KeyTip mode, at
  any level. Both fields default to 0, so a table that sets neither behaves
  as it always did.
- `Escape` or `Backspace` first removes typed keys. With none typed it
  returns to the level that opened the current one, and at level 0 it
  leaves. The host remembers up to `KEYTIP_MAX_LEVELS` (8) opened levels. A
  tip that opens a level already on the way back returns to it, so tips that
  move between sibling levels do not pile up.
- A click, losing window focus, or another `Alt` tap leaves KeyTip mode at
  once from any level.
- Menu-bar mnemonics and menu-bar focus (`Left`, `Right`, `Down`, `Enter`)
  belong to level 0 only.
- Stepping back runs no tip's target. If a tip opened something the app
  draws (a collapsed group's list), the app closes it when it hears the
  level change, below.

### Telling the app when the level changes

`App.on_key_tip_level` (issue #325) is called on the host thread each time
the shown level changes, with the level left, the level shown now and why:

```odin
app_key_tip_level :: proc(user_data: rawptr, ev: sdlhost.Key_Tip_Level_Event) -> bool {
	s := (^App_State)(user_data)
	if ev.from != LEVEL_SHAPES || !s.shapes_open {
		return false
	}
	s.shapes_open = false // the Shapes list belongs to its level
	return true           // rebuild
}

app := sdlhost.App{
	// ...
	key_tips         = s.key_tips[:],
	on_key_tip_level = app_key_tip_level,
}
```

- `from` and `to` are levels; `KEY_TIP_LEVEL_NONE` (-1) is KeyTip mode
  off, in `from` when it starts and in `to` when it ends.
- `reason` is `.Entered` (`Alt`, `Ctrl+F2` on macOS, or `hint-type
  --open`), `.Opened` (a tip with `opens`), `.Stepped_Back` (`Escape` or
  `Backspace` with nothing typed, or `hint-type --step back`) or `.Left`
  (a tip without `opens`, `Escape` at level 0, another `Alt` tap, a click,
  losing window focus, the command palette, a field, dialog or popup
  taking the keyboard, or `hint-type --step cancel`).
- Typing or removing a key of a tip is not a level change.
- It runs once per change, in order, after the key, click or driver command
  that made it has been handled. For a tip with `opens`, the tip's target
  runs and the frame is rebuilt first, so the new level's tips are already
  resolved. Return true to rebuild.
- `current_action_origin()` is `.Driver` for changes made by `hint-type`,
  `.Local` otherwise.
- `sdlhost.key_tip_level()` reports the shown level from a builder, handler
  or callback, or `KEY_TIP_LEVEL_NONE`. A builder can use it to draw
  something only while a level is shown.
- An app that leaves it nil behaves exactly as before.

`examples/keytip-levels` closes its Shapes list this way when `Escape`
steps back from the list's level, and when a click or another `Alt` leaves
KeyTip mode from it.

## Input precedence

Hints never take over:
- Focused editable text fields (`h.text_edit.focused`)
- Active IME composition
- Open file dialogs
- Open control popups (dropdown lists and colour pickers)

## Driver discovery and activation

- `inspect` and `tree` report clean unescaped display labels (never marker `&`)
  and include `"access_key":"<k>"` on menu titles and items with explicit
  mnemonics.
- `{"op":"hints"}` (access `.Read`; `dagda-client <sock> hints`) lists the
  currently visible menu mnemonics, open menu item mnemonics, and matching
  KeyTip badges (`active`, `prefix`, `level`, `menu_bar_focus`, `menu_open`,
  `hints`). Only the current level's tips are listed, and a tip that opens a
  level carries `"opens":N`.
- `{"op":"hint-type", ...}` (access `.Mutate`;
  `dagda-client <sock> hint-type [--open] [--step back|cancel] [keys]`) opens
  hints (returning `Hints_Blocked` when blocked by editable focus, IME, dialog,
  or popup), steps back or cancels, and types a hint sequence. Its reply
  reports `level`. `--step back` is `Escape`: a typed key, then a level, then
  out. Both steps reach `App.on_key_tip_level`; when it asks for a rebuild,
  the op rebuilds before it replies, so the next command sees the frame the
  app left (the Shapes list closed).
- One `hint-type` call can cross levels: `hint-type --open NP` opens the
  Insert tab and runs Picture. The keys of each level are checked against the
  frame that level lands on, before any of them is typed. If a later level
  refuses its keys, the earlier levels have already run, hints stay at the
  level reached, and the error's `detail` names it
  (`after "N", at level 2: no hint matches "B"`). A sequence whose first
  level is refused changes nothing.
