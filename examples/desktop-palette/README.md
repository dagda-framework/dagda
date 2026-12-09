# Desktop Palette Example

Shows an app following the desktop colour palette (#308,
[docs/appearance.md](../../docs/appearance.md)): the app sets
`App.follow_desktop_palette`, so its host-drawn menu follows
`system_appearance().desktop_palette`, and `App.on_appearance` reports
each theme switch on stdout.

```bash
./scripts/odin.sh build examples/desktop-palette -collection:dagda=. -out:build/desktop-palette
./build/desktop-palette --snap build/desktop-palette.png
```

To try it without Omarchy installed, point a temporary state root at it
and write a theme there — never write to the real
`~/.local/state/omarchy`:

```bash
STATE=$(mktemp -d)
mkdir -p "$STATE/omarchy/current/theme"
printf 'mode = "dark"\nbackground = "#142620"\nforeground = "#dfede5"\naccent = "#8bcbb1"\n' > "$STATE/omarchy/current/theme/colors.toml"
printf '1\n' > "$STATE/omarchy/current/theme.generation"
DAGDA_OMARCHY_STATE_HOME=$STATE ./build/desktop-palette
```

## End-to-End Acceptance Test

```bash
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/desktop-palette/tests/e2e_desktop_palette.py
```
