# Skins

A skin is a named set of control tokens (#314). An app registers skins next
to the built-in Light and Dark sets and switches between them while it runs.
Every control in [`dagda/controls`](controls.md) reads the same tokens, so
one call restyles the whole window in the next frame. Nothing is styled per
control.

A skin is only `controls.Tokens`: the colours and metrics the controls
already use, plus a [surface](surfaces.md) (#312) for each surface role. A
surface can be a flat colour, a gradient, a tiled or nine-slice image, a
bevel and a shadow.

## Surface roles

`Tokens.surfaces` is a `Token_Surfaces`. Each field is a
`Maybe(dagda.Surface)`:

| Field | What paints with it |
| --- | --- |
| `sheet` | the whole canvas, under every control |
| `surface` | panels, toolbars, lists, tab panels, an unchecked check box |
| `surface_raised` | dialogs and slider knobs |
| `surface_sunken` | text fields, slider tracks, a switch's track while off |
| `control` | a standard button's face |
| `control_hover` | a standard button while the pointer is over it |
| `control_pressed` | a standard button while pressed |
| `control_disabled` | a standard button while disabled |

`nil` keeps the flat colour token of the same name exactly. `tokens(.Light)`
and `tokens(.Dark)` set no surfaces, so they paint as they always have.

A set role surface replaces the flat fill of the shape. The outline stays the
`border` token. Accent fills (a checked box, the slider's value, a primary
button) stay flat colours. A text field with a `surface_sunken` surface gets
a face shape under the field, and the field's own background becomes
transparent (#206) so that the face shows.

Lengths inside a role surface (bevel width, shadow offset, blur and spread)
are canvas units before `Tokens.scale`, like the metric tokens. The controls
multiply them by the scale. An image keeps its natural size (pixels divided
by `Image_Source.scale`) at every UI scale. The image's `id` names an entry
in `App.images`. Gradient stops are borrowed: keep them alive while the skin
is registered.

## Registering and choosing a skin

```odin
Skin :: struct {
    name:  string,
    light: Maybe(Tokens),
    dark:  Maybe(Tokens),
}

register_skin :: proc(ui: ^Ui, skin: Skin) -> Skin_Error
use_skin      :: proc(ui: ^Ui, name: string) -> bool
current_skin  :: proc(ui: ^Ui) -> string
skins         :: proc(ui: ^Ui) -> []Skin
skin_tokens   :: proc(skin: Skin, scheme: Scheme, scale: f32 = 1, high_contrast := false) -> Tokens
```

Build each variant from the built-in set and change what the skin changes:

```odin
classic :: proc(stops: []dagda.Gradient_Stop) -> controls.Skin {
    t := controls.tokens(.Light)
    t.control = {212, 208, 200, 255}
    t.radius = 0
    raised := dagda.Bevel{light = {255, 255, 255, 255}, dark = {64, 64, 64, 255}, width = 2}
    t.surfaces.control = dagda.Surface{
        color    = t.control,
        gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = stops},
        bevel    = raised,
    }
    return {name = "classic", light = t}
}

// once, after ui_init:
controls.register_skin(&app.ui, classic(app.stops[:]))
// in a handler (a skin menu, a settings page):
controls.use_skin(&app.ui, "classic")
return true // rebuild: every control paints in the skin
```

- Give `light` and `dark` and the skin follows the scheme passed to
  `set_theme`, which `follow_system` takes from the system. Give one and
  that variant is used for both schemes.
- `register_skin` copies the `Skin`. It refuses an empty name, the reserved
  name `"default"`, a duplicate name, a skin with no variant, and more than
  `MAX_SKINS` (16) skins. It returns a `Skin_Error`.
- `"default"` (`DEFAULT_SKIN`) is the built-in Light and Dark sets. It is
  always registered and is selected until the app chooses another.
- `use_skin` restyles at once with the scheme, scale and contrast last
  passed to `set_theme`, and returns false for a name that is not
  registered. Call it on the host thread and rebuild. Focus, text sessions
  and the window stay as they are.
- `set_theme` and `follow_system` keep working as before. They pick the
  variant of the current skin.

`skin_palette(tokens)` builds the window palette from a skin's tokens.
Today it is `palette_of`, so the sheet, unstyled labels and buttons, fields,
menus and popups take the skin's colours. The host chrome's own surfaces
(menus and popups with gradients or images) come with #313.

## High contrast

With the system's high-contrast preference on (#170), `set_theme(...,
high_contrast = true)` and `follow_system`, every skin falls back to the
built-in high-contrast flat tokens: `tokens(scheme, scale, true)`, with no
surfaces. The scheme is the variant's, so a dark-only skin stays dark.

## Checking a skin with `dagda verify`

`attach` hands the skin registry to the host as `App.skin_report`. When at
least one skin is registered, the final frame's `audit.json` gains:

```json
"skin": {
  "active": "flat",
  "registered": ["default", "flat", "bevelled", "textured"],
  "contrast": [
    {"role": "surface", "text_token": "text_muted", "text": "#5c5c55",
     "base": "#ffffff", "contrast": 6.73, "required": 4.5}
  ]
}
```

[`dagda verify`](verify.md) reads `registered` from the app's first frame
and runs every configuration once per skin, with `DAGDA_SKIN` set to the
skin's name. `DAGDA_SKIN` pins the skin for the run, the way
`DAGDA_APPEARANCE_SCHEME` pins the scheme: while it names a registered skin,
that skin paints, and `use_skin` only records the app's choice. Each run
then checks widths, text scales and accessibility as usual, and adds
`skin_contrast`: `text` and `text_muted` on `sheet`, `surface`,
`surface_raised` and `surface_sunken`, and `text` on `control`,
`control_hover` and `control_pressed`, must reach 4.5:1 (WCAG AA).

For now the contrast is measured against each role's **base colour**: the
surface's `color` (composited over the flat token when it is translucent),
or the flat token when the role has no surface. An image surface usually
leaves `color` transparent, so its contrast is measured against the flat
token. Set that token to the image's dominant colour. Measuring the
rasterized surface itself under the text is planned with #313.

## The gallery's skins page

`examples/controls-gallery` has a `skins/live` entry with three skins built
from token sets alone, next to the default:

| Skin | Variants | Look |
| --- | --- | --- |
| `flat` | light and dark | flat colour surfaces and a soft shadow under raised surfaces |
| `bevelled` | light only | raised bevels over vertical gradients on buttons, inset fields, a gradient sheet, hard shadows |
| `textured` | light only | tiled paper sheet, tiled linen panels, nine-slice buttons, fields and cards, drawn in code |

```sh
./scripts/odin.sh build examples/controls-gallery -collection:dagda=. -out:build/controls-gallery
build/controls-gallery --entry skins/live --skin bevelled --snap build/bevelled.png
```

The page's Default, Flat, Bevelled and Textured buttons switch the skin
live, and the gallery's own toolbar and entry list restyle with it.
`--skin NAME` picks one at startup.
`-define:GALLERY_LOW_CONTRAST_SKIN=true` registers a fifth skin, `murky`,
whose muted text is too faint, and `dagda verify` fails it with
`skin_contrast`.

`tests/controls/gallery_skins_e2e.py` checks each skin's pixels at UI scale 1
and 2, switches skins through the driver, and compares the software renderer
with Metal (macOS) or OpenGL (Linux) inside the surface regions.
`tests/verify/verify_skins_test.py` runs `dagda verify` over every skin and
the low-contrast build.
