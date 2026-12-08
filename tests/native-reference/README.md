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

Reference run: [Native visual references
48148509242](https://github.com/dagda-framework/dagda/actions/runs/48148509242)
(head `d5ef71b`) —
[macOS artifact](https://github.com/dagda-framework/dagda/actions/runs/48148509242/artifacts/16210680780),
[Windows artifact](https://github.com/dagda-framework/dagda/actions/runs/48148509242/artifacts/16209442226).
All four pairs (counter + open menu, both OSes) were visually confirmed
from that run: opaque Aqua window with a readable "0", correct
enabled/disabled menu items, and both platforms sampling the native
button face exactly. Values below come from those artifacts; update
them from the latest run, never from memory. Both comparisons are
pinned light↔light (`DAGDA_APPEARANCE_SCHEME=light` for Dagda; native
light appearance), because neither runner would render the native dark
appearance (see the first row of each table).

### macOS (confirmed light↔light in run 48148509242, head `d5ef71b`)

| Aspect | Native (AppKit, Aqua) | Dagda | Status |
|---|---|---|---|
| Button face | RGB 255,255,255 (both edge samples) | RGB 255,255,255 (both edge samples) | **aligned, measured** |
| Button height | 32.0 pt stock (`sizeToFit`) | 40 (app layout) | **accepted**: height is the app's layout, not a host default |
| Button/label font | `.AppleSystemUIFont` 13 pt (measured) | FreeType; drawn size not instrumented, visibly larger in the capture | **accepted for v0.16.0** (release decision); refinement, if any, is a separate issue |
| Menu font / bar | 13 pt / bar height 24 (measured) | menu text 15 px (`MENU_FONT_PX`) | **accepted for v0.16.0** (release decision); refinement, if any, is a separate issue |
| Menu items | Stamp/Mark enabled, Locked disabled (after the fixture auto-enable fix) | Stamp/Mark enabled, Locked disabled | aligned |
| Focus ring | system blue (native look) | `{0,122,255}` configured in `platform_palette.odin` | colour **configured, not evidenced**: no focused capture in this round; shape differs (two square rects, no glow) — **accepted** |
| Font rasterization | CoreText | FreeType | **accepted** for this round |

Fixture state in the measured run (`d5ef71b` already contains these
fixes; earlier runs found them): the counter PNG is flattened over
`NSColor.windowBackgroundColor` (it was mostly transparent, composing
to black and hiding the label), menus set `autoenablesItems=NO` with
explicit enabled states, and both sides capture light.

### Windows (confirmed light↔light in run 48148509242, head `d5ef71b`)

| Aspect | Native (Win32) | Dagda | Status |
|---|---|---|---|
| Button face | RGB 240,240,240 (both edge samples) | RGB 240,240,240 (both edge samples) | **aligned, measured** (light). Classic controls also rendered 240 under a dark registry (run 48146611332) while Dagda's dark row was 45 — the classic/dark limitation below |
| Button height | captured 40 with `ideal_size_ok: false`: `BCM_GETIDEALSIZE` returned nothing (no comctl32 v6 in the fixture), so this is the fixture's created height — **no stock height is claimed** | 40 (app layout) | **accepted**: height is the app's layout either way |
| Button font | MS Shell Dlg 8.2 pt (measured) | FreeType; drawn size not instrumented | **accepted for v0.16.0** (release decision); refinement, if any, is a separate issue |
| Menu | Segoe UI 9 pt, bar height 20 (measured), light popup, dark text | light chrome under the light comparison, 15 px text | aligned in structure (items, shortcuts right-aligned, disabled muted); font size is the metric-round item above |
| Focus visual | dotted rectangle inside the button (native look) | solid ring outside, colour configured in `platform_palette.odin` | **accepted**: closest solid approximation; colour **configured, not evidenced** (no focused capture this round) |
| Reference flavour | classic Win32 controls | dark row stays dark in a dark app | **accepted limitation (measured)**: matching classic stock under a dark app theme would mean light buttons on a dark sheet; Dagda keeps the dark neutral face. WinUI would need the Windows App SDK |

## Accepted differences (explicitly recorded for #171)

1. Button height: Dagda paints whatever the app's layout gives it
   (40 in the counter); the macOS stock height measured 32 pt. Layout
   is the app's business, not a host default.
2. Focus-ring shape: two square-cornered rects outside the control —
   no macOS glow, no Windows dotted interior rectangle. Ring *colours*
   are configured per platform but were not evidenced by a focused
   capture in this round.
3. Rasterization: FreeType on every platform vs CoreText/DirectWrite.
4. Windows dark scheme: classic Win32 stock stays light (measured 240
   under a dark registry); Dagda's dark row (45,45,45) deliberately
   stays dark on a dark sheet rather than imitating that.
5. Windows reference flavour: classic Win32 (the fixture needs no
   comctl32 v6 manifest, and consequently reports no stock button
   height); WinUI would need the Windows App SDK.
6. Font sizes and menu metrics: the measured native values (macOS
   13 pt text, 13 pt menu, bar 24; Windows MS Shell Dlg 8.2 pt,
   Segoe UI 9 pt menu, bar 20) differ from Dagda's drawn sizes (15 px
   menu text; label/button text not instrumented but visibly larger).
   **Accepted for v0.16.0** by release decision; any refinement is
   separate future work, not part of #171's close-out.

With 1–6, every observed difference for v0.16.0 is either fixed or
explicitly accepted, which closes #171's done-when for this round.

Not yet evidenced (do not claim): Retina/per-monitor-DPI metric
scaling, macOS default-button pulse, OS double-click interval honoured
by the host, dark-appearance side-by-sides on either platform (both
schemes' colour rows are unit-tested; only light was captured), and
Dagda's drawn text size in points (not instrumented).
