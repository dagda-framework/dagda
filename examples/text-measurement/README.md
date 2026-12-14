# Text Measurement Example

Demonstrates the public text measurement API ([docs/text-measurement.md](../../docs/text-measurement.md), #339) by sizing plain single-line, wrapped plain, styled + hanging-indent, wrapped RTL Arabic, and wrapped emoji bubbles directly from `sdlhost.measure_text`, `sdlhost.measure_text_metrics`, and `sdlhost.measure_styled_text`.

Clicking **Narrow bubbles** / **Wide bubbles** toggles the wrap width and re-measures every bubble on rebuild; `System_Appearance.text_scale` scales all font sizes and measurements together.

## Build and run

```sh
./scripts/odin.sh build examples/text-measurement -collection:dagda=. -out:build/text-measurement
./build/text-measurement
```

## Headless check

```sh
./build/text-measurement --snap build/text-measurement.png --tree build/text-measurement.json
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/text-measurement/tests/e2e_text_measurement.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/text-measurement/tests/e2e_text_measurement.py
```
