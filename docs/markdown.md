# Markdown view (#408)

Dagda renders CommonMark + GitHub Flavored Markdown (tables, task lists,
strikethrough, autolinks) as native, selectable, inspectable Dagda elements
without converting documents to styled spans by hand.

Two packages divide the work cleanly:

- **`dagda/markdown`** (`package markdown`): pure-Odin CommonMark + GFM parser,
  AST, deterministic path-based stable IDs, Light/Dark theme tokens, and a flat
  virtualizable `Doc_Model` with plain-text and Markdown clipboard formatters.
  Imports only `core:*` and `dagda:dagda` — zero OS imports and zero SDL
  imports (compiles for `js_wasm32` too).
- **`dagda/markdown/view`** (`package mdview`): native Dagda view built on
  styled text ([styled-text.md](styled-text.md)), inline links and inline
  images, read-only label selection ([label-selection.md](label-selection.md)),
  the variable-height virtual list, and the image loader
  ([image-formats.md](image-formats.md)).

## Supported Markdown constructs

- **Headings:** ATX (`#` through `######`, optional closing `#`) and Setext
  (`===` / `---`), with H1/H2 bottom rules and `Accessibility_Role.Heading`
  levels.
- **Paragraphs & inline styles:** `*italic*`, `_italic_` (CommonMark flanking
  and intraword rules), `**bold**`, `***bold italic***`, `~~strikethrough~~`,
  `` `inline code` ``, backslash escapes, HTML character entities & numeric
  character references, soft breaks, and hard line breaks.
- **Links:** inline `[text](url "title")`, reference (`[text][ref]`, `[text][]`,
  `[ref]`), angle-bracket autolinks (`<https://...>`, `<user@host>`), and GFM
  bare URLs (`https://...`), wired through Dagda's existing `App.text_links`
  activation (click, Tab + Enter, assistive press, and driver `invoke`).
- **Block quotes:** `>` and nested `>>`, with themed background tint and
  per-depth vertical bars.
- **Lists & task lists:** unordered (`-`, `*`, `+`), ordered (`1.`, `1)`),
  nested lists, tight/loose spacing, and GFM task items (`- [ ]` / `- [x]`).
- **Code blocks:** fenced (```` ``` ```` / `~~~` with language tag) and
  indented code blocks, rendered in plain monospace by default with a plug-in
  hook for the companion code view (#409).
- **Tables:** GFM pipe tables with column alignment (`:---`, `:---:`, `---:`),
  escaped `\|`, inline formatting and links inside cells, zebra striping, and
  grid borders.
- **Thematic breaks:** `---`, `***`, `___`.
- **Images:** standalone block images (`![alt](src)`) rendered as `.Image`
  elements and inline images rendered as `dagda.Inline_Image` runs, both loaded
  through `sdlhost.App.images` (PNG, JPEG, WebP, GIF, APNG, SVG, RGBA).
- **Raw HTML safety:** raw HTML blocks and inline tags (`<div>`, `<script>`,
  `<b>`, `<a href=...>`, comments) are always preserved verbatim as literal
  text and never interpreted.

## Using the Markdown view

```odin
import "dagda:dagda"
import md "dagda:dagda/markdown"
import mdview "dagda:dagda/markdown/view"
import "dagda:dagda/sdlhost"

State :: struct {
	mv: mdview.View,
}

build :: proc(ud: rawptr) -> dagda.Canvas {
	s := (^State)(ud)
	vp, _ := sdlhost.current_viewport()
	mdview.view_begin(&s.mv, vp)
	mdview.view_build_document(&s.mv, {0, 0, vp.width, vp.height})
	return mdview.view_end(&s.mv)
}

handle :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(ud)
	if ev, ok := mdview.view_handle_link(&s.mv, id, action); ok {
		// Open or navigate to ev.url
		return true
	}
	return false
}

on_label_copy :: proc(ud: rawptr, ranges: []sdlhost.Label_Selection_Range, plain: string, alloc := context.allocator) -> (string, bool) {
	s := (^State)(ud)
	return mdview.view_format_copy(&s.mv, ranges, plain, alloc)
}
```

Initialize with `mdview.view_init(&s.mv, DOC_ID, .Dark)`, load text with
`mdview.view_set_markdown(&s.mv, source)`, call `mdview.view_attach(&s.mv, &app)`
once before `sdlhost.run`, and release with `mdview.view_destroy(&s.mv)` after
`sdlhost.run` returns.

### Images

Register assets in `sdlhost.App.images` as usual and supply an image resolver:

```odin
resolve_img :: proc(ud: rawptr, src: string) -> (mdview.Image_Resolution, bool) {
	if src == "banner.png" {
		return {image_id = IMG_BANNER_ID, width = 240, height = 64}, true
	}
	return {}, false
}
mdview.view_set_image_resolver(&s.mv, resolve_img)
```

Unresolved images render a neutral placeholder box showing `[Image: <alt>]`.

### Selection and Copy as Markdown

Every text block and table cell is opted into read-only label selection
(`App.selectable_text_targets`), so people can drag, Shift+click, or
Shift+Arrow across blocks and press `Primary+C` (or right-click **Copy**) to
copy plain text.

To copy as Markdown instead of plain text:

- **Mode toggle:** call `mdview.view_set_copy_mode(&s.mv, .Markdown)` and wire
  `App.on_label_copy` to `mdview.view_format_copy`. `Primary+C` and context
  menu Copy then place canonical Markdown on the clipboard (`# Heading`,
  `**bold**`, `[text](url)`, fenced code blocks, task lists, tables).
