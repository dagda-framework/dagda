# Smooth images, asynchronous decode and avatars (#343)

Photos and avatars look smooth when they are scaled, a large image never
stalls the window while it decodes, and an avatar can be masked to a
circle or a rounded square. Every option is a new field at the end of
`sdlhost.Image_Source`; an image that sets none of them loads and paints
exactly as before.

```odin
images = {
    // A photo: decoded on a worker, shrunk at decode time, sampled smooth.
    {id = PHOTO, format = .JPEG, bytes = photo_bytes,
     sampling = .Smooth, async = true, max_width = 1600,
     placeholder = {120, 130, 150, 255}},
    // An avatar: small enough to decode on the host thread.
    {id = FACE, format = .PNG, bytes = face_png, sampling = .Smooth},
}
```

## Sampling

`sampling: Image_Sampling` is `.Nearest` (the zero value) or `.Smooth`.

- **Nearest** is what every image had before: Stretch and Fit draw the
  uploaded texture with the renderer's nearest-pixel filter, and the
  CPU-painted modes (Tile, Nine-slice, image surfaces) take the nearest
  pixel. Use it for pixel art and icons drawn at whole multiples.
- **Smooth** paints on the CPU, as [image fills](image-fills.md) and
  [image surfaces](surfaces.md#images) do, so the software renderer and
  the GPU renderers produce the same pixels at every scale. A pixel
  is bilinear between the four nearest source pixel centres. When an
  image is drawn at less than half its size, the bilinear runs on a
  box-filtered mip level chosen so one device pixel covers one to two of
  its pixels, so a shrunken photo does not shimmer or alias. Filtering
  is on premultiplied alpha: transparent pixels never darken an edge.
  Tile and nine-slice keep each region's samples inside that region (a
  tiled region wraps), so corners never bleed into edges.

A smooth image keeps no GPU texture; it holds its pixels and mips on the
CPU. Its painted pixels are cached per element like image fills.

## Cover

`Image_Fit` (and `Graphic.image_fit`) gain `.Cover`, appended at the end.
The image keeps its aspect ratio and covers the whole box, centred, with
the overflow cropped. It is the fit for avatars and photo thumbnails.
Cover always paints on the CPU, whatever the sampling.

## Avatars

An avatar is an [image surface](surfaces.md#images) with `fit = .Cover`
on an ellipse (a circle when the bounds are square) or a rounded
rectangle. The shape clips the image with anti-aliased edges, and a
smooth image is filtered inside it:

```odin
avatar := dagda.Surface{image = dagda.Surface_Image{id = FACE, fit = .Cover}}
graphics = {
    {id = ID_AVATAR_CIRCLE, surface = avatar},                       // an .Ellipse element
    {id = ID_AVATAR_ROUNDED, corner_radius = 18, surface = avatar},  // a .Rectangle element
}
```

Leave the surface colour at alpha 0 so the corners outside the shape show
what is behind it, or give it a colour to show around a `.Fit` image.

## Asynchronous decode

With `async = true` the image is decoded on a worker thread the first
time it is drawn. Until it is ready, `placeholder` fills the element's
whole box (an alpha of 0 paints nothing), clipped like the image. When it
is ready, the host, on its own thread:

1. swaps the pixels into its cache (and uploads a texture for a nearest
   image),
2. calls `App.on_image(user_data, id, width, height, ok)`, where `ok` is
   false if the bytes could not be decoded and the size is the decoded
   one, after any downscale,
3. rebuilds, so the view or canvas builder sees what `on_image` changed,
   and paints the image.

The host copies the bytes before handing them to the worker, so the app
may replace or free them at any rebuild. Workers never touch SDL or the
app's borrowed tables (see the host-thread rule in
[AGENTS.md](../AGENTS.md)). Up to `IMAGE_DECODE_WORKERS` (2) workers run
per window and are started on first use; an app with no asynchronous
image starts none. A failed decode is remembered and not retried until
the image leaves `App.images`. An image removed from `App.images` while
it decodes is dropped when the decode finishes.

Headless runs (`--snap`, `--tree`, `--final-frame`) wait for the decodes
the first frame starts, so a snapshot shows the decoded pixels and stays
byte-identical from run to run.

## Decode-time downscaling

`max_width` and `max_height` (pixels; zero means no bound) shrink a
larger image when it is decoded, keeping its aspect ratio, with an exact
area filter. A 5472x3648 camera JPEG with `max_width = 1600` is stored
at 1600x1067: a twentieth of the memory, and no work per frame for the
pixels it dropped. The natural size in points is kept (the stored
`scale` grows by the same factor), so `Fit`, `Tile` and layout do not
change. Bound an image at about the largest size, in device pixels, it
will be drawn at.

## Memory cap

Decoded images (nearest or smooth, asynchronous or not) are cached under
`App.image_cache_max_bytes`: zero means `IMAGE_CACHE_DEFAULT_MAX_BYTES`
(256 MiB), negative means no cap. When a new image takes the cache over
the cap, the least recently drawn images are dropped, never one drawn in
the latest frame and never one still decoding. A dropped image decodes
again the next time it is drawn (asynchronously if it is `async`, with
its placeholder meanwhile).

## Example and tests

`examples/smooth-images` shows nearest and smooth faces side by side,
circle and rounded-square avatars, a circle cut from a wide photo, a
nearest and a smooth icon, four small avatars shrunk through the mips, a
smooth Fit photo, and a 20-megapixel JPEG (made in code at startup)
decoded on a worker, shrunk to 1600 pixels and painted with Cover.
`photo.status` reports `decoding` or `ready WxH`.

`examples/smooth-images/tests/e2e_smooth_images.py` checks the pixels at
1x and 2x on the software renderer, exact parity with Metal (macOS) or
OpenGL (Linux) in every smooth and avatar region, and, through the
driver's `perf` op on an `-o:speed` build, that every frame between the
decode being queued and the result being swapped in takes under a quarter
of the worst frame of the `--sync-decode` control, which stalls by the
whole decode. `dagda/sdlhost/image_smooth_test.odin` covers the filters,
Cover, the placeholder, failures, removal, shutdown while decoding and
the cache cap.
