# Surfaces

A gallery of surface fills: a raised bevelled rectangle, a flat ellipse,
a gradient path, a tiled image ellipse, and buttons in the normal, hover,
pressed, disabled and toggled looks, plus a pressed offset. The raised
button's shadow shrinks while it is pressed. The third row is a nine-slice
image skin (an @2x asset drawn in code) with its own image per state, shown
normal, disabled and toggled on. The bottom row is a rectangle with a hard
surface shadow, then a bevelled rounded rectangle, a bevelled triangle path
and a rotated bevelled ellipse, whose gradient faces have anti-aliased edges.
See [docs/surfaces.md](../../docs/surfaces.md#edges).

```sh
./scripts/odin.sh build examples/surfaces -collection:dagda=. -out:build/surfaces
./build/surfaces --snap build/surfaces.png --tree build/surfaces.json
SDL_VIDEODRIVER=dummy python3 examples/surfaces/tests/e2e_surfaces.py
```
