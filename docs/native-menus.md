# The macOS menu bar

On macOS, an app's `App.menus` appear in the system menu bar at the top of
the screen, with the standard application, Edit, Window and Help menus,
instead of a bar the host draws inside the window (#352). Menu search in
the Help menu finds the app's commands, and VoiceOver reads them as the
menus of any other Mac app. Nothing changes in app code: the same
`App.menus`, `submenus`, `menu_checks` and `menu_shortcuts` describe both
bars, and both reach the same `handle`.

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

The standard Edit commands send their key chord (⌘Z, ⇧⌘Z, ⌘X, ⌘C, ⌘V, ⌘A)
through the same keyboard route, so Edit > Copy does what ⌘C does: the
focused text field first, then `on_undo` and `on_redo` for Undo and Redo.

## The drawn bar on macOS

While the system menu bar shows `App.menus`, the host draws no bar in the
window, exactly as with `App.menus_hidden`: nothing is painted or hit-tested
at the top, F10, Alt+letter and menu-bar KeyTips do not open menus, and the
`menu.title` entries leave driver `inspect`. Context menus are unchanged.
The host never reserved layout space for the bar; a layout that leaves room
for it can ask `sdlhost.menu_bar_is_native()` from its builder.

Choose with `App.menu_bar`:

```odin
app := sdlhost.App{
	// ...
	menus    = state.menus[:],
	menu_bar = .Drawn, // keep the drawn bar on macOS too
}
```

| `App.menu_bar` | macOS, Cocoa window | Linux, Windows, and macOS headless |
| --- | --- | --- |
| `.Platform` (default) | system menu bar only | drawn bar |
| `.Drawn` | drawn bar only (as in v0.17) | drawn bar |
| `.Native_And_Drawn` | both | drawn bar |

`DAGDA_NATIVE_MENU=0` in the environment turns the system menu bar off for
every window of the process, as `.Drawn` does: useful for comparing a Metal
frame of the drawn bar with a software `--snap`.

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
runs the menu-bar and deck-menus examples in Cocoa windows and checks them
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

The AX phase needs the terminal trusted for accessibility (System Settings >
Privacy & Security > Accessibility); `--allow-tcc-skip` passes without it.
The unit tests (`dagda/sdlhost/native_menu_test.odin`) check the model and
the dispatch on every platform.
