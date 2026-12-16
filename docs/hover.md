# Hovered element notifications

`App.on_hover_change` and `App.hover_targets` let an application learn when the
element under the pointer changes, so it can reveal per-row action toolbars
(Edit, Delete, Pin, React, More) or row hover highlights without writing custom
hit-testing or rebuilding on every pixel of pointer motion (#400).

[`examples/hover-actions`](../examples/hover-actions/main.odin) shows a
variable-height virtual message list where each row reveals an action toolbar
(with a **More** dropdown and a **React** popover) while hovered or keyboard
focused.

## API

```odin
app := sdlhost.App{
	// ...
	hover_targets   = state.hover_targets[:state.hover_target_count], // optional borrowed ID list
	on_hover_change = on_hover_change, // proc(user_data: rawptr, change: sdlhost.Hover_Change) -> bool
}
```

- **`App.hover_targets`** (`[]dagda.Object_Id`, borrowed): optional list of
  element IDs that act as hover targets.
  - Because `Object_Id(0)` is a valid ID, do **not** pad unused slots with `0`.
    For dynamic lists (such as virtual lists whose visible row count changes as
    you scroll), call `sdlhost.set_hover_targets(state.hover_targets[:count])`
    from your host-thread builder so the slice always has the exact current
    length.
  - When **non-empty** (filtered mode), only listed IDs participate. A
    non-target topmost element passes through to a candidate target only when
    its bounds lie inside the candidate target's bounds — so row labels,
    badges, and revealed toolbar buttons inside a row keep the row hovered with
    zero callbacks and zero rebuilds, while overlapping floating panels or
    sheets occlude rows behind them.
    Keep a revealed toolbar fully inside its row's bounds, or list a wrapper
    target that encloses both. A toolbar that sticks out past the row (for
    example straddling its top edge) covers the row when the pointer is on
    it, so the row stops being hovered, the toolbar is hidden, and the pair
    flickers until the loop guard stops it.
  - When **empty** (unfiltered mode) and `App.on_hover_change` is set, every
    non-decoration element in the active layer participates.
- **`App.on_hover_change`** (`Hover_Change_Handler`): called on the **host
  thread** only when the hovered target stack changes. Return `true` to request
  one frame rebuild, or `false` to skip rebuilding.
- **`Multi_App.on_hover_change`** (`Multi_Hover_Change_Handler`): multi-window
  observer (`proc(user_data: rawptr, window_id: Window_Id, change: Hover_Change) -> bool`).
  Runs on the host thread whenever any open window's hovered target stack
  changes, alongside that window's own `App.on_hover_change` if set; returning
  `true` from either rebuilds that window once.
- **`Hover_Change`**:
  - `has_target: bool`, `target_id: dagda.Object_Id`: the innermost (frontmost)
    hovered target (`stack[0]`). Always test `has_target` because `Object_Id(0)`
    is valid.
  - `prev_has_target: bool`, `prev_target_id: dagda.Object_Id`: the previous
    innermost target.
  - `stack: [HOVER_STACK_MAX]dagda.Object_Id`, `stack_len: int`: every hovered
    target at the pointer, frontmost (innermost) first, up to
    `HOVER_STACK_MAX` (16).
  - `sdlhost.hover_change_contains(change, id)` tests whether `id` is anywhere
    in `change.stack[:change.stack_len]`.
- **Host-thread helpers**:
  - `sdlhost.current_hovered_target() -> (id, ok)` and
    `sdlhost.current_hover_stack() -> (stack, count)` return the current
    window's last reported hovered target(s) inside builders, `handle`, and
    other host-thread callbacks.
  - `sdlhost.set_hover_targets(targets: []dagda.Object_Id)` updates the current
    window's borrowed `hover_targets` slice from the host thread.

## Pattern: stable IDs and keyboard focus for revealed toolbars

Never give revealed toolbar buttons fixed global IDs (like `201..204`) that act
on `state.hovered_row`. That breaks the stable-ID rule: if someone tabs onto
row A's **Edit** button, moves the mouse over row B, and presses `Enter`, the
handler would edit row B — and a driver `invoke` would depend on pointer state.

Instead, follow [`examples/hover-actions/main.odin`](../examples/hover-actions/main.odin):

1. **Derive action IDs from the row's stable ID.** Reserve a fixed stride per
   row (for example `ACTION_ID_BASE + row_id * 16 + slot`) for the row's
   buttons, dropdown options, and popover items.
2. **Decode the row ID in handlers.** In `App.handle`, `App.on_dropdown`, and
   `App.on_popover`, decode `(row_id, action)` directly from the invoked
   element/option/item ID — never from `state.hovered_row`.
3. **Keep a keyboard-focused row's toolbar visible.** Track the focused row in
   `App.on_focus_change` and render a row's toolbar whenever it is hovered,
   has keyboard focus inside it, or owns an open popover. Then `Tab` -> move
   mouse -> `Enter` keeps the focused row's toolbar alive and activates the
   right row.

### Relationship to `App.on_hover`

The existing `App.on_hover(user_data, Hover_Event)` callback remains unchanged.
It delivers raw coalesced pointer motion (including coordinates and canvas
`Edge_Region`s) on every motion batch and does not trigger frame rebuilds.
Use `App.on_hover_change` when you want transition-only element identity and
on-demand rebuilds.

### Zero overhead when not opted in

When both `App.on_hover_change` and `Multi_App.on_hover_change` are `nil`, the
host performs no per-frame hover-target tracking and triggers no extra
rebuilds on pointer motion, scrolling, or window leave.

## Semantics

### Nested and overlapping targets

Elements are tested in reverse draw order (frontmost first) using the same
clipped and rotated geometry (`dagda.element_hits`) as `dagda.hit_test`.

- `change.target_id` is the **innermost (frontmost)** matching target
  (`stack[0]`).
- `change.stack[:change.stack_len]` carries the **full stack** of matching
  targets at the pointer, frontmost first (up to 16). An app that only cares
  about one hovered row reads `change.target_id`; an app with nested regions
  (e.g. a section containing a row containing a badge) can inspect `stack` or
  call `hover_change_contains`.
- `on_hover_change` fires **only** when the stack changes (different length or
  any differing ID). Moving the pointer within the same target(s) fires
  nothing and triggers no rebuilds. Passive motion within one SDL event batch
  is coalesced before checking for transitions.

### Leaving the window

When the pointer leaves the window (`SDL_EVENT_WINDOW_MOUSE_LEAVE`), the
hovered stack becomes empty (`has_target = false`, `stack_len = 0`) and
`on_hover_change` fires once if a target was previously hovered.

### Menus, dropdowns, popovers, modals, scrollbars, overlays, and disabled buttons

- **Open menus, dropdowns, colour pickers, spelling menus, command palette, and
  popovers**: while any of these transient host overlays is open, the reported
  hover stack is **frozen** (just like during an active drag). Opening a
  dropdown or popover from a hover-revealed toolbar therefore keeps the row
  hovered and the toolbar/anchor alive while the pointer moves into the popup.
  As soon as the overlay closes, hover re-evaluates at the current pointer
  position.
- **Closed menu bar**: while the pointer rests on a visible drawn menu bar (with
  no popup open), the hovered stack is empty.
- **Modal focus scopes**: while a `.Modal` focus scope is active, elements
  outside the modal cannot be hovered; elements inside the modal can.
- **Scrollbars and floating overlays**: a scroll container's scrollbar
  track/thumb occludes rows in that container, and a topmost element drawn
  outside a scroll container occludes scrolled rows behind it. In filtered mode,
  an unclipped non-target overlay (such as a floating side sheet or toast) also
  occludes any target behind it unless the overlay's bounds lie completely
  inside that target's bounds.
- **Decorations and disabled buttons**: `.Frame` and `.Handle` decorations and
  disabled `.Button` elements are never reported as hovered targets. In
  unfiltered mode (`hover_targets` empty), a disabled button covers everything
  beneath it and yields an empty stack (matching
  [disabled-buttons.md](disabled-buttons.md)). In filtered mode
  (`hover_targets` non-empty), a non-target disabled button drawn inside a
  hovered row (such as a disabled toolbar button) leaves the enclosing row
  hovered so the toolbar does not flicker.

### Touch and pen input

- **Touch** (`SDL_TOUCH_MOUSEID` mouse events and `SDL_EVENT_FINGER_*`):
  fingers have no passive hover. Touch input never establishes a hovered
  target or button hover fill and clears any prior mouse hover so tapping or
  dragging a row never leaves a sticky hover toolbar behind.
- **Pen / stylus** (`SDL_PEN_MOUSEID` mouse motion and `SDL_EVENT_PEN_MOTION`):
  a hovering pen updates the hovered target just like a mouse pointer. Lifting
  the pen out of proximity (`SDL_EVENT_PEN_PROXIMITY_OUT`) clears hover just
  like leaving the window.

### Scrolling under a still pointer

Any scroll — mouse wheel, scrollbar click/drag, keyboard scrolling,
focus-follows-scroll, programmatic `scroll_set_offset` / `scroll_to_row_id`,
or driver `scroll-set` / `scroll-into-view` — re-evaluates hover at the
stationary pointer after rebuilding the frame. When a different row moves under
the pointer, `on_hover_change` fires with the new target (or empty if a gap
between rows moved under it).

### Rebuilds that remove or move the hovered element

If a rebuild removes, hides, clips out, or moves the hovered element (for
example clicking Delete on the hovered row, a background worker calling
`request_rebuild`, a timer, or a window resize), the host re-evaluates hover
against the new frame at the stationary pointer and fires `on_hover_change` if
the target changed. Notify-and-rebuild loops are capped at 4 iterations per
sync; once the cap is hit, the host records the post-rebuild frame serial and
overlay state so idle main-loop iterations do not spin again until real input
or another frame/overlay change arrives.

### Keyboard focus and drags

- **Keyboard focus is not hover.** Moving focus with `Tab`, `Shift+Tab`, arrow
  keys, `request_focus`, or driver `focus-set` changes keyboard focus
  (`App.on_focus_change`), never hover.
- **Active drags.** While a pointer gesture (`App.on_pointer`), text selection
  drag, or scrollbar thumb drag is captured, hover targets stay frozen until
  the drag ends, then re-evaluate at the release position.

## Driver access ("one handler" rule)

Agents reach the exact same mouse-event dispatch, hit-test, and
`App.on_hover_change` path through the driver socket (in both `sdlhost.run` and
`sdlhost.run_multi`, with optional `"window": N` / `--window N`):

| Request | Access | Effect |
| --- | --- | --- |
| `{"op":"hover"}` | Read | Reports the stack last told to the app (or computed when not opted in): `{"ok":true,"hovered":bool,"id":u64\|null,"stack":[...],"point":{"x":f,"y":f}\|null}` |
| `{"op":"hover-set","id":N}` | Mutate | Dispatches `MOUSE_MOTION` to the centre of element `N`'s visible drawn rect (including open menu/dropdown items) through `host_dispatch_mouse_event`, clears hover on other windows in a multi-window session, fires `on_hover_change`, and rebuilds synchronously if requested (`Unknown_Object` if missing, `Not_Visible` if clipped out). Reports `applied=true` when it rebuilt. |
| `{"op":"hover-set","x":X,"y":Y}` | Mutate | Dispatches `MOUSE_MOTION` at logical window point `(X, Y)` through the same path |
| `{"op":"hover-set","clear":true}` | Mutate | Dispatches `WINDOW_MOUSE_LEAVE` through the same path |

`hover-set` goes through the same `host_dispatch_mouse_event` handler as real
pointer motion (including command palette routing, menu/dropdown/popover
highlights, scrollbar hover, `on_pointer`, and all occlusion/freeze rules).
`dagda-client` wraps both ops:

```sh
./build/dagda-client "$SOCK" hover              # read current hover state
./build/dagda-client "$SOCK" hover 10001        # hover element 10001
./build/dagda-client "$SOCK" hover 120 88       # hover at window coordinates
./build/dagda-client "$SOCK" hover clear        # clear hover (window leave)
```

Synthetic pointer input through `dagda input move ...` (`{"op":"input","kind":"move",...}`)
and `--control-stdin` (`hover X Y`, `move X Y`, `leave`) also enter the same
hover path.
