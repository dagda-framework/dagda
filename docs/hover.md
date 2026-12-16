# Hovered element notifications

`App.on_hover_change` and `App.hover_targets` let an application learn when the
element under the pointer changes, so it can reveal per-row action toolbars
(Edit, Delete, Pin, React) or row hover highlights without writing custom
hit-testing or rebuilding on every pixel of pointer motion (#400).

[`examples/hover-actions`](../examples/hover-actions/main.odin) shows a
variable-height virtual message list where each row reveals an action toolbar
only while hovered.

## API

```odin
app := sdlhost.App{
	// ...
	hover_targets   = state.hover_targets[:], // optional borrowed ID list
	on_hover_change = on_hover_change,        // proc(user_data: rawptr, change: sdlhost.Hover_Change) -> bool
}
```

- **`App.hover_targets`** (`[]dagda.Object_Id`, borrowed): optional list of
  element IDs that act as hover targets. Refresh entries in the host-thread
  builder (leave unused slots at an ID absent from the frame, such as `0` when
  your element IDs start above `0`; `Object_Id(0)` is a valid ID if an element
  actually uses it).
  - When **non-empty**, only listed IDs participate. Non-target children drawn
    in the same layer over a row — message text labels, badges, and the
    revealed toolbar buttons themselves — do not disturb the hovered row and
    cause zero callbacks and zero rebuilds.
  - When **empty** and `App.on_hover_change` is set, every non-decoration
    element in the active layer participates.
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
- **Host-thread queries**: `sdlhost.current_hovered_target() -> (id, ok)` and
  `sdlhost.current_hover_stack() -> (stack, count)` return the current window's
  hovered target(s) inside builders, `handle`, and other host-thread callbacks.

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
clipped and rotated geometry as `dagda.hit_test`.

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

### Popovers, menus, modals, scrollbars, and disabled buttons

- **Menus, dropdowns, colour pickers, command palette, and the drawn menu
  bar**: while any host popup is open — or while the pointer rests on a
  visible drawn menu bar — the hovered stack is empty. Opening a menu over a
  hovered row immediately clears hover; closing it while the pointer stays
  over the row restores hover.
- **Popovers** (`App.popovers`): when a popover is shown and the pointer lies
  inside its panel bounds, the popover occludes everything behind it; only the
  popover panel and its own `content` elements can match. A row behind the
  popover is not hovered while covered.
- **Modal focus scopes**: while a `.Modal` focus scope is active, elements
  outside the modal cannot be hovered; elements inside the modal can.
- **Scrollbars and floating overlays**: a scroll container's scrollbar
  track/thumb occludes rows in that container. Likewise, a topmost element
  drawn outside a scroll container (such as a floating "New messages" button)
  occludes scrolled rows underneath it.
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
  target and clears any prior mouse hover so tapping a row never leaves a
  sticky hover toolbar behind.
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
sync so an oscillating builder cannot spin forever.

### Keyboard focus and drags

- **Keyboard focus is not hover.** Moving focus with `Tab`, `Shift+Tab`, arrow
  keys, `request_focus`, or driver `focus-set` changes keyboard focus
  (`App.on_focus_change`), never hover.
- **Active drags.** While a pointer gesture (`App.on_pointer`), text selection
  drag, or scrollbar thumb drag is captured, hover targets stay frozen until
  the drag ends, then re-evaluate at the release position.

## Driver access ("one handler" rule)

Agents reach the exact same hit-test and `App.on_hover_change` path through
the driver socket (in both `sdlhost.run` and `sdlhost.run_multi`, with
optional `"window": N` / `--window N`):

| Request | Access | Effect |
| --- | --- | --- |
| `{"op":"hover"}` | Read | Reports `{"ok":true,"hovered":bool,"id":u64\|null,"stack":[...],"point":{"x":f,"y":f}\|null}` |
| `{"op":"hover-set","id":N}` | Mutate | Moves hover to the centre of element `N`'s visible drawn rect, fires `on_hover_change`, rebuilds synchronously if requested (`Unknown_Object` if missing, `Not_Visible` if clipped out) |
| `{"op":"hover-set","x":X,"y":Y}` | Mutate | Moves hover to logical window point `(X, Y)` through the same path |
| `{"op":"hover-set","clear":true}` | Mutate | Clears hover (same path as `WINDOW_MOUSE_LEAVE`) |

`hover-set` respects all occlusion rules (open menus, popovers, modals,
scrollbars) and never bypasses hit-testing. `dagda-client` wraps both ops:

```sh
./build/dagda-client "$SOCK" hover              # read current hover state
./build/dagda-client "$SOCK" hover 10001        # hover element 10001
./build/dagda-client "$SOCK" hover 120 88       # hover at window coordinates
./build/dagda-client "$SOCK" hover clear        # clear hover (window leave)
```

Synthetic pointer input through `dagda input move ...` (`{"op":"input","kind":"move",...}`)
and `--control-stdin` (`hover X Y`, `move X Y`, `leave`) also enter the same
hover path.
