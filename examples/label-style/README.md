# Label styles

A presented slide: a gold title and a multiline body drawn straight over the slide background with no label box, and a footer that sets only its alignment. Press Right or Left to step through variants. Each one rewrites the style table in place and rebuilds.

```sh
./scripts/odin.sh run examples/label-style -collection:dagda=.
```

## The API

Styles are per element ID, in a borrowed table on `App`, like `decoration_colors`. Element definitions keep their existing shape, so positional `Element` and `Canvas_Element` literals still compile.

```odin
styles := [?]dagda.Label_Style_Entry{
	{id = TITLE_ID, style = {box = .None, color = dagda.Color{255, 206, 84, 255}, font_size = 56, align = .Center, valign = .Middle}},
	{id = BODY_ID,  style = {box = .None, font_size = 30}},
	{id = FOOTER_ID, style = {align = .Right}}, // only alignment; box and color stay default
}
sdlhost.run({..., label_styles = styles[:]})
```

Every `dagda.Label_Style` field is a `Maybe`, and `nil` means omitted. An omitted field keeps today's rendering, and explicit fields apply independently:

| Field | Values | Omitted |
|---|---|---|
| `box` | `.Box` (fill and border), `.None` (text only) | `.Box` |
| `color` | `dagda.Color{r, g, b, a}` | host label text color |
| `font_size` | logical points: canvas units on a canvas (scales with the fitted canvas), window points in a flow layout | 24 points at the clamped canvas scale |
| `align` | `.Left`, `.Center`, `.Right` | single line: centered, at least 12 points from the left edge; multiline: `.Left` |
| `valign` | `.Top`, `.Middle` | single line: `.Middle`; multiline: `.Top` |
| `inset` | logical points between each side and the text, like `font_size` (`0` puts the text at the edge) | 16 points at the clamped canvas scale (at least 10 window points), with or without a box |

- Single-line `.Middle` aligns the capital height with the box centre. Lowercase and descenders share that baseline. Multiline `.Middle` centres the whole block.
- Explicit `.Center` centers the text exactly in the box, and `.Right` keeps the field padding from the box's right edge, even when the text overflows. A label with any explicit field is clipped to its interior, so overflow never paints outside its box.
- Hard line breaks (LF, CR, CRLF), the multiline interior clip, the canvas clip and the output scale all apply as before.
- A `font_size` that is not a positive finite number counts as omitted, and so does a negative or non-finite `inset`.
- `inset` is horizontal: where `.Left` text starts and `.Right` text ends, the left and right padding of multiline lines, and the least left margin of single-line text with `align` omitted (12 points when `inset` is omitted too). `.Center` ignores it. `sdlhost.measure_canvas_element` sizes a label with the same inset, and `dagda verify` checks it with the same geometry, so `{box = .None, inset = 0}` gives a measured label exactly as wide as its text: see [label-inset](../label-inset/). Rich-text labels (`App.styled_texts`) keep the field padding.
- Styles apply only to read-only labels. Buttons, decorations and editable fields (`App.text_edit` targets) ignore their entries.
- Refresh entries in place from the builder, or from a callback that requests a rebuild. Each rebuild resolves the table: it keeps only read-only labels present in that frame, with at least one valid explicit field, and the first entry wins for a repeated ID.

The result is attached to the frame as `Frame.label_styles`. Read it with `dagda.label_style_of(frame, id)`. Painting and driver inspect both use it. Inspect adds `"style"` only to elements with a resolved style, and inside it only the explicit fields; an absent key means the host default:

```json
{"id":1,"role":"slide.title","kind":"label",...,"style":{"box":"none","color":{"r":255,"g":206,"b":84,"a":255},"font_size":56,"align":"center","valign":"middle"},"actions":[]}
```

Unstyled elements serialize exactly as before.

## Acceptance

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/label-style/tests/e2e_label_style.py
SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/label-style/tests/e2e_label_style.py
```

The test checks screenshots after each rebuild:
- With `box = .None`, the background shows at the box edges and interior corners; the Box variant paints its border and fill there.
- Glyph color and height: 56 points against the 24-point default, and again in a 2× window.
- Left, center and right alignment from glyph edges, top and middle placement, and one glyph band per hard line.
- An overflowing, exactly centered title and a too-tall body leave every pixel outside their boxes as background.
- Omitted styles keep the legacy look and report no `style`.
- Inspect matches what was painted every time.
