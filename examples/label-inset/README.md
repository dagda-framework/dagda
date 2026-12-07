# Label inset

A document window's status bar: `Slide 1 of 3` on the left and the save state on the right, drawn without a label box and sized with `sdlhost.measure_canvas_element`, next to a boxed label that keeps the host's padding. **Next slide** changes both status texts, and each rebuild measures the labels again.

```sh
./scripts/odin.sh run examples/label-inset -collection:dagda=.
```

## The API

`dagda.Label_Style.inset` is the horizontal gap, in logical points (canvas units on a canvas, like `font_size`), between each side of a read-only label and its text. With `inset = 0` and `box = .None`, a label measured by `measure_canvas_element` is exactly as wide as its text, and its text starts (`.Left`) or ends (`.Right`) at the box edge:

```odin
styles := [?]dagda.Label_Style_Entry{
	{id = POSITION_ID, style = {box = .None, inset = 0, font_size = 16, align = .Left}},
	{id = SAVED_ID,    style = {box = .None, inset = 0, font_size = 16, align = .Right}},
}

// In the canvas builder:
size, _ := sdlhost.measure_canvas_element(el)   // no padding added
el.bounds = {x = right_edge - size.width, y = y, width = size.width, height = size.height}
```

An omitted `inset` keeps the padding labels always had (16 points at the clamped canvas scale, at least 10 window points), whether or not the box paints. Painting (`label_draw`), measurement and the text audit `dagda verify` reads all use the same rule. Multiline labels use it for each line's left or right padding. See [label-style](../label-style/) for the other fields.

Build with `-define:LABEL_INSET_LEGACY=true` to see the status items as #241 found them: inset omitted and boxes the width of the bare text, so the padding pushes the text past the box.

## Acceptance

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/label-inset/tests/e2e_label_inset.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/label-inset/tests/e2e_label_inset.py
```

At window scales 1, 2 and 0.5625 the test checks, through a separate `dagda-client`, that inspect reports `"inset":0`, that the status text pixels start and end at their box edges and stay inside the boxes, that the two-line notes start at their edge, and that the boxed label's text starts after the host padding, before and after the button re-measures the labels. It then runs `dagda verify` on the example (passes, 12 configurations) and on the legacy build (fails with `text_overflow` on both status items).

## Limit

Text is shaped at the nearest whole pixel size. Where the font size times the fitted canvas scale is not a whole number, text can paint up to `0.5 / pixel size` of its width wider than its logical measurement (for 14 points at scale 0.5625, drawn at 8 px instead of 7.875, about 1.6%). With `inset = 0` there is no padding to absorb that, so `dagda verify` can report a sub-point overflow at that scale. The example's 16-point status text is a whole number of pixels at every width verify runs.
