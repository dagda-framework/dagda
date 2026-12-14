# The macOS menu bar

On macOS, an app can put its `App.menus` in the system menu bar at the top
of the screen, with the standard application, Edit, Window and Help menus,
instead of the bar the host draws inside the window (#352). Menu search in
the Help menu then finds the app's commands, and VoiceOver reads them as the
menus of any other Mac app. The same `App.menus`, `submenus`, `menu_checks`
and `menu_shortcuts` describe both bars, and both reach the same `handle`.

It is opt-in, because an existing layout leaves room for the drawn bar:

```odin
app := sdlhost.App{
	// ...
	menus    = state.menus[:],
	menu_bar = .Platform, // the system menu bar on macOS, the drawn bar elsewhere
}
```

and the builder reclaims the drawn bar's strip when there is no drawn bar:

```odin
canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	lift := sdlhost.menu_bar_is_native() ? sdlhost.MENU_BAR_HEIGHT : 0
	title := dagda.Rect{80, 120 - lift, 800, 60} // 120 below a drawn bar, 88 without one
	// ...
}
```

`menu_bar_is_native()` is true only in a builder or host callback of a
window whose drawn bar the system menu bar replaces, so on Linux, Windows,
and macOS under the dummy or offscreen drivers the layout stays exactly as
before. [examples/menu-bar](../examples/menu-bar/main.odin) (built with
`-define:MENUS=true`) does this.

## What appears where

| App declares | System menu bar shows |
| --- | --- |
| every menu, in order | between the application menu and Window, labels without `&` |
| a menu titled Edit | at its own place, after Undo, Redo, Cut, Copy, Paste and Select All |
| no Edit menu | a standard Edit menu after a leading File menu, else first |
| a menu titled Window | its items at the end of the system Window menu |
| a menu titled Help | last, as the menu with the search field; without one, an empty Help menu |
| `enabled = false` | a disabled item |
| `menu_checks` | a check mark (`state` on); an unchecked bound entry shows none |
| `menu_shortcuts`, keymap bindings | the key equivalent the drawn row shows (for example ⌘P, ⇧⌘S) |
| `submenus` | nested submenus, to the same depth as the drawn menu |

Titles compare without `&` and ignoring case. An app item named like a
standard Edit command (Undo, Redo, Cut, Copy, Paste, Select All) replaces it.
A submenu row that the drawn menu cannot open (at the depth limit, or inside
its own chain) is a disabled item, and a disabled row's submenu does not
open. A shortcut that is a key sequence (`Cmd+K Cmd+S`), or a chord without
Command or Control (`F5`, `Option+E`, which type or edit in a field), shows
no key equivalent. Items appended to the system Window menu show no key equivalent,
because SDL's own Window items keep theirs.

The menus follow every rebuild: change an item's text, `enabled`, check or
shortcut in the builder and the system menu bar shows it once the rebuild
finishes. A rebuild that changes none of them touches no AppKit object.

## One handler

Choosing a native item (a click, a Help search result, VoiceOver) runs the
item on the host loop's next turn exactly as a click on the drawn row does:
`App.handle` (or `on_action`, for an item in `App.action_controls`) with
`.Activate` and `current_action_origin() == .Local`, once, then one rebuild
when it returns true. A disabled item, an item under a disabled submenu row
and a row that opens a submenu do nothing. An open context menu or popup
closes first.

Shortcuts keep the host's route. SDL hands every key press to the host
before AppKit looks for a key equivalent, so `App.menu_shortcuts`, keymaps,
the focused field, IME and open popups decide what a key does, as on every
other platform. When AppKit then runs the item whose key equivalent
matches that press, the item does nothing, so one press acts once.

Known limit: the item recognises its own key press by AppKit's current
event. If AppKit ever ran an item for its key equivalent after that key
press had stopped being the current event, the press would act twice. This
has not been seen with real key presses; it was seen once with synthetic
events that sent no modifier-key events, on a locked screen.

The standard Edit commands send their key chord (⌘Z, ⇧⌘Z, ⌘X, ⌘C, ⌘V, ⌘A)
through the same keyboard route, so Edit > Copy does what ⌘C does: the
focused text field first, then `on_undo` and `on_redo` for Undo and Redo.

## The drawn bar on macOS

While the system menu bar shows `App.menus`, the host draws no bar in the
window, exactly as with `App.menus_hidden`: nothing is painted or hit-tested
at the top, F10, Alt+letter and menu-bar KeyTips do not open menus, and the
`menu.title` entries leave driver `inspect`. Context menus are unchanged.
The host never reserved layout space for the bar, so a layout that leaves
room for it moves up with `sdlhost.menu_bar_is_native()`, as above.

| `App.menu_bar` | macOS, Cocoa window | Linux, Windows, and macOS headless |
| --- | --- | --- |
| `.Drawn` (default) | drawn bar only (as in v0.17) | drawn bar |
| `.Platform` | system menu bar only | drawn bar |
| `.Native_And_Drawn` | both | drawn bar |

Two environment variables override `App.menu_bar` for every window of the
process:

- `DAGDA_NATIVE_MENU=0` turns the system menu bar off, as `.Drawn` does:
  useful for comparing a Metal frame of the drawn bar with a software
  `--snap`.
- `DAGDA_NATIVE_MENU=1` turns it on for apps that have not opted in (it reads
  `.Drawn` as `.Platform`), to try an app in the system menu bar or test it
  there. Their layout keeps the empty strip unless it uses
  `menu_bar_is_native()`.

The system menu bar needs a real Cocoa window. Under the dummy and
offscreen video drivers (tests, `--snap`, `--tree`, `--final-frame` without
a display) the host draws the bar as on every other platform, so captures
and the menu e2e tests are the same everywhere.

`App.menus_hidden` hides the drawn bar only; the system menu bar keeps the
menus (macOS hides it in full screen).

## Driver and tests

Drivers see the same items on every platform. `inspect` lists every menu
item, with zero bounds while its menu is closed, and `invoke` runs it with
`.Driver` origin. On macOS with the system menu bar there are no
`menu.title` entries, as for a hidden bar; select items by role or ID,
never by clicking a title.

With `run_multi`, the system menu bar shows the menus of the window that
last became key.

## Checking it

`DAGDA_NATIVE_MENU_TRACE=1` makes the app print, on stderr, the main menu as
AppKit holds it after each change (`native-menu: tree ...`, one JSON line)
and each item it runs (`native-menu: chosen id=...`).

[examples/menu-bar/tests/e2e_native_menu.py](../examples/menu-bar/tests/e2e_native_menu.py)
runs the menu-bar example (opted in) and deck-menus (not opted in, run with
`DAGDA_NATIVE_MENU=1`) in Cocoa windows, checks that deck-menus without the
variable keeps the drawn bar, and checks them
through the driver, through that trace, and from a separate process through
the AXUIElement API: the menus, enabled state, key equivalents, check marks
and submenus; AXPress on items, once each with `.Local` origin; Edit >
Select All; and ⌘B and ⌘A key presses, which act once through the host's
shortcut route. `--interactive`, on an unlocked desktop, also opens Help,
types a search, checks that it lists the app's commands and chooses one.

```sh
python3 examples/menu-bar/tests/e2e_native_menu.py --evidence build/native-menu
python3 examples/menu-bar/tests/e2e_native_menu.py --interactive   # at your desk
```

The ⌘B and ⌘A checks send real key presses, which reach only the frontmost
app: if another app keeps the focus (an IDE you are typing in), they print
`skip: ... app not frontmost (<name> is)` and the rest still runs.
`DAGDA_REQUIRE_FRONTMOST=1`, set on CI, turns that skip into a failure.
The AX phase needs the terminal trusted for accessibility (System Settings >
Privacy & Security > Accessibility); `--allow-tcc-skip` passes without it.
The unit tests (`dagda/sdlhost/native_menu_test.odin`) check the model and
the dispatch on every platform.
