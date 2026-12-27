# Grid inspector

A spreadsheet's working surface built only from `dagda/controls` and the
host tables: a compact toolbar, a formula bar, an 8 x 20 grid with sticky
column and row headers, a property panel for the selected cells, and a
status bar. It is dense on purpose (24 pt rows, 26 pt controls) to show
what a professional tool looks like in Dagda today.

- **Formula bar.** The name box shows the active cell or range (`B3`,
  `B2:E7`); type a reference and press Enter to jump there, Escape to
  cancel. The formula field shows the active cell's raw content (`18250`,
  `=SUM(B2:E2)`); Enter commits and moves down, Escape cancels, and the
  check and cross buttons do the same. F2 or a double click edits the
  active cell there, and so does typing with the grid focused: the typed
  character replaces the cell's content (`App.on_unfocused_text`,
  [docs/type-to-edit.md](../../docs/type-to-edit.md)).
- **Grid.** Click a cell, or use the arrow keys, Page Up/Down, Home/End
  (Ctrl for the sheet's corners) and Enter; Shift extends a range; a
  column or row header selects the column or row; Delete clears. Formulas
  support `+ - * /`, parentheses, cell references and `SUM`, `AVERAGE`,
  `MIN`, `MAX` and `COUNT` over a range.
- **Property panel.** Collapsible sections for the number format
  (General, Number, Currency, Percent, Date), decimal places (a stepper
  whose field also takes Up/Down and typed values), horizontal alignment
  and wrap text, bold and italic, text and fill colour (host colour
  pickers), borders (a host dropdown that applies None, Bottom, Outline or
  All to the range) and the column width. Changes apply to every selected
  cell. The toolbar repeats bold, italic, alignment and decimals.

## Run it

```sh
./scripts/odin.sh build examples/grid-inspector -collection:dagda=. -out:build/grid-inspector
./build/grid-inspector                                  # light; --theme dark for dark
./build/grid-inspector --theme dark --select B2:E7 --size 760x520 \
    --snap build/grid.png --tree build/grid.json        # one headless capture
```

`--select REF` starts with a cell or range selected; every other flag is a
host flag (`--snap`, `--tree`, `--size`, `--socket`, `--control-stdin`).

## Drive it as an agent

Every cell is an element with role `sheet.cell` and the shown value as its
text; its ID is `10000 + 100 * row + column` (zero-based), so `B3` is
`10201`. Panel and toolbar controls have fixed IDs and dotted roles
(`inspector.format`, `inspector.decimals.more`, `inspector.align.center`,
`format.bold`, ...), listed at the top of `main.odin`.

```sh
SOCK=$(mktemp -d)/grid.sock
SDL_VIDEODRIVER=dummy ./build/grid-inspector --socket "$SOCK" &
./build/dagda-client "$SOCK" invoke 10201 activate        # select B3
./build/dagda-client "$SOCK" inspect formula.field        # its raw content
./build/dagda-client "$SOCK" invoke 161 activate          # format: Number
./build/dagda-client "$SOCK" edits 10201                  # set_value and the revision
./build/dagda-client "$SOCK" commit 10201 set_value REV text '=SUM(C2:C7)'
```

Selecting, formatting and the commit button go through the same `handle`
a click reaches. A cell's value is set by its advertised `set_value` edit
(`dagda edit` / `commit`), which calls the same `cell_set` as the formula
bar's Enter. Dropdown options (`inspector.format.option`,
`inspector.borders.option`) and colour swatches (`inspector.fill.swatch`,
`inspector.text-colour.swatch`) are invoked by ID.

## Test

```sh
SDL_VIDEODRIVER=dummy python3 examples/grid-inspector/tests/e2e_grid_inspector.py
```

It checks deterministic light and dark captures and a narrow window, then
drives the live app by pointer, keyboard and driver: selection and the
formula bar, Enter and Escape, the commit button, a driver edit, the name
box, F2, typing on the grid (and an input method composition), the number format, decimals and alignment (each three ways), bold,
the fill colour in the captured pixels, and collapsing a section.
