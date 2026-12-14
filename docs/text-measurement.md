# Text Measurement

Dagda exposes a public text measurement API in `dagda/sdlhost` (`dagda/sdlhost/text_measure.odin`) so apps and layout containers can measure single lines and wrapped paragraphs before placing elements, with the exact same shaping, fallback fonts, bidirectional/RTL layout, wrapping, and paragraph-indent geometry that labels paint.

## API

All procedures are exported from `package sdlhost` and return measurements in **logical points** (canvas units inside a canvas builder, window points inside a view builder).

### Types

```odin
Text_Metrics :: struct {
	size:       dagda.Size, // width of the widest visual line (including indents) and total height
	line_count: int,        // number of visual lines (>= 1 on success, 0 on error)
	baseline:   f32,        // distance from the top of the first visual line to its baseline
}
```

### Host-builder procedures

Call these inside `App.view` or `App.canvas` builders on the host thread. They measure using the active host window's loaded `Font` (including registered `App.font_families` and platform fallbacks). Outside a builder they return `{}` / `ok = false`.

```odin
// Plain text: returns size (width of widest line, total block height).
measure_text :: proc(
	text: string,
	font_size: f32,
	max_width: f32 = 0,
	font_family: string = "",
) -> dagda.Size

// Plain text with line count and first-line baseline.
measure_text_metrics :: proc(
	text: string,
	font_size: f32,
	max_width: f32 = 0,
	font_family: string = "",
) -> (metrics: Text_Metrics, ok: bool)

// Styled text with inline spans, paragraph indents, optional tab stops, and optional wrapping.
measure_styled_text :: proc(
	text: string,
	font_size: f32,
	styled: dagda.Styled_Text_Entry = {},
	indents: []dagda.Paragraph_Indent = nil,
	max_width: f32 = 0,
	font_family: string = "",
	tabs: []dagda.Paragraph_Tabs = nil,
) -> (metrics: Text_Metrics, ok: bool)
```

`measure_canvas_element` and `layout_canvas` (`dagda/sdlhost/layout.odin`) reuse this same engine to measure `Canvas_Element` labels (adding `Label_Style.inset` or default label padding), so there is one measurement implementation across direct string measurement and element layout.

### Explicit-font procedures

When measuring outside a builder (for example in unit tests or on a worker thread with its own `Font`), pass an explicit `^sdlhost.Font`:

```odin
measure_text_with_font :: proc(
	font: ^Font,
	text: string,
	font_size: f32,
	max_width: f32 = 0,
	font_family: string = "",
) -> dagda.Size

measure_text_metrics_with_font :: proc(
	font: ^Font,
	text: string,
	font_size: f32,
	max_width: f32 = 0,
	font_family: string = "",
) -> (metrics: Text_Metrics, ok: bool)

measure_styled_text_with_font :: proc(
	font: ^Font,
	text: string,
	font_size: f32,
	styled: dagda.Styled_Text_Entry = {},
	indents: []dagda.Paragraph_Indent = nil,
	max_width: f32 = 0,
	font_family: string = "",
	tabs: []dagda.Paragraph_Tabs = nil,
) -> (metrics: Text_Metrics, ok: bool)
```

## Semantics