- **One-shot command:** call `mdview.view_copy_selection_as_markdown(&s.mv)`
  from a button, shortcut, or menu item even while `Copy_Mode.Plain_Text` is
  active.

## Stable IDs and semantic roles

Every block ID is derived deterministically from `(doc_id, block_path)` using
`markdown.block_id`, never from a loop index. Sub-parts (decorative bars, code
surfaces, table cells, and inline links) derive from their owning block ID via
`markdown.block_part_id`, `markdown.table_cell_id`, and
`markdown.link_action_id`.

| Construct | Role | Notes |
| --- | --- | --- |
| Headings (H1–H6) | `md.heading` | `Accessibility_Role.Heading` with `level` 1..6 |
| Paragraphs | `md.paragraph` | Selectable, wrapped, inline spans/links/images |
| List & task items | `md.list_item` | Bullet, number, or task checkbox beside item |
| Code blocks | `md.code` | Selectable monospace label (`md.code.lang` for language tag) |
| Tables | `md.table` | Container box; cells are `md.table.header` / `md.table.cell` |
| Inline links | `md.link` | `App.text_links` with `actions:["activate"]` |
| Block quotes | `md.blockquote` | Background tint & vertical bars behind quoted blocks |
| Thematic breaks | `md.thematic_break` | Horizontal rule |
| Block images | `md.image` | `.Image` element (or placeholder when unresolved) |

Agents can `inspect` every block and link and `invoke <link_action_id> activate`
to reach the exact same `App.handle` path as a pointer click.

## Theme tokens

`markdown.theme_tokens(.Light | .Dark, scale, high_contrast)` supplies colour
and metric tokens for every block type: headings (H1–H6 sizes & rules),
paragraphs, inline code, links (resting & hover), strikethrough, block quotes,
lists & task checkboxes, code blocks, tables (header, alternating rows, grid),
thematic breaks, and images. Every text/surface pair meets WCAG 2.2 AA contrast
(`>= 4.5:1` for text, `>= 3.0:1` for bars, borders, checkboxes, and rules),
enforced by `test_theme_tokens_meet_wcag_aa_contrast`.

`markdown.theme_palette(theme)` maps the tokens to `dagda.Palette`, and
`mdview.view_set_scheme(&v, .Light | .Dark)` switches themes live.

## Virtualization

`mdview.view_build_document` virtualizes every document through Dagda's
variable-height virtual list (`dagda.Virtual_List_Spec` +
`sdlhost.scroll_virtual_rows`). Only visible blocks plus `overscan` (default 2)
are lazily measured via `sdlhost.measure_styled_text` and emitted into the
frame, keeping frame time and table size bounded for long documents. Changing
the viewport width, theme, or document automatically invalidates cached row
heights via `sdlhost.scroll_invalidate_all`.

## Plug-in hook for companion code view (#409)

Fenced code blocks render in plain monospace by default. When companion issue
#409's native code view is ready, plug it in without changing the parser or
view layout:

```odin
mdview.view_set_code_block_hook(&s.mv, {
	user_data = &code_view_state,
	measure   = code_view_measure,
	build     = code_view_build,
})
```

Returning `false` from `build` (or `ok = false` from `measure`) falls back to
the built-in plain monospace renderer.

## Parser limits and fuzzing

`markdown.Limits` bounds hostile or pathological input (`DEFAULT_LIMITS`: 4 MiB
max input bytes, 32 max nesting depth, 65,536 max blocks, 262,144 max inlines,
64 max table columns, 4,096 max link definitions). Invalid UTF-8 bytes and NUL
bytes are replaced with U+FFFD (`\uFFFD`), and truncation always lands on a
valid UTF-8 boundary.

Run the parser unit tests, seeded fuzzer, and view tests:

```sh
./scripts/odin.sh test dagda/markdown -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy ./scripts/odin.sh test dagda/markdown/view -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
```

## Example and acceptance test

See [examples/markdown-view](../examples/markdown-view/) for a complete fixture
covering every construct, dark/light switching, Copy as Plain Text vs Copy as
Markdown, and `--long N` virtualization:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy DAGDA_DAMAGE_CHECK=1 python3 examples/markdown-view/tests/e2e_markdown_view.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/markdown-view/tests/e2e_markdown_view.py
```
