# Checked menu items

A menu item can show whether it is the current choice, such as one of several deck themes, or whether an option is on. The app owns that state. Dagda paints a check mark and exposes the state to drivers, without changing the item's label. An item with no checked declaration is an ordinary command: it keeps its existing appearance, inspect output, and behavior.

## API

Declare checked states in a borrowed slice on `sdlhost.App.menu_checks` using `dagda.Menu_Check`. `sdlhost.Menu_Item` keeps its exact shape, so existing declarations still compile unchanged, positional literals like `{info, "Dark", true}` included.

```odin
checks: [2]dagda.Menu_Check

// Inside the host-thread view or canvas builder:
state.checks = {
	{id = LIGHT_ID, checked = state.theme == .Light},
	{id = DARK_ID, checked = state.theme == .Dark},
}

app := sdlhost.App{
	// ...
	menus       = state.menus[:],
	menu_checks = state.checks[:],
}
```

- **Unbound slots**: `checked = nil` leaves a slot unbound, so a fixed-size backing array can clear an entry in place (`dagda.Object_Id(0)` is valid). `checked = false` marks an item as checkable but not chosen.
- **Scope**: Entries apply to menu bar and context menu items. An entry whose ID is not a current menu item is ignored, and the first bound entry wins for a repeated ID.
- **Moving the mark**: Choosing an item activates it through `App.handle` like any command (`.Local` or `.Driver` origin). The app updates its state and its table, and the mark follows on the next rebuild. The host never toggles state on its own.
- **Painting**: A popup with at least one bound item reserves a leading column and draws a check mark in the item's text color (dimmed when disabled). A popup with no bound item keeps its existing layout exactly.
- **Driver `inspect`**: Every menu item with a bound state includes `"checked":true` or `"checked":false` before `"actions"`, whether its menu is open or closed and whether it is enabled or not. Other items and elements omit the key. Semantic adapters read the same state with `dagda.menu_check_of(frame, id)`.
- **Publication**: The host builds the driver frame's table whole. If it cannot allocate it, it publishes no driver frame for that sync, as for its element storage, rather than a partial table.

## Example and acceptance test

See [examples/deck-menus](../examples/deck-menus/): a Design menu with mutually exclusive Light and Dark themes, an ordinary command, and an editable title.

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/deck-menus/tests/e2e_deck_menus.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/deck-menus/tests/e2e_deck_menus.py
```
