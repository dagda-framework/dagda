# Appearance Example

Demonstrates Dagda's system appearance reporting, live change notifications (`App.on_appearance`), `reduced_motion` preference (`#161`), and platform default UI font resolution (`#170`).

## Build and Run

```bash
./scripts/odin.sh build examples/appearance -collection:dagda=. -out:/tmp/dagda-appearance
/tmp/dagda-appearance
```

Toggle your desktop's light/dark theme, accent colour, high contrast, text scale, or reduced motion preference and watch the window rebuild in place.

## Deterministic Overrides

```bash
DAGDA_APPEARANCE_SCHEME=light DAGDA_APPEARANCE_CONTRAST=high DAGDA_REDUCED_MOTION=1 /tmp/dagda-appearance --tree /tmp/tree.json
```

## End-to-End Acceptance Test

```bash
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy NO_AT_BRIDGE=1 python3 examples/appearance/tests/e2e_appearance.py
```
