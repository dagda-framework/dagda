# gui-bench app for Dagda

`dagda-bench` is the Dagda app of [gui-bench](https://github.com/zortax/gui-bench)
(written against `09e4a1f`): the analytics workbench of the suite's spec
(`apps/shared/dashboard.rs`) and its virtual list, so Dagda runs under the same
harness, probes and pixel checks as the suite's other apps.

```sh
dagda-bench [--scenario app|list] [--rows N] [host flags...]
```

- `--scenario app` (the default): sidebar, top bar with search, live switch and
  spinner, export menu, metric cards, bar chart with a segmented control,
  status filters with a compare switch, and an orders table of `N` real rows;
  the Messages nav item shows `N` message cards with wrapping text. `N`
  defaults to 100.
- `--scenario list`: the order rows alone in Dagda's virtual list.
- The window is 1280x800 and titled `gui-bench app` or `gui-bench list`, with
  the application ID `gui-bench.dagda`.
- Every Dagda host flag still works (`--snap`, `--tree`, `--socket`,
  `--driver`, `--size WxH`, `--control-stdin`), so the app can be checked
  headlessly like any Dagda app.

The app is a canvas built with the component kit (`dagda/controls`) on every
rebuild, as `examples/kit` builds its window, with the kit's tokens set to the
spec's colours and metrics.

| Part | Dagda part |
|---|---|
| search input | `controls.field` (the host's single-line editor) |
| live and compare switches | `controls.toggle_switch` |
| status checkboxes | `controls.checkbox` |
| Day/Week/Month | `controls.segmented` |
| Export, Reset, Apply | `controls.button` (`.Primary`, `.Standard`) |
| export menu | the host popover (`App.popovers`, `.Point` anchor) |
| content scroll | `controls.scroll_begin` / `scroll_end` (a host scroll container) |
| virtual list | `Scroll_Container` with a `Virtual_List_Spec` and `sdlhost.scroll_visible_rows` |
| live timer | `sdlhost.set_interval(100)` |
| wrapping text | `App.wrap_text_targets`, measured with `sdlhost.measure_text_metrics` |
| hover colours | `Graphic.state_of` / `hover_fill`: painted at draw time, no rebuild |

## Build

From the root of this repository, with SDL3 and FreeType installed
([docs/first-app.md](../../docs/first-app.md#prerequisites)):

```sh
bash scripts/setup-odin.sh
mkdir -p build
./scripts/odin.sh build benchmarks/gui-bench-app -collection:dagda=. -o:speed -out:build/dagda-bench
```

Check it headlessly. This needs `build/dagda-client`
(`./scripts/odin.sh build examples/dagda-client -collection:dagda=. -out:build/dagda-client`):

```sh
SDL_VIDEODRIVER=dummy ./build/dagda-bench --scenario app --rows 30 --snap build/app30.png --tree build/app30.json
python3 benchmarks/gui-bench-app/check.py --rows 30
python3 benchmarks/gui-bench-app/check.py --rows 3000 --list-rows 10000
```

`check.py` reads the pixels of the runner's layout check
(`runner/src/dashboard.rs`), then sends every probe of the suite as real
pointer and key input through the driver (`input` op): nav and row hover,
compare, filter, sort, menu, search, segments, live, page switches and the
list's hover, sort and scroll. It checks the result with `inspect` and the
pixels of `capture`, and writes the screenshots to `build/gui-bench-check/`.

## Add it to a gui-bench checkout

[`gui-bench-dagda.patch`](gui-bench-dagda.patch) adds a `dagda` entry to
`runner/src/frameworks.rs` and `build-dagda` / `build-min-dagda` recipes to the
justfile. The recipes build this app with Dagda's pinned compiler into
`apps/dagda/target/release/dagda-bench`, where the runner looks for
`<app>-bench`, and write `apps/dagda/Cargo.lock`, a stub that the runner's
`Framework::version` reads to record the Dagda revision in `run.json`.

```sh
cd gui-bench
git apply /path/to/dagda/benchmarks/gui-bench-app/gui-bench-dagda.patch
# A Dagda checkout on the branch with this app, at ../dagda or named by DAGDA:
DAGDA=/path/to/dagda just build-dagda
cd runner && cargo build --release && cd ..
SDL_VIDEODRIVER=wayland just run --frameworks dagda,iced,gpui-kit
```

The entry runs only by name (`default: false`, `full: false`); set both to
`true` to put Dagda in the default matrix. `just build` and `just build-min`
also build it when the Dagda checkout exists.

To use a binary built elsewhere, copy it to `apps/dagda/target/release/dagda-bench`.
Without `apps/dagda/Cargo.lock`, `run.json` lists no Dagda version.

### Wayland

fakeland is a Wayland compositor and `just run` unsets `DISPLAY`. When
`WAYLAND_DISPLAY` is set and `SDL_VIDEODRIVER` is not, the app asks SDL for
the Wayland driver itself. `SDL_VIDEODRIVER=wayland` does the same explicitly,
and the runner's apps inherit its environment. The app also turns off SDL's
libdecor client-side decorations (unless `SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR` is
set), so the content starts at the top of the window like the suite's other
undecorated apps.

## Parts built by hand

These are the entries for `run.json` (`builds.dagda.flags`); only the first
one is flagged in `frameworks.rs`.

| Part | Flag | What the app does, and why |
|---|---|---|
| spinner | `spinner` | Dagda has no repeating animation and transitions do not animate rotation. While live is on, `App.on_present` calls `request_rebuild` after every presented frame, and the rebuild sets an `Element_Rotation` from `host_now_ms`, so the square turns at the display's rate. Every spinner frame rebuilds the whole canvas. |
| row and nav hover | – | Shapes take no pointer state of their own. Each order row and nav item ends with a transparent button over the whole item; its background shape follows that button's hover through `Graphic.state_of`, as the kit's checkbox box follows its row. Hover needs no rebuild. |
| AMOUNT title, nav items, menu items | – | Buttons styled from `controls.button_face(.Quiet)` with transparent faces, so they look like the spec's text. |
| table header | – | No per-corner radius: a rectangle with radius 12 under a square one rounds only the header's top corners. The chart bars round all four corners, which the spec allows. |
| message lines | – | The host's line height for 14 px text is 19 (`ceil(14 * 1.35)`). An `App.paragraph_spacings` entry per message body sets 20/19, so lines are `MESSAGE_LINE` apart. A top-aligned label keeps 12 pt above its first line, so each body's rect starts 12 pt higher. |
| pill widths | – | Measured with `sdlhost.measure_text` (12 px semibold plus padding). The four status widths are measured once, in the first build. |

## Deviations from the spec

- **Switch and checkbox size.** The kit's switch is 34x20 with a 16 px knob
  (spec 40x22, 18 px knob), right-aligned in the spec's box, so the live
  track spans x 982..1016 and the compare track 1202..1236. The kit's
  checkbox box is 17 px (spec 18) and its label starts at x 967 (spec 968).
  An unchecked box is `INPUT_BG` rather than white. The probes' click points
  fall on both.
- **Menu corners.** The host popover paints a square panel (white, a 1 px
  `RULE` border, the card shadow from `Palette.popup_shadow`). The spec asks
  for radius 8.
- **Menu items** are buttons in the popover's content, not its `items` list.
  The list would highlight the first item as soon as the menu opens; the spec
  tints an item only under the pointer.
- **Clipping.** Dagda clips only scroll containers. In a narrow window the
  sparklines and chart bars that no longer fit their card paint beside it,
  inside the content's scroll clip.
- **Scrollbar.** Dagda's default overlay scrollbar shows at the right edge of
  the content and the list (rule 3 of IDIOMS.md: defaults).
- The top bar's controls keep their distance to the right edge. In a window
  too narrow for that they follow the page title and run off the right edge,
  as a flex row does. The user block of the sidebar is pushed below the last
  nav item in a window shorter than 552 px.

## Known Dagda defects the app does not work around

- **Wrap targets and paragraph spacings cost O(entries × elements) on every
  rebuild.** `styled_text.odin` resolves each `App.wrap_text_targets` and each
  `App.paragraph_spacings` entry with `dagda.find`, a linear scan over
  `frame.elements`, even where no element has the ID. The tables are borrowed
  with a fixed length, so the app lists all `N` message bodies on every page.
  With 3,000 rows (36,185 elements on the overview) each table adds about 55 ms
  to every rebuild of every page. Live mode measured 121 ms per frame with
  both tables, 70 ms with one and 14 ms with neither (macOS, software
  renderer). Filling the tables with unused IDs did not help. Every click and
  key response at 1,000 and 3,000 rows carries this cost.
- **A top-aligned wrapped label moves as it crosses the window edge.**
  `text_edit_visible_rect` clips the label to the window before the 12 pt top
  padding is computed, so the message card at the bottom of the window draws
  its body over its author line until the card is fully in view.

## Measured on the build machine (not gui-bench numbers)

Measured on macOS on an Apple-silicon MacBook Air, `-o:speed`, with
`SDL_VIDEODRIVER=dummy` (SDL's software renderer, which repaints the whole
window every frame). These numbers only show the trends; the suite's runs
under fakeland are the real numbers.

| Scenario | Process to driver socket | Resident memory | First frame (perf op) |
|---|---|---|---|
| app, 30 rows | 44 ms | 36 MB (43 MB after the probes) | – |
| app, 3,000 rows | 160 ms | 100 MB (110 MB after the probes) | 7.3 ms: build 1.1, resolve 0.4, draw 5.4 |
| list, 10,000 rows | 44 ms | 28 MB | – |
| list, 1,000,000 rows | 41 ms | 35 MB (45 MB after scrolling) | – |

`--snap` of the 3,000-row app (start, first frame, PNG, exit) takes 0.28 s.
At 3,000 rows a hover is a paint-only frame (no rebuild): about 7 to 11 ms of
full-window software drawing.

## Files

- `main.odin`: the command line and the window.
- `spec.odin`: the spec's geometry, colours, texts and data functions.
- `dashboard.odin`: the `app` scenario.
- `list.odin`: the `list` scenario.
- `check.py`: the headless check.
- `gui-bench-dagda.patch`: the runner and justfile entries for gui-bench.
