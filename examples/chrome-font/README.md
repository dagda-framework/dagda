# chrome-font

Host-drawn menus at the app's own control text size, and the desktop's interface font (#307). It shows:

- a 13-point toolbar label and 13-point menus (`App.chrome_font = {size = 13}`): the menu bar, a menu with a shortcut and a submenu, and a context menu on the status line;
- the status line, which reads `System_Appearance.ui_font_family` and `ui_font_size` and updates when the desktop font changes;
- `App.follow_desktop_font`: on a live desktop, all text and the menus are drawn in the desktop's interface font and switch when it changes (`--no-desktop-font` turns it off; headless runs always keep the default face).

```sh
./scripts/odin.sh build examples/chrome-font -collection:dagda=. -out:build/chrome-font
./build/chrome-font                          # 13-point menus
./build/chrome-font --menu-size 0            # the host's original 15-point menus
./build/chrome-font --menu-family "Liberation Serif"
./build/chrome-font --no-desktop-font        # report the desktop font, keep the default face
DAGDA_APPEARANCE_UI_FONT="Inter 11" ./build/chrome-font   # pin the reported desktop font
SDL_VIDEODRIVER=dummy python3 examples/chrome-font/tests/e2e_chrome_font.py
```

See [docs/host-chrome.md](../../docs/host-chrome.md) and [docs/appearance.md](../../docs/appearance.md).
