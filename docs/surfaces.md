# Surfaces

A surface is the painted face of a shape or a button (#312). It is a
colour, an optional gradient ([gradients](../examples/gradients/main.odin),
#264), an optional bevel and an optional shadow
([drop shadows](shadows.md), #310). Image fills (#311) are a later field
on the same struct, inserted before `shadow`; this release does not paint
an image. The host paints one surface from bottom to top: shadow, colour,
gradient, image, bevel. The bevel covers the image.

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
A gradient or a bevel is rasterized in device pixels, so a software
renderer and a GPU renderer match at 1× and 2×.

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

## What the driver reports

`inspect` and `tree` add `surface` for an element that sets one, or a
button style that sets a surface or a pressed offset. The object is
`state` (`normal`, `hover`, `pressed`, `disabled`, `toggled`), then
`pressed_offset` while that offset is applied, then `color`, `gradient`,
`bevel` and `shadow` when this state has a surface of its own and that
part paints. A button shadow is also the element's `shadow`, the same
object canvas shadows use, so `tree`, `inspect` and `capture <id> --shadow`
apply to it. An element with no report keeps its previous JSON. A
surface that sets no shadow adds no `shadow` key inside `surface`.
The element's `shadow` is then `Graphic.shadow`, when that paints.

[`examples/surfaces`](../examples/surfaces/main.odin) is the gallery.