- **Wrapping (`max_width`).** Pass `max_width > 0` to soft-wrap paragraphs at UAX #14 line-break opportunities (on grapheme cluster boundaries) within `max_width` logical points, matching `App.wrap_text_targets`. Pass `0` (or any non-positive / non-finite value) to measure hard line breaks only.
- **Width.** The maximum horizontal extent across all visual lines. When paragraph indents apply, each line's extent includes its active start indent (`left + first_line` clamped to `>= 0` on a paragraph's first line, `left` on wrapped continuations; clamped to `max_width` when wrapping). If an unbreakable word exceeds `max_width`, `size.width` reports that word's actual painted width.
- **Height.** Total visual line height: `sum(math.ceil(line.max_px * 1.35))` across all visual lines — identical to `Styled_Text_Layout.total_height` and what `dagda verify` checks for styled and wrapped labels. Every line gets full line-box height so descenders are never clipped and a one-line paragraph has the same height whether `max_width` is `0` or wide enough not to wrap.
- **Line count and baseline.** `line_count` is the number of visual lines (`>= 1` for valid input; an empty string `""` has `width = 0`, `line_count = 1`, `height = math.ceil(font_size * 1.35)`). `baseline` is the distance from the top of the first visual line to its baseline (`max` ascender of the first line's runs), matching where `label_draw` and `styled_text_layout_draw` place the first line's baseline.
- **Styled spans and indents.** `styled.spans` are validated and sanitized identically to `App.styled_texts` (invalid, out-of-range, or mid-grapheme spans are ignored; background-only highlight spans do not affect layout or cache keys). `indents` and `tabs` are filtered by `styled.id`, so you can pass your `App.paragraph_indents` slice directly or pass ad-hoc zero-ID entries alongside a zero-ID `Styled_Text_Entry`.
- **Invalid inputs.** Non-positive or non-finite `font_size`, a `nil`/unloaded font, or calling host-builder procedures outside a builder returns `{}` / `ok = false`.

## Display Density and System Text Scale

- **Window density (1×, 2× HiDPI).** Labels are laid out in logical points and scaled to physical pixels only when rasterizing; logical measurements are identical at 1× and 2× display density.
- **System text scale.** Dagda labels paint at the logical `font_size` you declare in `Label_Style` and `Text_Style` spans (they do not implicitly multiply by `System_Appearance.text_scale`). Read `ts := sdlhost.system_appearance().text_scale`, scale your font sizes by `ts` (for example `px := 15 * ts`), and pass that same scaled `px` (and scaled span `font_size` values) to both `measure_text` / `measure_styled_text` and your label tables. Fractional scaled sizes (such as `15 * 1.5 = 22.5`) use the exact same rounding as painting.

## Sizing a Label Box from Measured Text

`measure_text` and `measure_styled_text` return the **text extent alone** (no box padding):

- **Plain boxless label (`inset = 0`, single line):** set `bounds = {x, y, math.ceil(m.size.width), m.size.height}` with `Label_Style{box = .None, inset = 0, font_size = px, align = .Left, valign = .Middle}`.
- **Plain multiline label (`\n`, `valign = .Top`):** `label_draw` adds 12pt vertical padding (`pad_y`), so set `height = m.size.height + 24`.
- **Wrapped or styled label (`App.wrap_text_targets` / `App.styled_texts`):** the host uses `LABEL_INSET` (16pt) horizontal padding and 12pt vertical padding on each side, so for an interior wrap width `wrap_w`, set:
  - `bounds.width = wrap_w + 2 * sdlhost.LABEL_INSET` (or `math.ceil(m.size.width) + 2 * sdlhost.LABEL_INSET` when unwrapped),
  - `bounds.height = m.size.height + 24`.

## Thread Safety

- **Host-builder procedures** (`measure_text`, `measure_text_metrics`, `measure_styled_text`, `measure_canvas_element`): **host-thread only**, inside `App.view` and `App.canvas` builders. Never call them from a worker thread — the host's `Font`, FreeType faces, shaper, and caches belong exclusively to the host thread.
- **Explicit-font procedures** (`measure_text_with_font`, `measure_text_metrics_with_font`, `measure_styled_text_with_font`, `measure_canvas_element_with_font`): **safe from a worker thread when that worker owns its own `sdlhost.Font`**. Initialize a separate `Font` on the worker (for example with `sdlhost.font_init_with_paths(&worker_font, font_path)` using `sdlhost.default_font_path()` captured on the host thread), measure on that worker, and call `sdlhost.font_destroy(&worker_font)` before exit. Do not share one `^sdlhost.Font` across threads without external synchronization.

## Caching and Cost

Results are cached inside `Font.measure_cache`, a bounded two-generation cache (2,048 entries per generation, up to 4,096 per kind) cleared automatically whenever faces change (`font_clear_metrics`) and freed on `font_destroy`. Apps that never call `measure_text*` allocate nothing and pay zero per-frame cost.

On cache hit, both plain and styled measurements perform **zero heap allocations**. Measuring 1,000 distinct wrapped rows (~3,000 visual lines) at `-o:speed` takes ~0.25 ms warm for plain rows and ~0.8 ms warm for styled rows (compared to ~120–135 ms cold).

## Example and Verification

See [examples/text-measurement](../examples/text-measurement/) for an app that lays out plain, wrapped, styled+indented, RTL, and emoji message bubbles using `measure_text`, `measure_text_metrics`, and `measure_styled_text`:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/text-measurement/tests/e2e_text_measurement.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/text-measurement/tests/e2e_text_measurement.py
```

Run the 1,000-row benchmark:

```sh
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/sdlhost -collection:dagda=. -o:speed \
  -define:DAGDA_TEXT_MEASURE_BENCH=true \
  -define:ODIN_TEST_NAMES=sdlhost.test_text_measure_benchmark_1000_wrapped_rows
```
