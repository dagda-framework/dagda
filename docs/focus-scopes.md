# Focus scopes, tab order and the focused path

By default Tab moves through buttons and editable fields in the order the
canvas declares them. Focus scopes let an app group controls:

- a **toolbar** that is one Tab stop, with arrow keys inside it;
- a **modal** dialog that keeps focus until it closes, then gives it back;
- a **group**, such as a list or a panel, that can be named and observed.

Apps can also give an explicit tab order and hear when focus enters or leaves
an element or a scope. Drivers, and key routing (#178), read the **focused
path**: the focused element and the scopes around it.

`examples/focus-scopes` shows all of it: a title field, a formatting toolbar,
and an Export button that opens a modal dialog. An app can also move keyboard
focus itself, for region shortcuts such as F6 ([Focus on
request](#focus-on-request)); `examples/region-focus` shows that. To set a
field's selection, or restore it after a find bar, see
[text-selection.md](text-selection.md).

## Declaring scopes

```odin
app.toolbar_ids = {BOLD_ID, ITALIC_ID, UNDERLINE_ID}
app.dialog_ids  = {HEADING_ID, NAME_ID, OK_ID, CANCEL_ID}
app.scopes = {
	{id = TOOLBAR_ID, role = "doc.toolbar", kind = .Toolbar, members = app.toolbar_ids[:]},
	{id = DIALOG_ID, role = "dialog.export", kind = .Modal, members = app.dialog_ids[:],
	 initial = NAME_ID, has_initial = true},
}
sdlhost.run({..., focus_scopes = app.scopes[:], on_focus_change = on_focus_change})
```

- **Members** are element IDs and child scope IDs. Listing a scope's ID
  nests it. A scope's ID may also be an element's ID, such as the dialog's
  panel; that element is then inside the scope.
- **One owner:** an element or a scope belongs to the first scope that lists
  it.
- **Live scopes:** a scope is live while it contains an element in the
  frame. So a modal is open exactly while its dialog's elements are drawn.
  The table is borrowed like the other `App` tables, so keep it in your app
  state.
- **Validation:** the host checks the table on every rebuild. A scope that
  contains itself, or nesting deeper than `dagda.FOCUS_SCOPE_DEPTH_MAX`
  (15), rejects the whole table for that frame. Navigation is then the
  default, `Frame.focus_scope_error` says why, and stderr and the driver's
  `focus` reply report it. A path is therefore never cut short.

## Keyboard behaviour

| Scope | Tab and Shift+Tab | Arrows |
| --- | --- | --- |
| none | each button and field, in tab order | unchanged (to `App.on_key`) |
| `Group` | each member is a stop | unchanged |
| `Toolbar` | one stop: the member last focused, else `initial`, else the first | Left/Right (`axis = .Horizontal`, the default), Up/Down (`.Vertical`) or both move inside and wrap; Home and End go to the ends |
| `Modal` | stays inside the dialog and wraps | as its members' scopes say |

- **Toolbar keys:** the toolbar's arrows apply when one of its buttons has
  focus. A field inside a toolbar keeps its own arrows. Toolbar arrow keys
  never reach `App.on_key`; keys off the toolbar's axis still do.
- **Modals inside toolbars:** a Modal is a boundary for toolbars. A modal
  listed in a toolbar is not folded into that toolbar's stop, and the
  toolbar's arrows don't move between the modal's controls. A toolbar
  *inside* the modal is still one stop with its own arrows.
- **Explicit order:** `App.tab_order: []dagda.Tab_Index` puts index > 0
  first, ascending, with ties in declaration order. Unlisted elements (index
  0) follow in declaration order. A negative index takes an element out of
  Tab order; it can still take focus from a click, a toolbar's arrows, a
  modal's `initial`, or a restore.
- **IME and menus:** an IME composition still owns its keys, and open menus
  and popups still come first.
- **Escape in a field:** a focused field keeps Escape (it cancels a
  composition), unless it is inside the open modal. There, with no
  composition or text drag in progress, Escape reaches `App.on_key` as it
  does from a focused button, and so does unmodified Return in a
  single-line field (#519). `controls.key` turns them into the dialog's
  cancel and default buttons' events.

## Modals

- **Opening:** when a modal becomes live, focus moves to its `initial`
  element, else its first Tab stop. What had focus is remembered as the
  dialog's opener; this can be a field and its selection.
- **While open:**
  - Tab cannot leave it.
  - A press on anything outside it is inert, on elements and on empty canvas
    alike: nothing activates, and a field or preedit in the dialog keeps
    focus.
  - A press on a passive element inside it (its panel, a label) also keeps
    the field.
  - Menus and driver `invoke` are not blocked.
- **Closing:** a modal closes when its elements leave the frame, or when it
  stops being a `Modal` while they stay, i.e. it becomes modeless. Focus
  returns to the opener if it still exists, and a field gets its selection
  back.
  - With nested modals, closing the inner one returns focus inside the outer
    one.
  - Closing both at once returns focus to the outer one's opener.
  - A `restore_text_focus` the app makes while closing takes precedence.
  - A `request_text_focus` (#251, moving editing focus to a chosen live
    field) is applied after modal reconciliation on that rebuild: it
    wins over this opener restoration, and while a modal is open it is
    refused for targets outside the modal.
  - `blur_text_focus` (#289, ending text editing focus on the current
    rebuild without removing the field from `App.editable_text_targets`)
    uses the same host-thread callback scope and drop-if-not-rebuilt
    lifetime, stops native text input, and saves the caret for
    `saved_text_focus` / `restore_text_focus`.

## Pointer focus

A press on a focusable element (`.Activate`) that belongs to any scope gives
it keyboard focus, and still activates it. A press on a button in no scope
activates it without taking focus, as before. A field that keeps text focus
through `keep_text_focus_on_press` keeps it.

## Focus on request

`sdlhost.request_focus(id)` (#284) gives keyboard focus to a focusable
element or to a focus scope, as a Tab move would. It is how an app implements
F6 / Shift+F6, which move between a window's regions (canvas, notes, a side
list, a rail) through the same focus model Tab uses:

```odin
REGIONS :: [4]dagda.Object_Id{CANVAS_ID, NOTES_ID, LIST_ID, RAIL_ID}

on_action :: proc(user_data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	// "region.next" is bound to F6, "region.prev" to Shift+F6 in App.keymap.
	step := inv.name == "region.next" ? 1 : -1
	r := region_of() // the region on sdlhost.current_focus_path(), or -1
	regions := REGIONS
	target := regions[(r + step + len(regions)) % len(regions)]
	return sdlhost.request_focus(target) // true: rebuild, which applies it
}
```

- **Targets.**
  - An **element** must be a Tab target: an enabled button (anything that
    advertises `.Activate`: toggles, list rows) or an editable field.
  - A **scope** focuses the element already focused inside it, if any; else
    the member it last had; else its `initial` member; else its first Tab
    stop (for a Toolbar, the member Tab would land on); else its first
    focusable member in declaration order. A Toolbar's memory is the one Tab
    uses. Every scope kind remembers its last member for `request_focus`;
    Tab into a Group still starts at its first stop.
- **Refusals.** It returns false, and nothing changes, when:
  - the ID is not in the frame (a hidden element, or a scope with no member
    in the frame);
  - the element is passive (a label, a shape) or host chrome;
  - the element is a disabled button;
  - the target is outside the open modal;
  - the scope has nothing that can take focus;
  - an IME composition is active;
  - a menu (bar, context or spelling), a control popup, the command palette,
    KeyTips or a file dialog is open. Those keep the keyboard; the request is
    refused rather than closing them;
  - it is called outside a host-thread callback.
- **When it applies.** Call it from `App.handle`, `App.on_action`,
  `App.on_key`, a menu command or a builder, like `request_text_focus`. The
  request is queued and applies at the end of the rebuild that follows the
  callback, after the same checks against the new frame. A callback that
  returns false (no rebuild) drops it. The last `request_focus` or
  `request_text_focus` of a callback wins.
- **From a builder.** A builder runs before its frame exists, so it can ask
  for an element that first appears in this build, including on the first
  build. Only the composition and open-menu refusals apply at the call; the
  request returns true and the other checks run against the new frame at
  the end of that same rebuild. If they fail, focus does not move.
- **What it does.** The same as a Tab move:
  - a button gets the focus ring, a field its caret (at the end of its
    text) and text input;
  - `on_focus_change` hears what focus left and entered;
  - the arrow keys of a Toolbar work at once, and Tab continues from the
    new element.
- **Focus visible.** A pointer press hides the focus ring without moving
  focus away (a clicked tab strip or list still takes the arrow keys); the
  next key that is not a modifier shows it again, like the web's
  `:focus-visible`. The ring follows the element's own corners, circular
  or continuous.
- **Drivers.** `{"op":"focus-set","id":N}` (Mutate) applies the same rules
  at once. The read op `{"op":"focus"}` does not move focus, and `invoke`
  activates without taking focus. A driver can also press the app's own
  keys (`{"op":"input","kind":"key","key":"f6"}`) or `perform` its action.

```json
{"ok":true,"id":30,"focused":14,"changed":true}
{"ok":false,"error":"Focus_Refused","reason":"disabled"}
```

`reason` is `not_found`, `not_focusable`, `disabled`, `modal`,
`composing`, `popup` or `empty_scope`. Multi-window apps route it to a
window like the other per-window ops.

## Focus notifications

```odin
on_focus_change :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	// change.id, change.is_scope, change.entered
	return false // true rebuilds the frame
}
```

- **Order:** for one move, the observer first hears what focus left,
  innermost first, then what it entered, outermost first. Moving from Bold to
  Italic inside a toolbar reports Bold left and Italic entered; the toolbar
  scope is not reported. Leaving the toolbar reports the element, then the
  scope.
- **When:** it runs after each event, rebuild or driver command, at the same
  points as `on_text_selection`.
- **Example uses:** close a popover when focus leaves its scope, or repaint a
  status line.

## The focused path

`dagda.Focus_Path` lists the focused element, then each scope containing it,
innermost first:

```odin
path, focused := sdlhost.current_focus_path() // on the host thread
for e in path.entries[:path.count] {
	// e.id, e.role, e.is_scope, e.kind
}
```

- **Accessors:**
  - `dagda.focus_path_of(frame, id)` gives any element's path.
  - `dagda.focus_scope_contains(frame, scope, id)` tests containment at any
    depth.
  - Inside the host, `host_focus_path(h)` is the same path during key
    dispatch.
  - None of them allocate.
- **Driver:** the read op `{"op":"focus"}` replies with the same order:

```json
{"ok":true,"focused":true,
 "path":[{"id":52,"role":"dialog.ok","scope":false,"element_kind":"button","text_field":false},
         {"id":50,"role":"dialog.export","scope":true,"kind":"modal"}],
 "modal":50}
```

```sh
dagda-client "$SOCK" raw '{"op":"focus"}'
```

## Tests

- `dagda/focus_scope_test.odin` covers the path order, containment,
  ownership, depth and cycles.
- `dagda/sdlhost/focus_scope_test.odin` drives real key and mouse events
  through the host: tab order, toolbar arrows, modal trap and restore
  (including nested modals and modals that turn modeless), notifications,
  pointer focus, the driver op, and a rejected table.
- `dagda/sdlhost/focus_request_test.odin` drives F6 / Shift+F6 through the
  keymap: regions, scope memory, refusals (hidden, passive, disabled, modal,
  empty scope, composition, open menu, no rebuild), notifications and the
  driver op `focus-set`.
- The acceptance tests inject keys and clicks and read the driver's path:

```sh
SDL_VIDEODRIVER=dummy python3 examples/focus-scopes/tests/e2e_focus_scopes.py
SDL_VIDEODRIVER=dummy python3 examples/region-focus/tests/e2e_region_focus.py
```
