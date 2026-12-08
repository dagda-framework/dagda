# Native reference captures for #171

The issue's done-when asks for `examples/counter` and `examples/menu-bar`
captured side by side with a native app of the same layout on macOS and
Windows, with the differences listed and either fixed or accepted. This
directory holds the native half of that comparison:

- `macos/counter_reference.m` — stock AppKit: an `NSTextField` label over
  an `NSButton` ("Increment", rounded bezel, regular control size) in a
  360x180 window, using Dagda's content boxes (`label (16,42,328,48)`,
  button top at `y=98`, width 328; the button keeps its stock height).
  Prints button/label font name and size and the button's stock height
  as JSON; writes a PNG of the rendered content view.
- `windows/counter_reference.c` — stock Win32: a `STATIC` label over a
  `BUTTON` (`BS_PUSHBUTTON`, default GUI font) in a 360x180 client area,
  same boxes; the button is resized to its ideal stock height
  (`BCM_GETIDEALSIZE`) before capture. Prints font and height as JSON;
  writes a BMP via `PrintWindow`.
- `macos/menu_reference.m` / `windows/menu_reference.c` — the stock
  menu bars matching `examples/menu-bar`'s host menus (File: Stamp,
  Locked disabled, Mark; View: Flip; Edit: Trim), with the File menu
  opened and captured (AppKit popup via `CGWindowList`; Win32 popup
  `#32768` window via `PrintWindow`). Menu font, menu-bar height and
  the appearance rendered under are printed as JSON;
  `capture_ok`/`capture_ok_menu` say whether each pixel capture worked.
- `dagda_menu_capture.py` — the Dagda half: starts the menu-bar
  example built with `-define:MENUS=true` (the same opt-in as its
  host-menu acceptance test, so the capture exercises the host menu,
  not the fixture's hand-built buttons), clicks its File title through
  the control channel, and captures the running window with the menu
  open via `dagda-client`.
- `side_by_side.py` — composes Dagda's counter snap and the reference
  capture into one PNG and samples each button's face away from the
  label glyphs (inside left/right edges) into a summary JSON, so the
  difference list below cites measured values. `compose_pair.py` does
  the same plain composition for the open-menu captures.

The `Native visual references` workflow builds the fixtures and the
stock Dagda examples on `macos-15` and `windows-2025` runners and
uploads `native-visuals-macos` / `native-visuals-windows` artifacts
(reference captures, metrics, Dagda snaps, side-by-sides, summary).
Both jobs pin the **light** colour scheme (native light appearance;
`DAGDA_APPEARANCE_SCHEME=light` for Dagda) so the captures compare
matching schemes — neither runner would render the native dark
appearance (measured; see the tables) — and every fixture records the
appearance it actually rendered under. The jobs also run the palette
unit tests on that OS under the headless dark scheme, so the
platform-default rows are exercised where they apply.
The fixtures are evidence tools, not product code and not a framework
comparison: each is the platform vendor's own stock control set.

## What Dagda changed (#171, this round)

Unstyled buttons and the focus ring now take per-platform default
colours in the host's base palette (`dagda/sdlhost/platform_palette.odin`):
neutral stock-style faces on macOS and Windows instead of the
accent-blue-everywhere legacy look, with the macOS system-blue focus
ring. An explicit `App.palette` or `Button_Style` still wins; platforms
without a stock row keep the historical colours byte-identically (all
Linux captures are unchanged, verified by before/after `--snap`
comparison on the counter and menu-bar).

## Observable differences (measured on CI artifacts)

Values come from the workflow artifacts named below; update them from
the latest run, never from memory. Both comparisons are pinned
light↔light (`DAGDA_APPEARANCE_SCHEME=light` for Dagda; native light
appearance), because neither runner would render the native dark
appearance (see the first row of each table).

### macOS (run 48146181622, head `603c527`; fixtures since fixed, see notes)

| Aspect | Native (AppKit, Aqua) | Dagda | Status |
|---|---|---|---|
| Button face | RGB 255,255,255 (both edge samples) | 63,63,66 in that run — Dagda captured dark against Aqua; light row is 255,255,255 | aligned once both light (re-measure next run) |
| Button height | 32.0 pt stock (`sizeToFit`) | 40 (app layout) | **accepted**: height is the app's layout, not a host default |
| Button/label font | `.AppleSystemUIFont` 13 pt | FreeType at Dagda's default size | open: metric round, not this PR |
| Menu font / bar | 13 pt / bar height 24 | menu text 15 px (`MENU_FONT_PX`) | open: metric round |
| Menu items | all shown disabled in that run | Stamp/Mark enabled, Locked disabled | fixture bug (auto-enable), fixed — not a native difference |
| Focus ring | system blue | system blue `{0,122,255}` | aligned in colour; shape differs (two square rects, no glow) — **accepted** |
| Font rasterization | CoreText | FreeType | **accepted** for this round |

Fixture fixes after that run: the counter PNG is flattened over
`NSColor.windowBackgroundColor` (it was mostly transparent, composing
to black and hiding the label), menus set `autoenablesItems=NO` with
explicit enabled states, and both sides capture light.

### Windows (run 48146611332, head `6a4c96f`, dark registry pinned)

| Aspect | Native (classic Win32) | Dagda | Status |
|---|---|---|---|
| Button face | RGB 240,240,240 despite the dark registry — classic controls ignore it | dark row 45,45,45 in that run; light row is 240,240,240 | aligned once both light (re-measure next run); dark-scheme divergence from classic stock is the measured limitation kept below |
| Button height | captured 40 (ideal-size API success unreported in that run; now reported as `ideal_size_ok`) | 40 (app layout) | **accepted**: app layout; native value is captured height only |
| Button font | MS Shell Dlg 8.2 pt | FreeType at Dagda's default size | open: metric round |
| Menu | Segoe UI 9 pt, bar height 20, light popup, dark text | dark chrome, 15 px text in that run | aligned in structure (items, shortcuts right-aligned, disabled muted); colours follow the scheme comparison above |
| Focus visual | dotted rectangle inside the button | solid ring outside | **accepted**: closest solid approximation |
| Reference flavour | classic Win32 controls | dark row stays dark in a dark app | **accepted limitation (measured)**: matching classic stock under a dark app theme would mean light buttons on a dark sheet; Dagda keeps the dark neutral face. WinUI would need the Windows App SDK |

Not yet evidenced (do not claim): Retina/per-monitor-DPI metric scaling,
macOS default-button pulse, OS double-click interval honoured by the
host, and light-appearance captures on either platform (the workflow
captures whatever scheme the runner reports; both schemes' colour rows
are unit-tested on Linux).
