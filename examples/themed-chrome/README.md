# themed-chrome

Host-drawn controls following the theme (#238). It shows:

- a menu bar with a submenu;
- a list dropdown and a narrow styled one (`Button_Style`: 13-point text, 6-point inset, rounded corners, its own fill);
- a colour picker whose swatches stay the app's own colours;
- toggle buttons Off, On and Mixed.

```sh
./scripts/odin.sh build examples/themed-chrome -collection:dagda=. -out:build/themed-chrome
DAGDA_APPEARANCE_SCHEME=light ./build/themed-chrome                 # built-in light chrome
./build/themed-chrome --palette tokens                              # controls tokens, following the system
./build/themed-chrome --palette custom                              # a sepia App.palette
SDL_VIDEODRIVER=dummy python3 examples/themed-chrome/tests/e2e_themed_chrome.py
```

See [docs/host-chrome.md](../../docs/host-chrome.md).
