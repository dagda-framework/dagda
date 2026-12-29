# Styles for editable fields

Editable text fields (single-line, multiline, masked password, and styled-text fields) can configure per-field font size, corner radius, and box mode through `App.field_styles` (`dagda.Field_Style`, #355, #397).

## Declaring a field font size

Pass a borrowed slice of `dagda.Field_Style` on `sdlhost.App.field_styles` (keep the backing array alive until `sdlhost.run` returns and refresh entries only from the host-thread builder):

```odin
field_styles: [2]dagda.Field_Style

// in initialization or host-thread builder:
s.field_styles[0] = {id = COMPOSER_ID, font_size = 14}
s.field_styles[1] = {id = HEADING_ID,  font_size = 32}

// in App:
app.field_styles = s.field_styles[:]
```

Rules:

- **Unset keeps 24 pt exactly.** Any editable field without a resolved `Field_Style` (or with `font_size = nil`, `<= 0`, `NaN`, or `±Inf`) keeps the legacy 24-point size scaled by `frame_text_scale`. Apps that set no `App.field_styles` do zero extra work per rebuild and paint byte-identically.
- **Scaling.** An explicit positive finite `font_size` is in logical points (canvas units on a canvas frame, scaled by the fitted canvas scale `frame_canvas_scale`, or window points on a flow frame), matching `Label_Style.font_size`, `Button_Style.font_size`, and `Text_Style.font_size`.
- **Explicit 24 is not the same as unset at extreme scales.** The unset size uses `frame_text_scale`, which is clamped to 0.4–2.0 with a 12 pt floor; an explicit size uses the unclamped `frame_canvas_scale` with a 1 pt floor, as `Label_Style` does. In a window three times the canvas size, an explicit `font_size = 24` paints at 72 px while an unset field paints at 48 px. Padding keeps the clamped scale, so at large fits the text grows while the inset does not.
- **Editable targets only.** Entries for read-only labels, buttons, or IDs not in the frame are ignored (`App.label_styles` styles read-only labels; `App.button_styles` styles buttons). `Object_Id(0)` is valid; the first valid entry wins for duplicate IDs.

## Padding does not scale with font size

Field padding stays fixed at the host's existing insets:

- Horizontal inset: 16 logical points (scaled by `frame_text_scale`, clamped to half of `box.width - 1`).
- Multiline vertical top/bottom inset: 12 logical points (scaled by `frame_text_scale`, clamped to half of `box.height - line_h`).

Why fixed padding:

1. **Vertical alignment across mixed-size forms.** Stacked fields at 14 pt, 24 pt, and 32 pt all start their text at the same horizontal margin (`x + 16`), aligning with each other, with `Styled_Text_Entry` fields, and with read-only `Label` elements (`LABEL_INSET = 16`).
2. **Graceful compact boxes.** Single-line fields centre their capital height vertically, and multiline fields clamp `pad_top` to `max((box.height - line_h) * 0.5, 0)`, so small 28–32 pt boxes remain centered without shrinking margins on wider forms.
3. **Consistency with `Label_Style` and `Styled_Text_Layout`.** Neither `Label_Style.font_size` nor `Styled_Text_Entry` scales horizontal or vertical padding when only the font size changes.

Line height (`ceil(px * 1.35)`), caret height (`px + 6`), selection highlight height, preedit underline, and multiline newline selection width (`max(px * 0.35, 6)`) all scale with `px`.

## Shared geometry across host subsystems

All editable-field geometry reads `text_edit_layout`, `text_edit_multiline_layout`, and `text_edit_caret_pos`, so every subsystem follows the field's font size automatically:

- **Painting, caret, selection, preedit, and placeholder** (`text_edit_draw`).
- **Hit-testing, drag selection, scrolling, vertical and visual arrow/word navigation** (`text_edit_hit_test_offset`, `text_edit_sync_scroll`, `text_edit_move_vertical`, `text_edit_move_visual`, `word_target_plain`).
- **Masked password fields (#347)**: bullets (`•`), caret, selection highlight, hit-testing, and reveal toggle all use the field's `font_size` while keeping all non-visual leak protections intact.
- **IME candidate placement**: `text_edit_update_ime_area` / `text_edit_caret_band` sizes and positions `SDL_SetTextInputArea` from the field's caret height (`px + 6`) and glyph advance. Query it through the driver with `{"op":"ime-area"}`, and inject preedits with `{"op":"input","kind":"preedit","text":"..."}`.
- **Caret-anchored popovers (#346)**: `popover_anchor_rect` uses `text_edit_caret_band`, so a popover anchored to a 14 pt field opens immediately below the 20 pt caret band.
- **Accessibility caret rectangles**: macOS `accessibilityFrameForRange:` (`el_frame_for_range`) uses `text_edit_caret_pos` and reports the field's caret X, Y, and `px` height for both plain and masked fields.
- **`dagda verify` and `measure_canvas_element`**: `host_text_audit` (`audit.json` `text_fit.px` and measured text rect) and `measure_canvas_element` measure editable fields at their configured `font_size`.
- **Driver `inspect` and `tree`**: editable fields with a resolved `Field_Style` include `"field_style":{...}` containing only explicit fields (`"font_size"`, `"corner_radius"`, `"box"`, `"corner_style"`, `"valign"`); unstyled fields omit the key.
- **Vertical anchoring (#323)**: `valign: Maybe(dagda.Label_V_Align)` anchors a rich-text field's text at the top (nil, today's layout), middle or bottom of the field while it fits. See [styled-text.md](styled-text.md#vertical-anchoring-323).

## Corner radius and borderless box mode (#397)

`dagda.Field_Style` accepts two additional optional fields:

```odin
field_styles: [3]dagda.Field_Style

// Rounded chat input matching adjacent rounded buttons:
s.field_styles[0] = {id = COMPOSER_ID, font_size = 14, corner_radius = 12}

// Borderless field embedded inside a custom rounded card:
s.field_styles[1] = {id = CARD_FIELD_ID, font_size = 14, box = .None}

// Full pill input (radius clamped to half the minor dimension):
s.field_styles[2] = {id = PILL_ID, font_size = 14, corner_radius = 18}
```

Rules:

- **`corner_radius: Maybe(f32)`**: Logical points (canvas units on a canvas frame, scaled by `frame_canvas_scale`, or window points on a flow frame), matching `Button_Style.corner_radius` and `Graphic.corner_radius`. `nil`, `0`, negative, or non-finite values keep sharp 90° corners byte-identically to the legacy path. Positive radii paint anti-aliased rounded background fills (including gradients), 1-pt resting borders, and 2-pt focus borders through the same contour renderer used by buttons and graphics (`draw_contour`). Selection highlights, IME preedit decorations, carets, and scrolled/multiline text clip cleanly to the concentric rounded inner box so nothing leaks outside the rounded border.
- **`box: Maybe(dagda.Field_Box)`**: `nil` or `.Box` paints the field's background fill, resting border, and focus border. `.None` suppresses the background fill (and any gradient), resting border, and focus border — including the default sharp focus rectangle — so an app can place an editable field inside its own rounded container.
- **Focus visibility in `box = .None` mode**: When a borderless field has focus, the host still paints the caret, active selection highlight, and IME preedit background/underline (and continues reporting focus through the driver and accessibility). An app may also highlight its outer container card on focus if desired.
- **Combining `box = .None` and `corner_radius`**: Setting both suppresses the box fill and borders while still clipping interior selection, caret, and text to the rounded bounds.
- **Dirty-region partial repaints**: Changing `corner_radius` or `box` between frames invalidates only the field's overlapping tiles in `damage.odin`.

## Examples

- Font sizes: [examples/field-font-size/main.odin](../examples/field-font-size/main.odin) and [examples/field-font-size/tests/e2e_field_font_size.py](../examples/field-font-size/tests/e2e_field_font_size.py).
- Corner radius and borderless card composer: [examples/field-styles/main.odin](../examples/field-styles/main.odin) and [examples/field-styles/tests/e2e_field_styles.py](../examples/field-styles/tests/e2e_field_styles.py).
