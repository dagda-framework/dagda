# Submenus

A menu item can open a submenu instead of running a command, for example Slide > Layout ▸ (Title Slide, Title and Content, Section Header) or Slide > Arrange ▸ Align ▸ (Left, Center). Submenu items can open their own submenus, so nesting goes deeper than one level.

## API

Bind submenus in a borrowed slice on `sdlhost.App.submenus`, keyed by the ID of the item that opens each one. `sdlhost.Menu_Item` keeps its exact shape, so existing declarations still compile unchanged, positional literals included.

```odin
layouts:  [3]sdlhost.Menu_Item // Title Slide, Title and Content, Section Header
submenus: [2]sdlhost.Submenu

state.submenus = {
	{item_id = LAYOUT_ID, items = state.layouts[:]},
	{item_id = ALIGN_ID, items = state.align[:]},   // ALIGN_ID is itself inside Arrange ▸
	// ...
}

app := sdlhost.App{
	// ...
	menus       = state.menus[:],
	submenus    = state.submenus[:],
	menu_checks = state.checks[:], // checked items work inside submenus too
}
```

- **Unbound slots**: `items = nil` (or empty) leaves a slot unbound, so a fixed-size backing array can clear an entry in place. The first bound entry wins for a repeated ID.
- **Scope**: Menu bar menus and context menus can both contain submenus. Up to `MENU_MAX_DEPTH` (8) levels open below a top popup. There is no limit on how many submenus are bound. Where a submenu row cannot open (at the depth limit, or inside its own chain), it is drawn dimmed and is inert. Cycles and shared submenus are safe.
- **A row that opens a submenu is not a command.** It shows a trailing arrow instead of a shortcut, never calls `App.handle`, and never matches a shortcut bound to it.

## Interaction

- **Pointer**: Hovering a row that opens a submenu opens it at once, beside the row: on the right when it fits, otherwise on the left, kept inside the window. Hovering another enabled row at that level closes deeper submenus. A disabled row or padding leaves an open chain alone. Clicking a submenu row keeps its submenu open. Clicking a command at any depth runs it once (`.Local` origin) and closes the whole chain. Clicking outside every popup closes the chain.
- **Keyboard**: Up and Down move within the deepest open level. If the pointer opened that level without highlighting a row, they move within the level above it instead. Right or Enter on a submenu row opens it on its first enabled item. Left closes the deepest submenu and leaves its parent row highlighted. At the top level, Left and Right switch menu-bar menus as before, and Right on a command inside a submenu does the same. Escape closes the whole chain. Enter on a command runs it once and closes the chain.
- **Enabled state**: A disabled row that would open a submenu never opens it. Disabled items inside submenus are skipped and inert, as at the top level.
- **Shortcuts**: `App.menu_shortcuts` bindings work for commands inside menu-bar submenus. They activate with every menu closed, show on the submenu row, and reach tooltips. They follow the same conflict and enabled rules.
- **Focus and IME**: Submenus never take keyboard focus or touch the focused text session. As before, F10 and shortcuts do nothing while an IME composition is active. A chain opened by the pointer and closed by Escape leaves the composition intact.
- **Rebuilds**: The open chain is kept by item ID. Each level stays open while its parent is still the highlighted, enabled row of the level above and still has a bound submenu, so reordering rows keeps it and moves its bounds. If a parent disappears, is disabled, or is unbound, its levels close. Highlighted rows follow by ID, as at the top level.

## Driver `inspect`

Every item that some open chain can show is listed once, whether its submenu is open or not, and nothing else. Items appear in declaration order, with each submenu's items right after the item that opens it. Closed items have zero bounds. A submenu row has `"submenu":true` and `"actions":[]` wherever it appears, so `invoke` refuses it. An item inside a submenu has `"menu_parent":<id>`. If a submenu is shared between parents, that is its first parent in declaration order. Drivers activate nested commands directly by ID, without opening anything. Menus without submenus inspect exactly as before. Semantic adapters read the same structure with `dagda.menu_tree_of(frame, id)`. Like the checked-state table, the driver frame's tree is published whole or not at all.

## On macOS

With `menu_bar = .Platform`, a Cocoa window shows the same submenus, checks
and shortcuts in the system menu bar, nested to the same depth; see
[The macOS menu bar](native-menus.md).

## Example and acceptance test

[examples/deck-menus](../examples/deck-menus/) has a Slide menu with Layout ▸ (current layout checked) and Arrange ▸ Align ▸, three levels deep. The acceptance test opens the submenus by pointer and by keyboard, activates commands at each depth, uses a nested shortcut and a driver `invoke`, and checks `inspect` and a screenshot:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/deck-menus/tests/e2e_deck_menus.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/deck-menus/tests/e2e_deck_menus.py
```
