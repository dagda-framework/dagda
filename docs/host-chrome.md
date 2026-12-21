# Themed host chrome (#238)

The host paints some controls itself:

- the menu bar, its menus and their submenus (on macOS, an app can show
  them in the system menu bar instead: [The macOS menu bar](native-menus.md));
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

## Surfaces on host chrome (#313)

The chrome colours above are flat. Three more palette fields paint host
chrome with a [surface](surfaces.md) instead: a colour, gradient, image,
bevel and shadow, the same painter buttons and canvas shapes use.

| Palette field | Paints |
| --- | --- |
| `chrome_bar_surface` | the menu bar strip |
| `chrome_popup_surface` | menus and submenus, dropdown lists, the colour picker popup, tooltips, KeyTip badges and the command palette |
| `chrome_highlight_surface` | the hovered or keyboard row of a menu, submenu, list or the command palette, the picker's "More colours..." row, and an open or KeyTip-focused menu title |

```odin
s.palette.chrome_bar_surface = dagda.Surface{
    color    = {236, 222, 194, 255},
    gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = s.bar_stops[:]},
}
s.palette.chrome_popup_surface = dagda.Surface{
    color  = {252, 245, 230, 255},
    image  = dagda.Surface_Image{id = PAPER, fit = .Tile},
    bevel  = dagda.Bevel{light = {255, 255, 255, 255}, dark = {196, 170, 130, 255}, width = 2},
    shadow = dagda.Shadow{offset = {0, 4}, blur = 10, color = {60, 40, 20, 90}},
}
```

- **Unset keeps the flat colours.** A nil field paints exactly what the
  `chrome_*` colours paint, so an app that sets none of them captures
  byte-identically.
- **High contrast wins.** While the system asks for high contrast
  (`System_Appearance.contrast == .High`), all three are ignored and the
  flat chrome colours paint.
- **What stays flat.** Borders, separators, the selected mark, check
  marks, submenu arrows, the palette's search field and the picker's
  swatches, fields and OK/Cancel keep their colours. Text keeps the chrome
  text colours (`chrome_text`, `chrome_highlight_text`). The spelling menu
  is not themed and keeps its look.
- **A border whose alpha is 0 is not drawn**, the rule
  `Button_Style.border` already follows. This covers every outline drawn
  in the resolved `chrome_border` colour: the menu bar's bottom line, menu
  and submenu popups, dropdown lists, the colour picker popup and its
  swatch, preview and field outlines, tooltips and KeyTip badges on a
  popup surface, and the command palette. A surface that draws its own
  rim (a bevel, or a nine-slice image with a rim) then shows that rim at
  the popup's edge. Any other alpha draws the border as before.
- **Tooltips and KeyTip badges** have fixed colours of their own. While a
  popup surface paints them they take the chrome text colour and the popup
  border colour instead, so text matches the other popups on the same
  surface.
- **The popup shadow.** `Palette.popup_shadow` still paints under every
  popup. A popup surface that sets its own `shadow` replaces it for the
  popups it paints, and an explicit shadow that paints nothing (alpha 0)
  removes it. KeyTip badges have no shadow. The bar's and the highlight's
  `shadow` are not painted.
