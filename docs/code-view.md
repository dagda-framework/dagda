# Code view, syntax highlighting and diff mode

Issue #409. Dagda provides a pure-Odin incremental syntax highlighter and diff engine (`dagda/highlight`) and a virtualised read-only code and diff view (`dagda/codeview`) built on styled text spans ([styled-text.md](styled-text.md)), virtual lists, and selectable read-only labels ([label-selection.md](label-selection.md)).

## Architecture

- **`dagda/highlight`** (pure Odin, no SDL dependency, compiles for desktop and `js_wasm32`):
  - Table-driven per-line lexers carrying `Line_State` between lines for multi-line comments (including saturating nested `/* ... */` in Odin and Rust), raw/escaped template/triple-quoted strings, Rust `r#"..."#` raw strings, and CommonMark-compliant Markdown fenced code blocks.
  - Starter languages: **Odin**, **C** (`c`, `h`, `cpp`, `c++`), **Rust** (`rs`), **Go** (`golang`), **Python** (`py`), **JavaScript** (`js`, `jsx`), **TypeScript** (`ts`, `tsx`), **JSON** (`jsonc`), **TOML**, **YAML** (`yml`), **Shell** (`sh`, `bash`, `zsh`), **Markdown** (`md`), and **Diff** (`patch`).
  - Extensible via `highlight.Registry` + `highlight.register_language`. Unknown or blank language names fall back cleanly to plain text.
  - `highlight.Document`: line-indexed buffer with double-buffered per-line edit buffers and a retired buffer list freed on the next view build (`doc_begin_frame`) — keeping memory flat across repeated edits while guaranteeing strings borrowed by the on-screen frame are never overwritten or freed before rebuild — plus bounded-chunk lazy lexing (`doc_lex_chunk`) and O(1) incremental single-line re-lexing (`doc_edit_line`, `doc_append_line`) that stops as soon as the outgoing `Line_State` matches the cached state or `DEFAULT_EDIT_RELEX_BUDGET` (256 lines) is reached (pulling `lexed_to` back to stay lazy when a state change does not converge).
  - `highlight.Diff_Document`: linear-space Myers divide-and-conquer line diff (`diff_from_texts`, capped at `MYERS_MAX_D = 1024` with a clean fallback to a line-replace hunk, using ~16 KiB working memory) with collapsible unchanged regions and word-level intra-line diff spans (capped at `MAX_WORD_DIFF_BLOCK = 256` per contiguous block), plus a hunk-count-aware unified patch parser (`diff_from_unified`), projected into `.Unified` or `.Side_By_Side` rows with permanent stable IDs.
  - `highlight.Theme`: light, dark, and high-contrast token colours (`theme_light`, `theme_dark`), also exposed as `controls.Tokens.code`.
- **`dagda/codeview`** (canvas widget on top of `dagda/sdlhost`):
  - Monospace font via `App.text_families` and `default_monospace_family()` (probing Liberation Mono / DejaVu Sans Mono / Noto Sans Mono on Linux, Courier New / SFNSMono / Menlo / Monaco on macOS, Consolas / Courier New on Windows — registered in `App.font_families` so headless `--snap` runs use the monospace face too).
  - Optional line-number gutter clipped inside a separate zero-scroll container that stays pinned horizontally while code scrolls sideways and forwards wheel events directly to `code.view` via `Scroll_Container.wheel_target`.
  - Soft wrap (variable-height virtual list with lazy `measure_row`) or horizontal scroll (fixed-height virtual list), virtualised for 100,000+ line files. Cold jumps advance the lexer in bounded `LEX_LINES_PER_FRAME` (4,096-line) chunks, painting not-yet-lexed lines plain briefly and repainting automatically via a host timer once the frontier catches up.
  - Current-line highlight band spanning both gutter and code; clicking a gutter line number or invoking `activate` on `code.gutter.line` through the driver reaches `codeview.handle` (one handler, accurate in both wrap and horizontal-scroll modes).
  - Selection and copy via `App.selectable_text_targets` on `code.line` elements only — gutter line numbers and hunk banners are never selected or copied.
  - Collision-free per-view ID ranges checked on every frame, with semantic roles `code.view`, `code.line`, `code.gutter.line`, and `code.hunk`.

## Quick start

```odin
import "dagda:dagda"
import "dagda:dagda/codeview"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

target: codeview.Target
codeview.target_init(&target)
defer codeview.target_destroy(&target)

cv: codeview.Code_View
codeview.init(&cv, 1000, codeview.default_options(dark = true))
defer codeview.destroy(&cv)
codeview.set_code(&cv, "odin", source_text)

// In your canvas builder:
codeview.target_begin(&target)
codeview.emit(&cv, &target, {0, 0, 800, 600})
canvas := codeview.target_end(&target, {800, 600})

// In your action handler (sets current_line from gutter lines and expands
// collapsed diff regions via click or driver invoke):
if codeview.handle(&cv, id, action) { return true }

// Before sdlhost.run (composes with any tables already populated on app):
codeview.target_attach(&target, &app)
```

