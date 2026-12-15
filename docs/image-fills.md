# Tile and nine-slice image fills (#311)

`Graphic.image_fit` gains two values, appended after the existing ones:

```odin
image_fit: enum {Stretch, Fit, Tile, Nine_Slice}
```

`Stretch` and `Fit` paint exactly as before. The new modes fill any size
without distortion: `Tile` for textures (linen, paper, leather) and
`Nine_Slice` for framed artwork whose corners must keep their size.

## Image scale

An image declares its density with a new last field on `Image_Source`:

```odin
scale: f32 // pixels per logical point; zero/unset means 1, use 2 for @2x
```

The image's natural size in logical points is `pixels / scale`. A 16×16
asset with `scale = 2` is an 8-point image, so it tiles at the same size
as an 8×8 asset at scale 1, and its nine-slice corners are not doubled on
a Retina display. `Fit` uses the same natural size. Invalid scales
(zero, negative, NaN or infinite) mean 1.

## Tile

```odin
{id = 2, image_id = 1, image_fit = .Tile}
```

The image repeats at its natural size, anchored to the element's
top-left corner, with no gaps. Zoom and window density scale the tile
with the canvas, like stroke widths.

## Nine-slice

```odin
{id = 4, image_id = 3, image_fit = .Nine_Slice,
 slice_left = 8, slice_top = 8, slice_right = 8, slice_bottom = 8}
```

The four new `Graphic` fields `slice_left`, `slice_top`, `slice_right`
and `slice_bottom` are insets in **image pixels**, divided by the image
scale. Corners draw at their natural size, edges stretch along their
one axis, and the centre stretches in both. Set the new last field
`slice_tile_center = true` to tile the centre at natural size instead.
When the element is smaller than the corners, the corners scale down
proportionally and the centre disappears. Insets outside the image are
clamped into it, proportionally when both sides together are too large.

## Painting

Both modes honour corner radius clipping (`corner_radius`), opacity,
rotation and zoom like the existing modes. The whole filled area is
rasterized on the CPU into one texture, as gradients are (#264), and
blitted 1:1, so there are no seams between tiles or slices at fractional
scales and the pixels are identical on the software and GPU renderers
at 1×, 1.5× and 2×. Rasterized fills are cached under the same
entry/byte budget shape as gradients.

## Upgrade note

Named-field literals are unaffected. Positional `Graphic` literals must
append five zero values (keeping any nine-slice off until `image_fit`
says otherwise), and positional `Image_Source` literals one trailing
zero for `scale`; see [Upgrading](upgrading.md).

## Example

`examples/image-fills` shows a tiled checker, the same checker as an
@2x asset, a nine-slice frame with stretched and tiled centres, a frame
smaller than its corners, a rounded tile and a rotated tile.
`examples/image-fills/tests/e2e_image_fills.py` checks exact pixels on
the dummy/software backend at 1× and 2×, and
`dagda/sdlhost/image_fill_test.odin` covers 1.5×, fractional origins and
the axis maths in unit tests.

## Smooth sampling and Cover

Fills sample the nearest image pixel. An image with
`Image_Source.sampling = .Smooth` is filtered instead, in the same CPU
raster, and `image_fit = .Cover` crops the image to cover the element;
see [Smooth images](smooth-images.md) (#343).
