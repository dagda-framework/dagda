# Command palette

A slide deck with the built-in command palette and shortcut sheet (#246).
Primary+Shift+P opens the palette, even from the notes field. Primary+/ opens
the sheet, and so does `?` while a slide has focus. In the palette, `:3` goes
to slide 3 and `>` lists only the commands. Delete Slide is greyed out with
its reason when only one slide is left. The app binds Primary+S to Publish over
the standard Save, so the sheet marks both as a conflict. See
[docs/command-palette.md](../../docs/command-palette.md).

```sh
./scripts/odin.sh build examples/command-palette -collection:dagda=. -out:build/command-palette
./build/command-palette --user-keymap /tmp/keys.json
SDL_VIDEODRIVER=dummy python3 examples/command-palette/tests/e2e_command_palette.py
```
