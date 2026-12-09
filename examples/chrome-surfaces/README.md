# chrome-surfaces

Host chrome painted with surfaces (#313):

- a gradient menu bar (`Palette.chrome_bar_surface`);
- a tiled paper texture under a bevel, with its own drop shadow, for menus, submenus, the dropdown list, the colour picker, tooltips, KeyTip badges and the command palette (`chrome_popup_surface`);
- a bevelled gradient for the highlighted row and the open menu title (`chrome_highlight_surface`).

```sh
./scripts/odin.sh build examples/chrome-surfaces -collection:dagda=. -out:build/chrome-surfaces
./build/chrome-surfaces                          # chrome surfaces
./build/chrome-surfaces --surfaces none          # the same palette, flat
DAGDA_APPEARANCE_CONTRAST=high ./build/chrome-surfaces   # high contrast: flat
SDL_VIDEODRIVER=dummy python3 examples/chrome-surfaces/tests/e2e_chrome_surfaces.py
```

Build with `-define:CHROME_LOW_CONTRAST=true` to darken the texture under
the menu text; `dagda verify` then fails with `text_contrast`:

```sh
./scripts/odin.sh build tools/dagda -collection:dagda=. -out:build/dagda
build/dagda verify examples/chrome-surfaces --define CHROME_LOW_CONTRAST=true --widths app --schemes light --text-scales 1
```

See [docs/host-chrome.md](../../docs/host-chrome.md#surfaces-on-host-chrome-313).
