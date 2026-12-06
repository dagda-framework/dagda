# Toolbar colours

Colour pickers on a toolbar, for issue #130. See [docs/color-picker.md](../../docs/color-picker.md).

- **Fill:** a `.Full` picker with alpha. It offers theme colours then standard colours, plus **More colours…** with hex, R, G, B and A entry. The shape previews the fill while you browse; Escape restores it.
- **Text:** a `.Palette` picker (swatches only, opaque) with no colour until one is chosen.
- **Lock:** disables or enables Fill. A driver pressing it while Fill is open cancels the picker, and the app's preview is dropped.
- **Undo:** restores the fill before the last commit. Previews and cancels never enter the history.
- **Toolbar presses** keep the document's text focus, caret and selection.

```sh
./scripts/odin.sh run examples/toolbar-colors -collection:dagda=.
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/toolbar-colors/tests/e2e_toolbar_colors.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/toolbar-colors/tests/e2e_toolbar_colors.py
```

The example prints `READY`, then one line per callback: `PREVIEW`, `COMMIT … <swatch id|custom> <origin>`, `CANCEL`, `ACTIVATE` and `COMMIT doc`.
