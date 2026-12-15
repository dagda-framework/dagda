# Field Font Sizes

Demonstrates per-field font sizes for plain editable fields (`App.field_styles`, issue #355):

- Plain single-line fields at **14 pt**, **24 pt** (unset default), and **32 pt**.
- A **14 pt masked password field** with a reveal toggle whose bullets, caret, and selection follow the field's font size.
- A **14 pt multiline field**.
- A **caret-anchored popover** (`@Menu` or typing `@` in the 14 pt field) positioned against the 14 pt caret band.
- A **selectable read-only label** alongside the editable fields.

## Build and run

```sh
./scripts/odin.sh build examples/field-font-size -collection:dagda=. -out:build/field-font-size
./build/field-font-size
```

## Acceptance test

```sh
SDL_VIDEODRIVER=dummy python3 examples/field-font-size/tests/e2e_field_font_size.py
SDL_VIDEODRIVER=offscreen python3 examples/field-font-size/tests/e2e_field_font_size.py
```
