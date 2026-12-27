# Writer toolbar

A word processor's formatting toolbar over a live, editable rich-text page,
built only from what Dagda offers today:

- **Paragraph style** (Body, Heading 1, Heading 2, Quote), **font** and
  **font size** dropdowns. The size is an editable dropdown: pick a size or
  type one and press Enter.
- **Bold, Italic, Underline, Strikethrough** toggles that read Off, On or
  Mixed for the selection.
- **Text colour** (with More colours…) and **highlight** pickers.
- **Align left, center, right.** Justify is shown disabled: Dagda's
  paragraph alignment has no justify.
- **Undo and Redo** of every formatting change, from the toolbar, the Edit
  menu, primary+Z and primary+Shift+Z.
- **Edit, Format and View menus.** Bold, Italic and Underline have the
  standard shortcuts (primary+B, I, U). View switches the light and dark
  themes.
- A status bar with the caret's paragraph, word count, current format and
  selection.

Toolbar presses keep text focus, so the page keeps its caret and selection
when you click Bold or pick a font. In a narrow window the toolbar leaves out
what does not fit and offers the left-out commands from a **More** list.

```sh
./scripts/odin.sh build examples/writer-toolbar -collection:dagda=. -out:build/writer-toolbar
./build/writer-toolbar                       # follows the system theme
./build/writer-toolbar --theme dark
./build/writer-toolbar --theme light --size 640x520 --snap build/writer.png --tree build/writer.json
```

## Files

- `model.odin` holds the app-owned document: text, style runs, one record
  per paragraph (alignment and paragraph style), the typing style, and
  undo/redo. It is adapted from [styled-edit](../styled-edit/model.odin).
  Bold and italic are three-valued per run (inherit the paragraph style, on,
  off), so a heading is bold by its style and can still be un-bolded.
- `model_test.odin` has the model's unit tests.
- `main.odin` builds the window with the controls package and connects the
  model to Dagda's editing session, dropdowns, colour pickers and menus.

Fonts: the document font is Dagda's bundled Inter. DejaVu Serif (regular and
bold) is registered from `tests/fonts`. Liberation Serif, Sans and Mono are
listed when their files are installed.

## Driving it as an agent

Start it with `--socket PATH` and use `dagda-client`, or `--driver` and the
`dagda` command. Every control has a stable ID and role:

| Role | What it is |
| --- | --- |
| `doc.body` | The page (an editable, multiline, wrapping field) |
| `format.bold`, `format.italic`, `format.underline`, `format.strikethrough` | Toggles; `toggle` is `off`, `on` or `mixed` |
| `format.align-left`, `format.align-center`, `format.align-right` | Alignment toggles for the selected paragraphs |
| `format.paragraph-style`, `format.font` | List dropdowns; options are `format.paragraph-style.option`, `format.font.option` |
| `format.size` | Editable dropdown; options are `format.size.option` |
| `format.text-color`, `format.highlight` | Colour pickers; swatches are `format.text-color.swatch`, `format.highlight.swatch` |
| `edit.undo`, `edit.redo` | Toolbar Undo and Redo |
| `writer.more` | The More list in a narrow window; options are `writer.more.option` |
| `writer.status.selection` | "Selection LO–HI" or "Caret at N": the range commands apply to |
| `menu.*` | Menu items (`menu.bold`, `menu.align-left`, …) |

```sh
./build/dagda-client "$SOCK" inspect format.bold        # "toggle":"mixed"
./build/dagda-client "$SOCK" invoke 25 activate         # Bold, as a click would
./build/dagda-client "$SOCK" invoke 301 activate        # font: DejaVu Serif
./build/dagda-client "$SOCK" invoke 408 activate        # size: 18
./build/dagda-client "$SOCK" invoke 501 activate        # text colour: Dark red
```

Commands apply to the page's last selection, even when focus is elsewhere.
The driver cannot set that selection: select with real input (`--control-stdin`
lines, or `dagda input`). The app prints `MODEL <description>` on stdout
whenever the document changes; see `describe` in `model.odin` for the
notation.

## Tests

```sh
./scripts/odin.sh test examples/writer-toolbar -collection:dagda=.
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/writer-toolbar/tests/e2e_writer_toolbar.py
```

The acceptance test covers bold by click, shortcut and driver; the Mixed
state; font, size and paragraph style through the dropdowns by pointer,
keyboard and driver; alignment; colours; undo and redo; that text focus and
the selection survive toolbar presses; and the More list in a narrow window.
