# Tooltips

Issue #104. `App.tooltips` is an optional borrowed table of hint text for existing elements, usually toolbar controls (`dagda.Tooltip{id, text, command}`). Refresh it in the host-thread builder, like `toggle_buttons`. [examples/toolbar-tooltips](../examples/toolbar-tooltips/) is a complete, tested example.

```odin
tips = {
	{id = TB_BOLD,   text = "Bold",   command = CMD_BOLD},   // shows "Ctrl+B" / "Cmd+B" while bound
	{id = TB_ITALIC, text = "Italic", command = CMD_ITALIC}, // icon-only button: also its accessible name
	{id = HELP,      text = "What tooltips do"},              // no command: no chord
}
```

## Shortcut chord

`command` names the menu-bar item for the command the control performs. The chord is resolved with the same rules and labels as that item's menu row (`menu_item_shortcut_label` over `App.menu_shortcuts`):

- Command on macOS, Ctrl on Linux and Windows.
- No chord when the command is unbound, or when two items claim the same chord.
- Resolved on every rebuild, so changing or removing a binding in the builder updates the tooltip, even while it is shown.

### Undo

The host's built-in undo chord (primary+Z) runs the focused text field's undo, or `App.on_undo` outside a field; it never activates a menu item. To show that chord for an Undo command, bind the item to `Standard_Shortcut.Undo`:

```odin
shortcuts = {{item_id = EDIT_UNDO, shortcut = .Undo}, {item_id = FILE_SAVE, shortcut = .Save}}
tips      = {{id = TOOLBAR_UNDO, text = "Undo", command = EDIT_UNDO}}
```

The Edit > Undo row and every tooltip whose `command` is that item show Ctrl+Z (Cmd+Z on macOS), and driver `inspect` reports it as the tooltip's `"shortcut"`. The binding is display-only: the key keeps its existing route and precedence (open menu, IME composition, focused field, then `App.on_undo`), so one press undoes exactly once and never also activates the item. Choosing the item from its menu, clicking a toolbar button, or a driver `invoke` still activates it through `App.handle` as usual. The item's enabled state does not gate the key, and the usual conflict rule applies when two items claim `.Undo`. See [examples/undo-chord](../examples/undo-chord/).

## When it shows

- **Pointer:** after the pointer rests on the control for the delay (500 ms; `DAGDA_TOOLTIP_DELAY_MS` overrides it). The control is found by hit-testing the current frame at the pointer, so a rebuild that moves a control away from a stationary pointer hides its tooltip.
- **Keyboard:** after a key press, the keyboard-focused control's tooltip shows after the same delay, even while the pointer rests on another control. Moving the pointer makes the control under it the target again.
- **Moving between controls:** going straight from one control to another while a tooltip is shown, or within 300 ms of it hiding, switches without waiting.

## When it hides

It hides when:
- the pointer or focus leaves the control;
- the mouse button is pressed;
- any non-modifier key is pressed;
- the window loses focus;
- a menu opens, or a drag or pointer capture starts;
- the app removes the entry.

After a press or a key, it stays hidden on that control until the target changes.

Escape hides a shown tooltip, and the key is consumed. During an IME composition, Escape still reaches the IME.

## What it never does

A tooltip is paint only. It never:
- takes keyboard or text focus;
- receives hit-tests, so a click under it goes to whatever is there;
- changes the text selection;
- touches a composition.

It is placed below the control, centred on it. When there is no room below, it goes above. It stays 4 logical pixels inside the window, and text that is too wide ends in an ellipsis while the chord is kept. Geometry is in logical window coordinates and scales with the display like menus do.

## Accessibility and drivers

Entries are in the resolved frame whether or not the tooltip is shown:
- `dagda.tooltip_of` returns the text, the chord, whether it is shown, and its bounds.
- `dagda.accessible_name` returns the element's text, or the tooltip text when it has none. Icon-only controls are therefore named while their tooltip is hidden.
- `dagda.accessible_description` returns the tooltip text when it isn't already the name.

Accessibility adapters should use these together with the entry's chord as the shortcut property. Driver `inspect` reports `"accessible_name"` and `"tooltip":{"text","shortcut","visible"}` for elements with a tooltip, plus `"bounds"` while the tooltip is shown. Elements without one are unchanged.
