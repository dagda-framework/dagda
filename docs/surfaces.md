# Surfaces

A surface is the painted face of a shape or a button (#312). It is a
colour, an optional gradient ([gradients](../examples/gradients/main.odin),
#264), an optional [image](#images), an optional bevel and an optional
shadow ([drop shadows](shadows.md), #310). They paint bottom to top:
shadow, colour, gradient, image, bevel. The bevel always paints over the
image.

```odin
face := dagda.Surface{
    color = {210, 60, 50, 255},
    bevel = dagda.Bevel{
        light = {255, 230, 210, 255},
        dark  = {90, 20, 20, 255},
        width = 6,
        kind  = .Raised,
    },
}
```

`width` is in logical points, and in canvas units on a canvas, the same
unit as `Button_Style.corner_radius`. A width that is not greater than
zero, or is not finite, paints no edge. Raised lights the top and left
edges (y down). Inset swaps the two colours. The top-right corner is
light on a raised bevel; the bottom-left corner is dark.

Stops on a gradient are borrowed, and there may be at most 64. A longer
list is ignored and the colour is used. Coordinates inside the gradient
are the element's own 0..1 space, as they are for an element gradient.

## Canvas shapes

`sdlhost.Graphic.surface` fills a rectangle, an ellipse or a closed path.
A line or an image ignores it. A set surface replaces `fill` and any
element gradient on that shape. The border stays `stroke`.

```odin
graphics = {
    {id = RECT, surface = face},
    {id = ELLIPSE, surface = dagda.Surface{color = {40, 90, 200, 255}}},
}
```

A flat colour uses the existing fill, including its anti-aliased edge.
A gradient, an image or a bevel is rasterized in device pixels, so a
software renderer and a GPU renderer match at 1× and 2×.

### Edges

A rasterized surface has anti-aliased edges too. Each edge pixel's alpha
is the fraction of the pixel inside the shape, and that pixel is
composited with the exact read-back blend, so its colour is the same on
every renderer, edges included. Interior pixels cost one shape test.

- An unrotated rounded rectangle or ellipse samples its contour as the
  flat fill does (exact across, 16 lines down each pixel), so a gradient
  or image face has the same edge as the same shape in a flat colour. The
  inner edge of a bevel is smoothed the same way.
- A path is sampled the same way against its polygon, rotated or not.
- A rotated rectangle, rounded rectangle or ellipse samples an 8 × 8 grid
  in each pixel its outline crosses, for the outer edge and the bevel's
  inner edge.
- An unrotated rectangle with square corners keeps whole pixels, as a flat
  rectangle does: strips meet without seams, and bounds on whole pixels
  have no partial pixel.

An opaque face with an anti-aliased edge is blitted as a cached texture,
and only the rectangles around its edge pixels are read back. On a path,
the bevel band's inner edge (its distance from the nearest side) stays
whole pixels.

## Images

`Surface.image` paints an image from `App.images` over the colour and
gradient, with the fit modes of [image fills](image-fills.md) (#311):

```odin
skin := dagda.Surface{
    image = dagda.Surface_Image{
        id = SKIN, fit = .Nine_Slice,
        slice_left = 8, slice_top = 8, slice_right = 8, slice_bottom = 8,
    },
}
```

| `fit` | Paints |
| --- | --- |
| `.Stretch` (zero) | the image over the shape's whole bounding box |
| `.Fit` | the image at its aspect ratio, centred; the rest shows the colour |
| `.Tile` | the image repeated at its natural size, from the top-left |
| `.Nine_Slice` | corners at natural size, edges stretched along one axis, the centre stretched (or tiled with `slice_tile_center = true`) |
| `.Cover` | the image at its aspect ratio, covering the box, centred and cropped (#343; for avatars, see [Smooth images](smooth-images.md#avatars)) |

The values and meanings are those of `Graphic.image_fit`. The natural
size is the image's pixels divided by `Image_Source.scale`, so an @2x
asset with `scale = 2` keeps its corners the same size on a Retina
display. `slice_*` are insets in image pixels, divided by that scale.

The image box is the shape's bounds, and the shape clips it: a rounded
rectangle, an ellipse or a path shows only the part inside. On a button
the box is the button face, so a nine-slice image is the usual skin: the
face stretches with the button and the corners keep their size. Each
state slot can carry its own image, and a state with no slot of its own
falls back as described under [Buttons](#buttons).

Transparent image pixels show the colour (or gradient) underneath. With
a colour of alpha 0 they show what is behind the shape, so a skin can
leave its rounded corners transparent. A translucent pixel blends over
the colour.

An `id` that names no image in `App.images`, or one that does not
decode, paints the rest of the surface exactly as if `image` were `nil`.

The image is sampled per device pixel on the CPU and cached with the
rest of the surface, the way a #311 tile or nine-slice fill is, so the
software renderer and GPU renderers produce the same pixels at 1× and
2×. `Stretch` and `Fit` sample the nearest pixel too, unlike
`Graphic.image_fit`, which lets the renderer scale the texture.

## Buttons

`Button_Style` grows five fields, all `nil` unless the app sets them:

| Field | When it paints |
| --- | --- |
| `surface` | Normal, and a toggle that is On or Mixed |
| `hover_surface` | Hovered |
| `pressed_surface` | Pressed |
| `disabled_surface` | Disabled, including a disabled dropdown or colour-picker trigger |
| `pressed_offset` | Shifts the painted face while pressed |

An unset slot follows the same chain as the colours: `hover_surface`
defaults to `surface`, and `pressed_surface` to whatever hover paints.
A style that sets its own `hover` or `pressed` colour keeps that colour
for the state instead. So a skin can set only `surface`, and the face
stays while the button is pointed at and pressed. A nil
`disabled_surface` keeps the disabled colours.
Disabled wins over pressed, pressed over hover, hover over toggled.

`disabled_surface` and `pressed_offset` are not a face. A style that
sets only those leaves the enabled button looking as it did before,
including its toggle bar. Setting `surface` (or `hover_surface` or
`pressed_surface`) is a face: the built-in toggle bar steps aside and
the app draws the indicator, the same rule as an explicit fill.

`pressed_offset` is in the same units as the bevel width. A non-finite
component is ignored. The focus ring stays on the unshifted bounds.
The offset moves the face and the label. It does not move the shadow,
which stays under the unshifted bounds.

## Shadows

`Surface.shadow` is a `Maybe(Shadow)`. `nil`, the default, paints
nothing. On a canvas shape, `nil` leaves `Graphic.shadow` in place. An
explicit shadow replaces `Graphic.shadow`, and one that
`shadow_valid` rejects (alpha 0, a negative blur) paints nothing.
Lengths are the same unit as the bevel width.

Each button state carries its own shadow, because each state has its
own surface. A pressed surface with a smaller shadow, or with no
shadow, is what makes the button look pressed. Hover keeps the normal
shadow unless `hover_surface` sets another. The shadow is the same
#310 painter: the same blur, cache, read-back and sibling batch. A run
of buttons shares one read-back. A button with a pressed offset is
composited on its own, so the shadow is not baked under the shifted face.

```odin
raised := dagda.Surface{
    color = {200, 50, 40, 255},
    shadow = {offset = {0, 4}, blur = 10, color = {16, 24, 40, 110}},
}
pressed := raised
pressed.shadow = dagda.Shadow{offset = {0, 1}, blur = 2, spread = -2, color = {16, 24, 40, 80}}
```

## Host chrome

`Palette.chrome_bar_surface`, `chrome_popup_surface` and
`chrome_highlight_surface` (#313) paint the menu bar, the host's popups
(menus, lists, the colour picker, tooltips, KeyTip badges, the command
palette) and their highlighted rows with surfaces. See
[Themed host chrome](host-chrome.md#surfaces-on-host-chrome-313).

## What the driver reports

`inspect` and `tree` add `surface` for an element that sets one, or a
button style that sets a surface or a pressed offset. The object is
`state` (`normal`, `hover`, `pressed`, `disabled`, `toggled`), then
`pressed_offset` while that offset is applied, then `color`, `gradient`,
`bevel`, `image`, `shadow` and `backdrop_blur` when this state has a surface
of its own and that part paints. A `Graphic` that sets `backdrop_blur`
without an explicit `surface` also emits a synthetic `surface` (`state`:
`normal`, `color` from `Graphic.fill`, and `backdrop_blur`). An element
with no report keeps its previous JSON. Host chrome elements
(menu titles, menu rows, list options, swatches) add `"chrome"` after
`state`: `bar`, `popup` or `highlight`.

`image` is `{"id", "fit", "slice": {"left", "top", "right", "bottom",
"tile_center"}}`, with `fit` one of `stretch`, `fit`, `tile` and
`nine_slice`. `slice` is present for every fit. The id is reported
whether or not it names a loaded image.

A button shadow is also the element's `shadow`, the same object canvas
shadows use, so `tree`, `inspect` and `capture <id> --shadow` apply to it.
A surface that sets no shadow adds no `shadow` key inside `surface`. The
element's `shadow` is then `Graphic.shadow`, when that paints.

[`examples/surfaces`](../examples/surfaces/main.odin) is the gallery.
