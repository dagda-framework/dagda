# Surfaces

A gallery of surface fills: a raised bevelled rectangle, a flat ellipse,
a gradient path, and buttons in the normal, hover, pressed, disabled and
toggled looks, plus a pressed offset. See [docs/surfaces.md](../../docs/surfaces.md).

```sh
./scripts/odin.sh build examples/surfaces -collection:dagda=. -out:build/surfaces
./build/surfaces --snap build/surfaces.png --tree build/surfaces.json
SDL_VIDEODRIVER=dummy python3 examples/surfaces/tests/e2e_surfaces.py
```
