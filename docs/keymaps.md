# Named actions and keymaps

An app names what it can do (`outline.move_up`, `app.show_keymap`), and data
decides which keys run each action. The host supplies the following, all
using the same names:

- **key bindings** that follow focus: Up moves an outline while a slide is
  focused, and the caret while a text field is focused;
- **sequences** such as Ctrl+K Ctrl+S;
- a **user keymap file**, reloaded while the app runs;
- **menu rows and tooltips** that show the binding active right now;
- **driver ops**, so tests and agents can list and perform actions by name.

`examples/keymap` shows all of it: an outline and a notes field, an Outline
menu, a Next button and a user keymap file.

## Declaring actions

```odin
app.actions = {
	{name = "outline.move_up", label = "Move Up"},
	{name = "outline.move_down", label = "Move Down"},
	{name = "app.show_keymap", label = "Keyboard Shortcuts"},
}
app.contexts = {{id = OUTLINE_ID, name = "outline"}, {id = NOTES_ID, name = "editor"}}
app.controls = {
	{id = MENU_UP_ID, action = "outline.move_up"},
	{id = NEXT_BUTTON_ID, action = "outline.move_down"},
}
sdlhost.run({
	...,
	actions          = app.actions[:],
	on_action        = on_action,
	key_contexts     = app.contexts[:],
	action_controls  = app.controls[:],
	keymap           = APP_KEYMAP,         // the app's default bindings (JSON)
	user_keymap_path = user_keymap,        // optional; "" for none
	on_keymap_status = on_keymap_status,   // optional
})
```

`on_action` receives a `sdlhost.Action_Invocation`:

| field | meaning |
| --- | --- |
| `name`, `arg` | the action, and the binding's or control's `arg` |
| `source` | `.Key` (a binding), `.Control` (a mapped menu item or element), `.Name` (driver `perform`), `.Palette` (the [command palette or shortcut sheet](command-palette.md)) |
| `origin` | `.Local` or `.Driver`, as for `App.handle` |
| `control` | the menu item or element, when `source == .Control` |
| `repeat` | a key-repeat event |

Return true when the app changed, as from `App.handle`. The tables are
borrowed for the whole run, like the other `App` tables.

A `Named_Action` with `disabled = true` still consumes its keys but does not
run. Driver `perform` refuses it with `Action_Disabled`.

A mapped control (`App.action_controls`) performs its action instead of
calling `App.handle` when it is activated by click, Enter or Space, menu
choice or a driver `invoke`. The control's menu row, or its tooltip when the
tooltip has no `command`, shows the action's binding.

Keys, controls, menu items, driver `perform` and the `actions` listing all
use the same rule to decide whether an action can run:

- An **app action** can run when it is declared in `App.actions` and
  `App.on_action` is set. If it is declared `disabled`, it is known but does
  not run.
- A **standard action** (`dagda.save` …) can run while a `Menu_Shortcut`
  item claims it. It is disabled while that item is disabled. Performing it
  chooses that item. If the item is itself mapped to an app action, that
  action runs, and `control` names the item. Otherwise `App.handle` gets the
  item, with the caller's origin. An item mapped to its own standard action
  is just that item, so there is no recursion.
- **Anything else is unknown.** A control mapped to an unknown or disabled
  action does nothing. It does not fall back to `App.handle`. Driver
  `perform` refuses it, and `actions` does not list an unknown action.

## Keymap files

The app's `keymap` string and the user file have the same format:

```json
{"bindings": [
  {"keys": "up", "action": "outline.move_up", "context": "outline"},
  {"keys": "primary-k primary-s", "action": "app.show_keymap"},
  {"keys": "ctrl-1", "action": "slide.go", "arg": "1"},
  {"keys": "alt-up", "action": "outline.move_up", "context": "outline", "platform": ["linux", "windows"]},
  {"keys": "up", "action": null, "context": "outline"}
]}
```

- **keys:** up to four keystrokes separated by spaces. A keystroke has
  modifiers and a key joined by `-` or `+`.
  - Modifiers are `ctrl`, `alt` (or `option`), `shift`, `cmd` (or `super`,
    `win`) and `primary`. `primary` is Cmd on macOS and Ctrl elsewhere.
  - Keys are `a`–`z`, `0`–`9`, `f1`–`f24`, `up`, `down`, `left`, `right`,
    `home`, `end`, `pageup`, `pagedown`, `enter`, `escape`, `space`, `tab`,
    `backspace`, `delete`, `insert`, `minus`, `equal`, `comma`, `period`,
    `slash`, `semicolon`, `quote`, `bracketleft`, `bracketright`,
    `backslash` and `backquote`.
  - Keypad Enter is `enter`.
