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
Both jobs pin the **dark** colour scheme (`AppleInterfaceStyle Dark`;
`AppsUseLightTheme=0`) so native and Dagda (headless = dark) captures
compare matching schemes, and every fixture records the appearance it
actually rendered under. The jobs also run the palette unit tests on
that OS, so the platform-default rows are exercised where they apply.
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

## Observable differences (from the CI artifacts; fill in per run)

Measured by `side_by_side.py` on the workflow artifacts. Dagda's values
below are the platform row it now paints with; the reference values are
whatever the fixture measured on the runner — update this table from
the latest artifacts rather than from memory.

| Aspect | macOS reference (AppKit) | Dagda on macOS | Status |
|---|---|---|---|
| Button face / text | measured in artifact | white face, dark text | aligned |
| Button height | stock (JSON) vs Dagda 40 (app layout) | unchanged | **accepted**: height is the app's layout, not a host default |
| Focus ring | system blue | system blue `{0,122,255}` | aligned (shape differs: Dagda draws two square-cornered rects, no glow) |
| Font rasterization | CoreText | FreeType | **accepted** for this round |

| Aspect | Windows reference (Win32) | Dagda on Windows | Status |
|---|---|---|---|
| Button face / text | measured in artifact | light grey face, black text | aligned |
| Button height | stock (JSON) vs Dagda 40 (app layout) | unchanged | **accepted**: app layout |
| Focus visual | dotted rectangle inside the button | solid dark ring outside | **accepted**: closest solid approximation |
| Reference flavour | classic Win32 controls | — | **accepted**: WinUI would need the Windows App SDK; classic Win32 is the stock C-API control set |

Not yet evidenced (do not claim): Retina/per-monitor-DPI metric scaling,
macOS default-button pulse, OS double-click interval honoured by the
host, and light-appearance captures on either platform (the workflow
captures whatever scheme the runner reports; both schemes' colour rows
are unit-tested on Linux).
