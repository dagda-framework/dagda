# Themed host chrome (#238)

The host paints some controls itself:

- the menu bar, its menus and their submenus;
- dropdown triggers and their option lists;
- colour picker triggers and their popups;
- toggle buttons in each state (Off, On, Mixed).

They follow the window's theme. Each colour is chosen at paint time, first
match wins:

1. **`App.palette` chrome fields**, when the app sets them.
2. **The `App.palette` fields they derive from**, when the app sets those (table below).
3. **The desktop palette** (`system_appearance().desktop_palette`, #308), only when the app sets `App.follow_desktop_palette`: `chrome_surface` from `pane`, `chrome_bar` from `window`, `chrome_border` from `border`, `chrome_text` from `text`, `chrome_highlight` from `hover`, and `accent` from `accent`, with the text colour contrast-fixed to at least 4.5:1.
4. **The host's built-in chrome** for the system appearance ([appearance.md](appearance.md)): a light set when the system is light (darker outlines and text at high contrast), else the original dark set.

With no palette and a dark or headless appearance, the chrome is exactly the
original dark set, so existing captures are unchanged. A palette that sets
only, say, the window background leaves the chrome to the appearance.

| Palette field | Paints | When nil, derives from |
| --- | --- | --- |
| `chrome_bar` | the menu bar strip | `chrome_surface`, then `label_fill` |
| `chrome_surface` | menu, submenu, list and colour picker popups | `label_fill` |
| `chrome_border` | popup and menu bar outlines, swatch outlines | `label_border` |
| `chrome_text` | menu titles, items, options, popup text | `label_text` |
| `chrome_highlight` | the hovered or keyboard row, the open menu title, an On toggle | `field_selection` |
| `chrome_highlight_text` | text on the highlight | `chrome_text` |
| `accent` | the selected option's mark, an open trigger's edge, the current colour's ring, On and Mixed toggle bars | `field_focus_border`, then `focus_ring` |
| `button_fill`, `button_hover`, `button_pressed`, `button_border`, `button_text` | dropdown and colour picker triggers, Off toggles | — |

`popup_shadow` (a `dagda.Shadow`, nil by default) paints a drop shadow under
every host popup: menus, submenus, lists, the colour picker, the spelling
menu, the command palette and tooltips. It stops at the window edge. See
[Drop shadows](shadows.md).

Some colours are derived and have no field of their own:

- Shortcuts and items that cannot be chosen are the text colour mixed toward the surface.
- A Mixed toggle sits halfway between Off and On. Its bar is half width, so it reads differently from On without relying on colour.

`controls.palette_of` fills every chrome field from the controls tokens:

| Chrome field | Token |
| --- | --- |
| bar | `surface` |
| popups | `surface_raised` |
| border | `border` |
| text | `text` |
| highlight | `selection` (text `selection_text`) |
| accent | `accent` |

An app on the controls package therefore gets matching chrome with no extra code.

**Colours the app chooses as data are never themed.** These are colour picker swatches, the picker's current value and its preview strip. Only the outlines, rings and surfaces around them are.

## Styled dropdown and colour picker triggers

A `Button_Style` bound to a dropdown or colour picker trigger now applies; it used to be ignored. These fields are honoured:

- `fill`, `hover` and `pressed` (the hover fill also shows while the list is open);
- `border` (the accent edge replaces it while the list is open);
- `text`, also used for the chevron;
- `corner_radius`;
- `font_size`, for compact toolbar chrome;
- `inset`, measured from the leading edge (default 10). The value always reads from that edge.

Fields left nil fall back to the chrome colours above.

The value is clipped at the chevron slot. `--final-frame` and `dagda verify` measure trigger text with the painted layout (`button_text_layout`): same font size, inset and vertical position, and a box that ends at the chevron. A value cut by the chevron is reported as overflow.

A disabled trigger (`Dropdown.disabled`, `Color_Picker.disabled`, or a `.Button` control with `disabled` set) paints `Button_Style.disabled_fill`, `disabled_border` and `disabled_text` when the style sets them, then `Palette.button_disabled_fill`, `_border` and `_text`, then the inert colours above, which follow the appearance and the palette. Its chevron uses the disabled text colour. A disabled trigger does not take the style's enabled fill or border. See [Disabled buttons](disabled-buttons.md).

## Chrome text size and family (#307)

The host's own text is 15 points by default. An app whose controls use
smaller (or larger) text sets `App.chrome_font` so its menus match its
toolbar:

```odin
app := sdlhost.App{
	// ...
	chrome_font = {size = 13},                 // your control text size
	// chrome_font = {size = 13, family = "Inter"}, // optionally a family too
}
```

- `size` is in logical points before the user's text scale: the host draws
  at `size * System_Appearance.text_scale`. Leave it 0 for the original
  15-point chrome at every text scale.
- `family` names a family from `App.font_families` or the installed fonts
  ([font-families.md](font-families.md)). Empty uses the host's default
  face. When the app also sets `App.follow_desktop_font`, that face is the
  desktop's interface font on a live desktop, so the menus follow the
  desktop's font (and its changes) unless a family is named here
  ([appearance.md](appearance.md)).

It applies to the menu bar, menus, context menus (including a field's
spelling and edit menu) and submenus, tooltips, the command palette, and
dropdown and spelling lists. Row heights, padding, the title, check and
submenu-arrow columns, separators and the mnemonic underline scale with the
text, rounded to whole points. The menu bar stays 32 points tall and only
grows when the text needs more (`sdlhost.menu_bar_height()` reports it); a
visible bar overlays the top of the viewport by that much. With neither field
set, every metric is the original constant and captures are unchanged.

The colour picker popup keeps its fixed 15-point layout.

`examples/chrome-font` draws a 13-point toolbar and 13-point menus;
`examples/chrome-font/tests/e2e_chrome_font.py` checks that every menu,
submenu and context menu row is 26 points, that the menu text is as tall
and as wide as the same words on the 13-point label, that no row clips its
text, and that `--menu-size 0` keeps 30-point rows.
`dagda/sdlhost/chrome_font_test.odin` checks the metrics, the same text
height at 1x and 2x, the underline, and a menu laid out in a chosen family.

```sh
./scripts/odin.sh build examples/chrome-font -collection:dagda=. -out:build/chrome-font
./build/chrome-font                    # 13-point menus
./build/chrome-font --menu-size 0      # the host's original 15-point menus
SDL_VIDEODRIVER=dummy python3 examples/chrome-font/tests/e2e_chrome_font.py
```

## Example and tests

`examples/themed-chrome` shows every control. `--palette none` uses the host's built-in chrome; `tokens` and `custom` set an `App.palette`:

```sh
./scripts/odin.sh build examples/themed-chrome -collection:dagda=. -out:build/themed-chrome
DAGDA_APPEARANCE_SCHEME=light ./build/themed-chrome --palette none --snap build/chrome-light.png
./build/themed-chrome --palette custom --snap build/chrome-custom.png
```

`examples/themed-chrome/tests/e2e_themed_chrome.py` drives the real window through `--control-stdin` and reads screenshot pixels at controls found with `inspect`. It covers five themes (built-in dark and light, controls tokens light and dark, custom), each at 1x and 2x:

- the menu bar;
- toggles in all three states, including hover;
- a plain trigger and a styled one (fill and hover);
- an open list: surface, highlight, selected mark and the open edge;
- an open picker: surface, outline, current-colour ring, and swatches in the app's exact colours;
- an open menu title, the menu, and a submenu with its highlight.

`dagda/sdlhost/chrome_test.odin` covers:

- resolution per theme, including high contrast and derived palettes;
- the same pixels on a software renderer;
- that the audit's font, inset, chevron box and painted ink agree for narrow styled and unstyled dropdown and picker triggers.

## Limits

- Tooltips and scrollbars keep their built-in colours.
- The system accent colour is not used. The built-in light chrome uses a fixed blue, the dark set its original colours. An app that wants the system accent can set `accent` from `system_appearance().accent`.
- Disabled menu items and dropdown options keep a derived inert colour. Disabled buttons and triggers can be styled with `Button_Style.disabled_*` and `Palette.button_disabled_*` ([Disabled buttons](disabled-buttons.md)); `dagda/controls` tokens do not set them yet.