- **action:** an action name, or `null` to **unbind** these keys in this
  context, which removes a binding from a lower layer. It is required.
- **context:** optional. It is a name from `App.key_contexts`. A binding with
  no context applies everywhere.
- **arg:** optional. It is passed to `on_action`.
- **platform:** optional. Give `linux`, `macos` or `windows`, or a list of
  them. The binding is ignored on other platforms.

Unknown fields and keys are errors. An error names the index of the binding
that caused it.

## Which binding runs

There are three **layers**:

1. **standard**: the `dagda.*` actions below;
2. **app**: `App.keymap`;
3. **user**: the user file.

For the same keys in the same context, the higher layer wins. Within one
layer, the later binding wins.

**Contexts follow focus.** The host reads the #179 focused path innermost
first: the focused element, then each scope around it. Each ID that
`App.key_contexts` names is a context. The innermost context with a binding
for the keys wins, and bindings without a context come last. In the example,
a focused slide's path is *slide → outline scope*, so `"context":
"outline"` matches. A focused notes field's path is just the field, so
`"context": "editor"` matches. Drivers can read the path with
`{"op":"focus"}`. See `docs/focus-scopes.md`.

**Routing order** for a key press:

1. An open menu, popup or dropdown.
2. Standard actions (`dagda.save` …), at the place the built-in shortcuts
   always resolved: before the text field, never while an IME composes,
   never on key repeat.
3. The focused text field's editing keys, including arrows, Home/End,
   Backspace and Escape. A field keeps these, so `"up"` in the outline never
   fires inside the notes field. A field inside the open modal passes on
   unmodified Escape, and Return in a single-line field, to steps 5 and 6,
   as a focused button there does (#519).
4. Tab, toolbar arrows (#179), undo/redo/paste, and Enter/Space on a focused
   button.
5. **App and user bindings.** Holding a single-key binding repeats it; a
   sequence never repeats.
6. `App.on_key`.

**Scoped Tab, Ctrl+Enter (#251), and field-scoped Escape / Enter / Shift+Enter / Up / Down / PageUp / PageDown (#289, #437)**
sit between steps 2 and 3:

- **Tab, Shift+Tab, and Ctrl+Enter (#251):** a binding for `tab`, `shift-tab`,
  or `ctrl-enter` that is active in the current focus context is performed
  before focus traversal and before the focused field's text handling. That is
  the opt-in — declare the binding (with a context, to scope it) and the chord
  is claimed only where that context is active; everywhere else Tab still
  traverses (or indents, in a field listed in `App.tab_text_targets`) and
  Ctrl+Enter keeps its text meaning.
- **Field-scoped Escape, Enter, Shift+Enter, Up, Down, PageUp, and PageDown (#289, #437):**
  while a text field is focused, an app can claim unmodified `escape`, `enter`,
  `shift-enter`, `up`, `down`, `pageup`, or `pagedown` through an explicit
  `key_contexts` binding (an unscoped global binding never hijacks a focused
  field, modified strokes such as `shift-up` keep text selection, and a focused
  `.Button` still activates on Enter):
  - `escape` reaches the app only when nothing else needs it — open menus and
    submenus, dropdowns, colour pickers, spelling menus, command palette and
    shortcut sheet, tooltips, KeyTips, inspector, pointer cancel, active IME
    composition, and active text drags all keep priority and cancel as before.
  - `enter`, `shift-enter`, `up`, `down`, `pageup`, and `pagedown` reach the
    app in single-line fields (for example stepping Find matches or navigating
    a Combobox option list while keeping text focus). In a multiline field,
    `enter`, `shift-enter`, `up`, and `down` continue paragraph insertion and
    vertical caret movement unless the matched binding's context is attached
    directly to that multiline field itself.
  - An unbound field keeps its existing behaviour.

An open menu or popup and an active IME composition still win, and a pending
key sequence is never stolen. Inside an action, `sdlhost.request_text_focus(id)`
moves editing focus to another live editable field on the following rebuild
(direct transfer, caret at the end of its text), for example the next
placeholder; an active modal traps the request to targets inside it, and the
request is applied after modal reconciliation on that rebuild, so it wins over
a closing modal's opener restoration. `sdlhost.blur_text_focus()` (#289) ends
editing focus on the following rebuild without removing the field from
`App.editable_text_targets` (for example Escape-to-leave text editing in a
canvas slide editor), stopping native text input and saving the field's caret
for `saved_text_focus` / `restore_text_focus`. See `examples/field-keys`.

An IME composition owns the keyboard. No binding runs while one is active.

## Sequences

The first key of a sequence starts it. While it is pending, the next key
either continues it or ends it, and is never typed into a field. A pending
sequence ends unrun when any of these happens:

- `KEYMAP_SEQUENCE_TIMEOUT_MS` (1 s) passes with no next key;
- a key that continues nothing is pressed;
- focus moves;
- an IME composition starts;
- a menu opens;
- the window loses focus.

A modifier press alone keeps it pending.

If the keys so far are also a complete binding, it is a **fallback**. For
example, an editor binds Ctrl+K to *kill line* and Ctrl+K Ctrl+C to
*comment*. The fallback runs at the timeout, or when the next key continues
nothing; that key is then handled normally. The fallback runs only if focus
is unchanged, no composition started and no menu opened since the sequence
began. Otherwise nothing runs.

## Live reload

The host checks `user_keymap_path` every `KEYMAP_POLL_MS` (250 ms) and reloads
when the file's contents change. Every load is staged: the host parses
a new map and builds a new index first, and replaces the old ones only if
both succeed.

| file | result |
| --- | --- |
| valid | the new user bindings apply at once |
| invalid JSON or a bad binding | reported; the last good user bindings stay |
| exists but cannot be read (permissions, I/O) | reported; the last good user bindings stay; retried at the next poll |
| does not exist (never created, or deleted) | an empty user layer: app and standard bindings apply |

`on_keymap_status` hears each outcome as a `Keymap_Status{layer, path, ok,
error}`. `App.keymap` is parsed once, at the first frame, and is reported
the same way.

## Menus and tooltips

A menu row mapped to an action shows that action's binding **for the current
focus**. In the example, Outline > Move Up shows `Up` while a slide is
focused. After a user file rebinds it, the row shows `Alt+Up` (`Option+Up`
on macOS). While the notes field is focused it shows nothing, because no
outline binding is active there.

Labels use the platform's names (`Ctrl+K Ctrl+S`, `Cmd+K Cmd+S`). A
sequence shows every key.

The same active binding is rendered on context-menu rows mapped in
`App.action_controls` (#252), including bindings whose action takes an
argument, and it follows user keymap changes. The hint is display only:
opening a context menu does not claim or register the shortcut again,
and context menus still take no standard `Menu_Shortcut` shortcuts.

## Standard actions

`Menu_Shortcut` entries keep working unchanged. Their shortcuts are now
standard-layer bindings of these actions:

| action | keys |
| --- | --- |
| `dagda.print` | primary-p |
| `dagda.save` | primary-s |
| `dagda.find` | primary-f |
| `dagda.new` | primary-n |
| `dagda.open` | primary-o |
| `dagda.save_as` | primary-shift-s |
| `dagda.bold` | primary-b |
| `dagda.italic` | primary-i |
| `dagda.underline` | primary-u |
| `dagda.show_palette` | primary-shift-p |
| `dagda.show_keymap` | primary-slash |

`dagda.show_palette` and `dagda.show_keymap` open the [command palette and
shortcut sheet](command-palette.md). They are known while
`App.command_palette.enabled` is set; otherwise their keys pass through.

Any other standard action is active only while a menu item claims it through
`Menu_Shortcut`. Running it activates that item exactly as the shortcut did
before; if two items claim the same shortcut, neither runs. A user or app
keymap can rebind a standard action or unbind it with `null`. Undo and redo
stay with the text field and the app.

## Driver ops

```sh
dagda-client SOCKET raw '{"op":"actions"}'
dagda-client SOCKET raw '{"op":"perform","action":"outline.move_down"}'
dagda-client SOCKET raw '{"op":"perform","action":"slide.go","arg":"3"}'
```

`actions` (Read) returns:

- `contexts`: the active contexts, innermost first;
- `pending`: the sequence typed so far;
- one entry per action, with:
  - `name`, `label`, `enabled`;
  - `keys`: the binding active now, as a label;
  - `bindings`: every binding, with `keys`, `context`, `layer` and `active`;
  - `controls`: each mapped item or element, with `shown`, the shortcut
    text its menu row or tooltip shows now;
  - `item`: for standard actions, the menu item that claims it.

`perform` (Mutate) calls `on_action` with `source = .Name` and `origin =
.Driver`. Standard actions activate their menu item. Its errors are
`Missing_Action`, `Unknown_Action`, `Action_Disabled` and `Invalid_Arg`.

Control-stdin and input scripts accept any keystroke in keymap syntax, such
as `key primary+k` or `key alt+up+repeat`.
