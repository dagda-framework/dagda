# Verify an app in one command: `dagda verify`

A green test proves the one window size, theme and text size it ran at.
`dagda verify` checks the rest in one run, so an agent (or a person) does
not stop at the first green test:

```sh
./scripts/odin.sh build tools/dagda -collection:dagda=. -out:build/dagda
build/dagda verify examples/paragraph-interleaving
```

In one run it:

1. **builds** the app with Dagda's pinned compiler, and stops on a build
   error (the compiler's output is in the report and `build.log`);
2. **runs** the app's first frame (`launch`) and **every authored test
   script**: each `.dtest` under `tests/`, and each `.json` in a `scripts`
   directory under `tests/` ([scripts](scripts.md)). For a project with a
   `dagda.json`, both the project's `tests/` and the package's own are
   searched;
3. does that in **light and dark appearance, at several window widths, and
   at normal and the largest supported text scale** (4.0): by default 2 × 3 ×
   2 = 12 configurations per test;
4. checks **the frame each run ends on**: every interactive element has a
   platform accessibility role and name, no text is clipped or
   overflows the box it is painted in, and highlighted text is readable on
   its highlight;
5. writes **one report**: `report.json`, a short `summary.txt` (also printed),
   and the capture, tree and audit of every run, linked from both.

Exit 0 when every run passed and nothing was found, 1 otherwise (a build
error, a failed test, a problem, or a report that could not be written), 2
for bad arguments.

## Options

| Option | Meaning |
| --- | --- |
| `DIR` | the app's package directory, or a project with `dagda.json` (default `.`) |
| `--out DIR` | parent of the report directory (default `build/verify/NAME`) |
| `--define NAME=VALUE` | passed to the compiler as `-define:NAME=VALUE` (repeatable) |
| `--script FILE` | run only these scripts (repeatable) |
| `--widths LIST` | comma-separated window widths; `app` is the app's own width (default `360,app,1280`). The height is always the app's own. |
| `--schemes LIST` | `light,dark` (default both) |
| `--text-scales LIST` | default `1,4`: normal and `dagda.APPEARANCE_MAX_TEXT_SCALE` |
| `--skins LIST` | comma-separated [skins](skins.md) to run (default: every skin the app registers; an app without skins runs once) |
| `--no-source-locations` | build without `-define:DAGDA_SOURCE_LOCATIONS=true` (below) |
| `--allow-clipped ROLE` | text in elements with this role is clipped on purpose (repeatable) |
| `--timeout SECONDS` | per run (default 60); a run that takes longer is killed and fails |
| `--dagda PATH` | the Dagda checkout (default `DAGDA_ROOT`, `dagda.json`, or the checkout `dagda` was built in) |
| `--json` | print one JSON object on stdout: `{"ok":…,"command":"verify","app":null,"result":REPORT}`, plus `"error"` (`Build_Failed`, `Verify_Failed`, `Write_Failed`, `Run_Failed`, …) when not ok |

## How each run works

Verify captures at **1× backing density**. Each logical window point
corresponds to one PNG pixel. The configuration's `pixel_density` and the
tree's `scale` record this. `--text-scales` changes text layout independently.

Each run starts the built app in its own directory with
`SDL_VIDEODRIVER=dummy`, `SDL_RENDER_DRIVER=software`,
`DAGDA_APPEARANCE_SCHEME` and `DAGDA_APPEARANCE_TEXT_SCALE`
([appearance](appearance.md)), and:

```sh
APP --size WIDTHxHEIGHT --final-frame final [--script TEST]
```

An app that registers [skins](skins.md) (#314) lists them in its first
frame's `audit.json`. Verify then runs every configuration once per skin,
with `DAGDA_SKIN` set to its name: 2 × 3 × 2 = 12 configurations per skin.
Each run directory starts with the skin (`flat-light-w360-t1`), and each
config in the report has `"skin"`. A run whose audit says it painted in
another skin fails with `run_error`. An app without skins keeps its
directory names and configs as before.

`--final-frame DIR` is a host option every app built on
`sdlhost.parse_cli_args` or `sdlhost.parse_cli_args_split` accepts. Alone, it
is a headless run like `--snap`.
With `--script`, it writes once the script has finished, whether it passed or
failed. Apps that also take their own positional arguments or flags (such as a
document path) should use `sdlhost.parse_cli_args_split(os.args[1:])` to obtain
validated `Run_Options` and the remaining app arguments in one call, or
`sdlhost.app_args(os.args[1:])` to strip host flags only (see
`examples/app-args`). Host CLI flags like `--size WxH` and `--final-frame DIR`
are stripped without being mistaken for app arguments; appearance scheme and
text scale overrides (`DAGDA_APPEARANCE_SCHEME`, `DAGDA_APPEARANCE_TEXT_SCALE`)
are passed via environment variables rather than host CLI flags. Either way it
writes three files for the frame the run ends on:

| File | What |
| --- | --- |
| `frame.png` | the window, as `capture` returns it ([capture](capture.md)) |
| `tree.json` | the driver tree, as `tree` returns it |
| `audit.json` | the appearance the app actually ran with, the script's progress (`steps`, `completed`, `passed`), and per element its accessibility `role`, `name`, `interactive` and `states`, and `text_fit`: where its text is laid out, the box it can be seen in, and how far it reaches past each side; for styled text with highlights (#291), `highlights`: each painted piece's bytes, text and background colour as they meet on screen, their `contrast` and the `required` ratio; and, when a chrome surface paints (#313), `chrome_text`: each run of text on it with its `surface`, `role`, `text`, `bounds`, `surface_bounds`, `open`, the worst `background` pixel, `contrast` and `required` |

A run **passes** only when the app exits 0, all three files are there,
the two JSON files parse, `frame.png` decodes completely (every chunk, the
image data and the end marker) at exactly the tree's `pixels` size, and, for
a script, the audit says every step ran and passed. An app
that exits 0 in the middle of its script (or never writes its final frame)
fails with `run_error`. A failing script also leaves its
`NAME.failure.png` ([scripts](scripts.md#portable-tests-dtest)), which the
report links instead.

## The checks

| `check` | Fails when |
| --- | --- |
| `test_failed` | a script step failed; `message` is the app's own failure lines (file, line, step, expected and found) |
| `run_error` | the app crashed, timed out, refused the script, or exited without finishing it |
| `accessibility_name` | an interactive element (one that activates, toggles, is editable or focusable), or a menu or menu item, has an empty accessible name |
| `accessibility_role` | an interactive element is exposed with a non-interactive role (`label`) |
| `text_overflow` | an element's text reaches past its own box by more than 0.5 points: painted past the edge, or cut off by the label's interior clip |
| `text_clipped` | the text fits its box, but the window, the canvas edge, a zoom region or a scroll viewport cuts it (`clipped_by` says which) |
| `text_unverified` | the host cannot measure this text (rotated labels), so it is not assumed to fit |
| `text_contrast` | highlighted text (a `Text_Style.background`, [styled-text.md](styled-text.md#highlights-background-colour)) is below WCAG AA contrast on its highlight: 4.5:1, or 3:1 for large text (24 points, or 18.66 bold). Each `seen` entry has the worst piece's `contrast`, `required`, `start` and `end` |
| `text_contrast` (chrome) | text the host paints on a chrome surface (`Palette.chrome_*_surface`, [host-chrome.md](host-chrome.md#contrast)) is below 4.5:1 against some pixel of the surface under it, after the bevel and with images as drawn. Closed menu-bar menus are measured at the size they open at. `seen` has `contrast` and `required` |
| `skin_contrast` | a [skin's](skins.md) `text` or `text_muted` token is below 4.5:1 on some pixel of a surface role's surface under its text box (`surface_text_contrast`, #313). The finding has `"skin":{"name","role","text_token"}` and `"element":null`; each `seen` entry has `contrast`, `required`, `text` and `base` (the worst surface pixel) |

The host measures text with the same geometry it paints it with
(`label_draw`, `button_draw`, the editable field layouts and, for rich text,
`styled_text_layout_build` with every span's own size and weight). A label
reported as overflowing has glyphs that are cut off or spill out on screen,
and the capture shows it.

Problems found the same way in several configurations are one finding with
the configurations listed (`seen`), each with its capture and overflow.

### Where to fix it: source locations

verify builds the app privately, into its own report directory, with
`-define:DAGDA_SOURCE_LOCATIONS=true`. Elements the app declares through
#168's opt-in API (`dagda.annotate_canvas_element`, `annotate_element`,
`declare_element`, `declare_canvas_element`; see
[source-locations.md](source-locations.md)) then report where they were
declared. Each finding carries `source` (`{"file","line","column"}`) and
`declared_at` (`"file:line:column"`), and the summary prints it:

```sh
build/dagda verify examples/paragraph-interleaving --define VERIFY_CLIPPED_LABEL=true
```

```text
FAIL text_overflow  [launch]  note #6 "Edits from collaborators appear here as they arrive"
  text does not fit its box: it is cut off or paints past the edge
  declared at /path/to/dagda/examples/paragraph-interleaving/main.odin:98:24
```

Elements declared without the API have no `source`, and their findings say
nothing about where they are. To build without recording, pass
`--no-source-locations`. An explicit `--define DAGDA_SOURCE_LOCATIONS=false`
(or `=true`) is passed as given and wins over verify's default. This affects
only verify's own build: the app's normal and release builds keep their
default, without source locations.

### Intentional clipping is not a false positive

Not all text that does not fit is a defect. The verifier separates text that
must fit from text the app or host clips on purpose. It never reports the
second as a pass silently: it lists it under `exempt` with the reason and
the number of runs in which the text did not fit.

- **Editable fields and scroll viewports** (`intent: "scrolls"`). Text past
  a field's edge scrolls into view under the caret, and rows outside a
  scroll viewport scroll in, so nothing is lost.
- **Menu items** (`intent: "elides"`). The host shortens them with an
  ellipsis. Only their names are checked.
- **What the app declares** (`--allow-clipped ROLE`, `intent: "allowed"`).
  This covers a ticker, a truncated preview, or anything else clipped by
  design. Allowing a role is explicit and visible in the report, and covers
  that role only.

Text the host cannot measure is the opposite case: it is reported as
`text_unverified` until it is allowed, never treated as an all-clear.

The deliberately clipped label in `examples/paragraph-interleaving`
(`-define:VERIFY_CLIPPED_LABEL=true`, role `note`, declared through
`dagda.annotate_canvas_element`) shows both outcomes. Its
build fails verify with `text_overflow` in all 12 configurations: the note's
text is cut off at its own box's edge (an explicit label style clips a label
to its interior), which the capture shows. With
`--allow-clipped note` the same build passes and lists the note under
`exempt` with `clipped_runs` set. The normal build has no note and passes.

## The report

`--out` names a parent directory. Each verify creates a new directory in it,
`run-<UTC time>-<pid>`, with a single `mkdir` that fails if the path already
exists, and writes only inside that directory. Nothing already under `--out`
is deleted or overwritten, including other runs, symlinks and stray files.
Each report file is created new. If any required file (`report.json`,
`summary.txt`, `build.log`, a run's log) cannot be written, verify fails
with `Write_Failed` and names the file.

```
run-20261206-195012-4242/
  report.json  summary.txt  build.log  NAME (the app it built)
  runs/00-launch/light-w360-t1/{run.log, final/frame.png, final/tree.json, final/audit.json}
  runs/01-tests_portable_x.dtest/dark-w1280-t4/...
```

A run directory starts with the test's index, so two tests whose names slug
alike (`send now.dtest`, `send_now.dtest`) never share one. Paths in the
report are relative to its directory. `report.json` holds `ok`, `app`,
`build` (command, seconds, and the compiler output when it failed),
`tests`, `configs`, `runs` (per run: `ok`, `exit_code`, `capture`, `tree`,
`audit`, `failure_capture`, `message`), `findings`, `exempt`, `notes`,
`write_errors` and `counts`. Object IDs are exact over the whole `u64`
range.

## Limits

- **Text scale.** The host does not yet size the text it paints from the
  system text scale. Apps read it from `sdlhost.system_appearance()`. The
  large-text runs therefore catch text the app sizes itself. When no measured
  text changed size, the report says so in `notes`.
- **Final frame only.** Each test is checked where it ends. A label clipped
  only in the middle of a script is not seen unless a test ends there.
- **Rotated text** is not measured (`text_unverified`).
- **Contrast** is checked for highlighted text only: the text colour on
  its highlight, with a translucent highlight composited over the
  element's own fill (a gradient fill counts as its plain fill). Other text
  is not contrast-checked yet.
- Height is not varied, and the high-contrast setting and reduced motion
  are left at their defaults.

`tests/verify/verify_test.py` runs all of this in CI: the example in every
configuration, the deliberately clipped label failing and then allowed,
the fixture's early exit, a final capture damaged four ways after the app
wrote it, an unnamed button with an ID above 2^53, rich text
that does not fit, unreadable highlights in examples/find-highlights, a compile error, colliding test names, a `dagda.json`
project's root tests, and output that never touches existing files.
