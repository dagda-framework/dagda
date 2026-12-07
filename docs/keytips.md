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
  suffixes (`B`, `I`). `Escape` or `Backspace` steps back one level.
- Disabled buttons and disabled `Named_Action`s are skipped and cannot be
  invoked.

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
  KeyTip badges (`active`, `prefix`, `menu_bar_focus`, `menu_open`, `hints`).
- `{"op":"hint-type", ...}` (access `.Mutate`;
  `dagda-client <sock> hint-type [--open] [--step back|cancel] [keys]`) opens
  hints (returning `Hints_Blocked` when blocked by editable focus, IME, dialog,
  or popup), steps back or cancels, and types a hint sequence.
