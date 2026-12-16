# Code view, syntax highlighting and diff mode

Issue #409. Dagda provides a pure-Odin incremental syntax highlighter and diff engine (`dagda/highlight`) and a virtualised read-only code and diff view (`dagda/codeview`) built on styled text spans ([styled-text.md](styled-text.md)), virtual lists, and selectable read-only labels ([label-selection.md](label-selection.md)).

## Architecture

- **`dagda/highlight`** (pure Odin, no SDL dependency, compiles for desktop and `js_wasm32`):
  - Table-driven per-line lexers carrying `Line_State` between lines for multi-line comments (including nested `/* ... */` in Odin and Rust), raw/template/triple-quoted strings, Rust `r#"..."#` raw strings, and Markdown fenced code blocks.
  - Starter languages: **Odin**, **C** (`c`, `h`, `cpp`, `c++`), **Rust** (`rs`), **Go** (`golang`), **Python** (`py`), **JavaScript** (`js`, `jsx`), **TypeScript** (`ts`, `tsx`), **JSON** (`jsonc`), **TOML**, **YAML** (`yml`), **Shell** (`sh`, `bash`, `zsh`), **Markdown** (`md`), and **Diff** (`patch`).
  - Extensible via `highlight.Registry` + `highlight.register_language`. Unknown or blank language names fall back cleanly to plain text.
  - `highlight.Document`: line-indexed buffer with lazy state frontier (`doc_ensure_states_to`) and O(1) incremental single-line re-lexing (`doc_edit_line`, `doc_append_line`) that stops as soon as the outgoing `Line_State` matches the cached state.
  - `highlight.Diff_Document`: Myers line diff (`diff_from_texts`) with collapsible unchanged regions and word-level intra-line diff spans, plus a unified patch parser (`diff_from_unified`), projected into `.Unified` or `.Side_By_Side` rows with permanent stable IDs.
  - `highlight.Theme`: light, dark, and high-contrast token colours (`theme_light`, `theme_dark`), also exposed as `controls.Tokens.code`.
- **`dagda/codeview`** (canvas widget on top of `dagda/sdlhost`):
  - Monospace font via `App.text_families` and `default_monospace_family()` (probing Liberation Mono / DejaVu Sans Mono / Noto Sans Mono on Linux, Courier New / SFNSMono / Menlo / Monaco on macOS, Consolas / Courier New on Windows — registered in `App.font_families` so headless `--snap` runs use the monospace face too).
  - Optional line-number gutter clipped inside a separate zero-scroll container so the gutter stays pinned horizontally while code scrolls sideways.
  - Soft wrap (variable-height virtual list with lazy `measure_row`) or horizontal scroll (fixed-height virtual list), virtualised for 100,000+ line files.
  - Current-line highlight band spanning both gutter and code.
  - Selection and copy via `App.selectable_text_targets` on `code.line` elements only — gutter line numbers and hunk banners are never selected or copied.
  - Stable IDs and semantic roles: `code.view`, `code.line`, `code.hunk`.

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

// In your action handler (expands collapsed diff regions via click or driver invoke):
if codeview.handle(&cv, id, action) { return true }

// Before sdlhost.run:
codeview.target_attach(&target, &app)
```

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

## Diff mode

Pass either two source texts or a unified patch:

```odin
// Two texts: computes Myers line diff, collapses unchanged regions, and
// highlights word-level changes inside modified lines.
codeview.set_diff_texts(&cv, "odin", old_src, new_src, context_lines = 3)

// Or parse an existing unified diff patch:
codeview.set_unified_diff(&cv, "odin", patch_text)

// Switch between unified and side-by-side layouts:
codeview.set_diff_layout(&cv, .Side_By_Side)
```

Collapsed regions are emitted as `.Button` elements with role `code.hunk` and permanent stable IDs. Clicking the banner or calling `invoke <id> activate` through the driver reaches `codeview.handle`, expanding the unchanged lines in place.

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
- **`code.line`**: each visible source or diff line (`.Label`, `"selectable": true`, permanent ID derived from line/entry identity).
- **`code.hunk`**: each diff hunk header or expandable collapsed unchanged region (`.Button` with `"actions": ["activate"]` when expandable).
- **`code.gutter.line`**: non-selectable line-number label in the gutter (never included in selection or copy).

## Example, tests and benchmark

```sh
# Unit tests (pure-Odin highlighter + codeview)
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/highlight -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda/codeview -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true

# End-to-end acceptance test (1x & 2x, selection/copy, sticky gutter, 100k lines, diff expand)
SDL_VIDEODRIVER=dummy DAGDA_DAMAGE_CHECK=1 python3 examples/code-view/tests/e2e_code_view.py

# 100,000-line scroll and 1-line edit benchmark
python3 benchmarks/code-view/measure.py --rows 100000 --samples 101
```