- **Square, at the chrome's own size.** Chrome rectangles have no corner
  radius. Images are laid out in the rectangle being painted (a tiled
  texture starts at each popup's top-left), at 1× and 2× in device pixels,
  so software and GPU renderers produce the same pixels.

The driver reports the active chrome surface on the chrome elements it
lists, in the same `surface` object buttons use, with `"chrome"` naming
the slot:

```json
{"role":"format.clear","text":"Clear Formatting",
 "surface":{"state":"normal","chrome":"popup","color":{...},"bevel":{...},"image":{...},"shadow":{...}}}
```

Menu titles report `bar` (or `highlight` while open or KeyTip-focused),
rows of open menus, submenus and lists report `popup` or, on the lit
row, `highlight`, and the swatches of an open picker report `popup`.
Nothing is added while no chrome surface paints, or at high contrast.

### Contrast

Text on a chrome surface must keep 4.5:1 (3:1 for 24-point text).
`dagda verify` ([verify.md](verify.md)) measures it on the surface, not
on its base colour: the host rasterizes the surface at the size it
paints it (after the bevel, with an image as drawn in its fit mode) and
takes the worst contrast between the text colour and every surface pixel
under the text's box. It measures every run of text painted on a chrome
surface in the final frame, and the rows of each closed menu-bar menu at
the size the menu opens at, so a run that never opens a menu still
checks them. Inert items and shortcuts are not measured.

`sdlhost.surface_text_contrast` is the measurement:

```odin
surface_text_contrast :: proc(
    h: ^Host, surf: dagda.Surface, text: dagda.Color,
    size: dagda.Size,        // the surface rectangle, logical points
    text_bounds: dagda.Rect, // the text box, from the rectangle's top-left
    backdrop: dagda.Color = {0, 0, 0, 255}, // under translucent pixels
    scale: f32 = 1,          // device pixels per point
) -> (worst: f64, worst_pixel: dagda.Color, ok: bool)
```

### Example and tests

`examples/chrome-surfaces` has a gradient bar, a tiled paper popup with a
bevel and its own shadow, and a bevelled gradient highlight. `--surfaces
none` paints the same palette flat, and `-define:CHROME_LOW_CONTRAST=true`
darkens the texture so `dagda verify` fails.

```sh
./scripts/odin.sh build examples/chrome-surfaces -collection:dagda=. -out:build/chrome-surfaces
./build/chrome-surfaces
SDL_VIDEODRIVER=dummy python3 examples/chrome-surfaces/tests/e2e_chrome_surfaces.py
```

The e2e test captures an open menu with its submenu, a dropdown list, the
colour picker, a tooltip, KeyTips and the command palette at 1× (and 2×
on a high-density display), checks the surface pixels, the driver report
and the audit's contrast, that `--surfaces none` and high contrast paint
flat, GPU parity in the surface regions, and that `dagda verify` fails
the low-contrast build. `dagda/sdlhost/chrome_surface_test.odin` checks
the pixels at 1× and 2× on the software renderer, high contrast, the
shadow rule, the driver report, the audit and `surface_text_contrast`.

## System title bar colours (#449)

The system title bar is drawn by the OS, not by Dagda, so on Windows it
shows in the system's colour whatever the app's theme. Three `App.palette`
fields colour it to match:

```odin
palette.title_bar        = dagda.Color{0x1E, 0x22, 0x2A, 255} // the bar
palette.title_bar_text   = dagda.Color{0xE6, 0xE6, 0xE6, 255} // optional
palette.title_bar_border = dagda.Color{0x1E, 0x22, 0x2A, 255} // optional
```

- **Windows 11:** the bar, title and 1-pixel border take the colours
  (`DWMWA_CAPTION_COLOR`, `DWMWA_TEXT_COLOR`, `DWMWA_BORDER_COLOR`). Dark
  mode (`DWMWA_USE_IMMERSIVE_DARK_MODE`) follows the bar's lightness, so
  the minimize, maximize and close glyphs stay readable.
- **Windows 10:** no caption colours; dark mode still follows the bar.
- **macOS:** with `title_bar` set, the window's appearance follows the
  bar's lightness and the bar shows `title_bar` (a transparent title bar
  over the window's background colour). Text and border colours do not
  apply, so without `title_bar` the window is left alone.
- **Linux:** the desktop draws the title bar; nothing changes.

`title_bar_text` defaults to white on a dark bar and black on a light one.
While all three fields are nil the title bar is never touched, so existing
apps look exactly as before. A theme switch that rewrites the palette and
requests a rebuild (as `examples/themed-chrome` does in tokens mode, on
`on_appearance`) restyles the bar at the next frame; setting the fields back
to nil restores the system look (on Windows, dark mode goes back to the
system theme). A window whose palette sets title bar colours is created
hidden and shown once they are applied, after the system scheme is known,
so it does not flash the system colour.

Windows also resets dark mode itself: on a theme or accent colour change,
SDL sets it back from the system theme, with no event when Dagda's own
appearance is unchanged. The window puts the app's dark mode back straight
after.

`title-bar-color` on `--control-stdin` reports the wanted colours
(`want=`, `want_text=`, `want_border=`, `want_dark=`) and what the window
has now, read when asked (`caption=`, `text=`, `border=`, `dark=`): a value
read back, `?` accepted but not readable (DWM does not read back caption,
text or border colours, and macOS values are reported this way), `x`
refused (Windows 10 has no caption colours) or `-` not asked. Dark mode
reads back on Windows. `examples/themed-chrome/tests/e2e_title_bar_color.py`
checks this, including a live light-to-dark switch and, on a Windows
desktop, that dark mode survives SDL's reset.

For a title bar the app draws itself, with its own controls in it, see #448.

## Limits

- **Tooltips** keep their built-in colours (a tooltip takes the chrome text and border colours only while a popup surface paints it). **Scrollbars** (#340) follow `Palette.scrollbar_track`, `scrollbar_thumb` and `scrollbar_thumb_active`, deriving from `field_background` / `chrome_surface`, `chrome_border` / `label_border` and `accent` when nil, and `controls.palette_of` fills them from `surface_sunken`, `border_strong` and `accent`. With no palette and a dark or headless appearance, scrollbars keep their original dark colours.
- The system accent colour is not used. The built-in light chrome uses a fixed blue, the dark set its original colours. An app that wants the system accent can set `accent` from `system_appearance().accent`.
- Disabled menu items and dropdown options keep a derived inert colour. Disabled buttons and triggers can be styled with `Button_Style.disabled_*` and `Palette.button_disabled_*` ([Disabled buttons](disabled-buttons.md)); `dagda/controls` tokens do not set them yet.