## Reserving element IDs (multiple views)

Each `Code_View` owns a contiguous `codeview.Id_Range` `[base, base + count)` for every internal element it emits (gutter chrome, `code.line`, `code.gutter.line`, `code.hunk`, and backgrounds):

- **Automatic disjoint ranges**: leaving `Options.id_range` zeroed acquires a 2²⁸-ID block (`268,435,456` IDs, `29,360,121` lines) in the high reserved namespace `[2^48, 2^49)` (within 53-bit IEEE-754 JSON-safe integers) from a process-wide mutex-guarded live range registry. Allocation starts at `slot = u64(id) & (2^20 - 1)` and linear-probes for a free slot that does not overlap any live view's range (automatic or explicit) and does not contain `id`. The assigned range stays fixed for the view's entire lifetime and is released by `codeview.destroy(&cv)`. Even view IDs that share their low 20 bits (such as `5` and `5 + 2^20`) therefore receive disjoint ranges and never collide.
- **Explicit ranges**: pass `opts.id_range = codeview.id_range_for_slot(slot)` or `codeview.Id_Range{base = ..., count = ...}` (minimum `MIN_ID_RANGE_SIZE = 65536`).
- **Hard collision refusal (every build)**: `Target` records every `Code_View` emitted during a frame and checks `id_ranges_overlap`, duplicate root `view_id`, self-containment (`id_range_contains(r, view_id)`), and minimum size (`r.count >= MIN_ID_RANGE_SIZE`) on every `emit`. If a collision or invalid range is detected (including if the automatic registry's 4,096 concurrent live-view limit is reached), `emit` refuses to emit any elements for the colliding view, sets `target.id_collision = true`, and logs an error to `stderr` in every build. Duplicate element IDs are never emitted.
- **Capacity formula and overflow enforcement**: an `Id_Range` of size `count` (`>= 65,536`) is partitioned deterministically (queryable via `codeview.id_range_capacity(r)`):
  ```text
  chrome   = 64                                  // [base, base + 64)
  usable   = count - 64
  hunk_ids = max((usable / 8) & ~7, 256)         // [hunk_base, line_base), 4 IDs per slot
  line_ids = usable - hunk_ids                   // [line_base, base + count), 8 IDs per line
  hunks    = hunk_ids / 8                        // odd 4-ID slots (File_Header / Hunk_Header banners)
  regions  = hunk_ids / 8                        // even 4-ID slots (expandable collapsed regions)
  lines    = line_ids / 8                        // 8-ID slots (code lines or diff line entries)
  ```
  - `MIN_ID_RANGE_SIZE` (`65,536`): `64` chrome, `1,023` hunks, `1,023` collapsed regions, `7,161` lines.
  - `DEFAULT_ID_RANGE_SIZE` (`2^28 = 268,435,456`): `64` chrome, `4,194,303` hunks, `4,194,303` collapsed regions, `29,360,121` lines.
  - On every `emit`, `Code_View` checks actual line, hunk, and collapsed-region counts against these capacities. If any count exceeds capacity, `cv.id_range_overflow` and `target.id_range_overflow` are set to `true` and an error is logged in every build. Out-of-range ID queries (`line_id`, `gutter_line_id`, `hunk_id`) return `0`, and `emit` refuses to emit per-line/per-hunk elements that do not fit (rendering a single in-range chrome-ID `code.overflow` notice instead), so an oversized file never spills into an adjacent view's ID range.

## Target table composition and capacities

- **Composing with your own `App` tables**: populate your own `app.graphics`, `app.label_styles`, `app.button_styles`, `app.styled_texts`, `app.text_families`, `app.selectable_text_targets`, `app.wrap_text_targets`, `app.scroll_containers`, and `app.font_families` *before* calling `codeview.target_attach(&target, &app)`. `target_attach` enlarges `Target`'s backing buffers to hold both your tables and the code view, composes `app.font_families` (preserving your fonts alongside `DEFAULT_MONO_FAMILY`), and `target_end` copies your live entries into the combined tables every frame. Use `target_append_elements(&target, my_elements[:])` if you build your own `Canvas_Element` array.
- **Growth and overflow**: `elements`, `spans`, `child_ids`, and formatted text chunks grow automatically even after `target_attach`, so syntax highlighting spans are never silently dropped. The 8 host-borrowed `App` tables cannot relocate after `sdlhost.run` starts, so `DEFAULT_TARGET_CAPACITY` is sized for worst-case 160-row side-by-side diffs plus app chrome; if an app with multiple views needs larger fixed tables, pass a larger `Target_Capacity` to `target_init`. Exhausting an attached table sets `target.overflow = true`, records `target.overflow_table`, and logs once in development builds.

## Adding a custom language

```odin
reg: highlight.Registry
defer highlight.registry_destroy(&reg)

kw := [?]string{"select", "from", "where", "order", "by"}
aliases := [?]string{"sqlite"}
highlight.register_language(&reg, highlight.Language{
	name                   = "sql",
	aliases                = aliases[:],
	profile                = .Generic,
	line_comment           = "--",
	strings                = {.Single_Quoted},
	case_insensitive_words = true,
	keywords               = kw[:],
})

opts := codeview.default_options(dark = true)
opts.registry = &reg
```

## Diff mode and large-file threading

Pass either two source texts or a unified patch:

```odin
// Two texts: computes linear-space Myers line diff, collapses unchanged regions,
// and highlights word-level changes inside modified lines.
codeview.set_diff_texts(&cv, "odin", old_src, new_src, context_lines = 3)

// Or parse an existing unified diff patch (tracking hunk counts & git preambles):
codeview.set_unified_diff(&cv, "odin", patch_text)

// Switch between unified and side-by-side layouts:
codeview.set_diff_layout(&cv, .Side_By_Side)
```

Collapsed regions are emitted as `.Button` elements with role `code.hunk` and permanent stable IDs. Clicking the banner or calling `invoke <id> activate` through the driver reaches `codeview.handle`, expanding the unchanged lines in place.

**Large diffs off the host thread**: `diff_from_texts` bounds working memory to ~16 KiB via linear-space Myers (`MYERS_MAX_D = 1024`, falling back to a single line-replace hunk above that edit distance) and skips intra-line word diffs on contiguous rewrite blocks larger than `MAX_WORD_DIFF_BLOCK = 256` lines. For very large files (tens of thousands of lines), lexing both full texts still takes several milliseconds, so compute `highlight.Diff_Document` on a worker thread (`dagda/highlight` has zero SDL dependencies), swap it in under your lock, and wake the window with `sdlhost.request_rebuild`.

## Embedding a highlighted block (for Markdown views, #408)

Two entry points take `(language, text)` so another view (such as a Markdown renderer) can embed fenced code blocks without managing a full scrollable `Code_View`:

1. **Canvas block widget (`dagda/codeview`)**:
   ```odin
   opts := codeview.default_block_options(dark = true)
   sz := codeview.measure_block("rust", snippet, max_width = 600, opts = opts)
   res := codeview.emit_block(&target, block_id, {x, y, sz.width, sz.height}, "rust", snippet, opts)
   ```
   Emits the rounded surface (`code.view`), optional language badge (`code.language`), optional non-selectable gutter line numbers, and selectable monospace `code.line` elements with syntax spans.

2. **Pure-Odin span data (`dagda/highlight`)**:
   ```odin
   blk := highlight.highlight_block("rust", snippet, tokens.code)
   defer highlight.highlighted_block_destroy(&blk)
   // Attach blk.spans directly to a dagda.Styled_Text_Entry on a single .Label.
   ```

## Theme tokens

`controls.tokens(scheme, scale, high_contrast)` populates `Tokens.code` (`highlight.Theme`) with light, dark, and high-contrast colours for every `Token_Kind`, code view chrome (`background`, `gutter_*`, `current_line`), and diff surfaces (`diff_add_bg`, `diff_add_word`, `diff_add_gutter`, `diff_remove_*`, `diff_hunk_*`, `diff_header_text`, `diff_empty_bg`).

## Driver roles and IDs

- **`code.view`**: the code view container and primary `Scroll_Container` (inspectable via `inspect code.view` and scrollable via `scroll` / `scroll-set` / `scroll-into-view`).
- **`code.line`**: each visible source or diff line (`.Label`, `"selectable": true`, permanent ID inside `cv.id_range`).
- **`code.gutter.line`**: line-number element in the gutter (never included in selection or copy; in Code mode, emitted as an activatable `.Button` covering the full wrapped row height so clicking or calling `invoke <id> activate` sets `current_line` through `codeview.handle`).
- **`code.hunk`**: each diff hunk header or expandable collapsed unchanged region (`.Button` with `"actions": ["activate"]` when expandable).

## Example, tests and benchmark

See [docs/benchmarks/code-view/README.md](benchmarks/code-view/README.md) for the 100,000-line frame budget (`p95 <= 16.67 ms` enforced in CI across `cold_jump`, `scroll`, `edit_1l`, and `edit_unclosed`).

```sh
# Unit tests (pure-Odin highlighter + codeview)
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/highlight -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/codeview -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true

# End-to-end acceptance test (1x & 2x, selection/copy, sticky gutter, gutter wheel, wrap gutter click, 100k lines, diff expand)
SDL_VIDEODRIVER=dummy DAGDA_DAMAGE_CHECK=1 python3 examples/code-view/tests/e2e_code_view.py

# 100,000-line cold-jump, scroll, 1-line edit and unclosed-comment edit benchmark
python3 benchmarks/code-view/measure.py --rows 100000 --samples 101 --max-p95-ms 16.67
```
