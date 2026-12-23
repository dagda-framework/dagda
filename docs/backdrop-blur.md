# In-Window Backdrop Blur

In-window backdrop blur blurs pixels already painted behind an element inside
the same Dagda window, clips the blurred result strictly inside the element's
shape (including circular and continuous G² rounded corners, ellipses, paths,
and rotated shapes), and overlays a translucent tint before painting borders,
surface effects, and child content on top.

## Core API (`dagda.Backdrop_Blur`)

`Backdrop_Blur` lives in `package dagda` (`dagda/backdrop_blur.odin`):

```odin
Backdrop_Blur :: struct {
	radius:   f32,          // blur radius in logical/canvas points (> 0, clamped to 64)
	tint:     Color,        // straight-alpha tint composited over the blurred backdrop
	fallback: Maybe(Color), // optional deterministic colour when blur is unavailable or disabled
}
```

- `radius`: blur radius in logical points (or canvas units on a canvas, scaled
  like `corner_radius`). Values above `BACKDROP_BLUR_MAX_RADIUS` (`64`) are
  clamped. On a live GPU path, `radius <= 0` (or non-finite) skips the blur
  passes and paints `tint` directly so animating `radius` smoothly up from `0`
  has no visual pop; on software/`--snap`/high-contrast fallback paths it paints
  the deterministic `fallback` colour.
- `tint`: straight-alpha colour composited over the blurred backdrop inside the
  element's shape.
- `fallback`: optional explicit colour used whenever live blur is unavailable or
  disabled. When omitted, `dagda.backdrop_blur_fallback_color` elevates
  `tint.a` to at least `BACKDROP_BLUR_FALLBACK_MIN_ALPHA` (`232`) so frosted
  panels and popovers stay legible over busy backgrounds (a zero-alpha `tint`
  remains transparent).

## Attaching Backdrop Blur

`backdrop_blur: Maybe(dagda.Backdrop_Blur)` can be attached in four places:

1. **`sdlhost.Graphic.backdrop_blur`** — on `.Rectangle`, `.Ellipse`, `.Path`,
   or `.Frame` elements, respecting `corner_radius`, `corner_style`
   (`.Circular` or `.Continuous`), rotation, `shadow`, and element `opacity`
   (including enter/exit fades).
2. **`dagda.Surface.backdrop_blur`** — on any `Graphic.surface`, taking
   precedence over `Graphic.backdrop_blur`, and composing cleanly beneath
   optional `Surface.gradient`, `Surface.bevel`, `Surface.image`, and
   `Surface.color` layers.
3. **`dagda.Button_Style` surfaces** — via `surface`, `hover_surface`,
   `pressed_surface`, or `disabled_surface`.
4. **Host chrome surfaces (`dagda.Palette`)** — via `chrome_popup_surface`,
   `chrome_bar_surface`, or `chrome_highlight_surface`, giving built-in
   popovers, menus, dropdowns, tooltips, colour pickers, and the command
   palette frosted glass automatically.

When an element or host chrome popup has both a drop `shadow` and a
`backdrop_blur`, the host captures the clean scene behind it *before* painting
its shadow so the blurred glass never absorbs its own drop shadow. (Built-in
overlays fading out—popovers, menus, dropdowns, and tooltips—capture their
exit texture once at dismissal, so their backdrop stays frozen during the
short exit fade.)

Driver `inspect` and `tree` report `backdrop_blur` inside the element's
`"surface"` object whether it was attached via `Surface.backdrop_blur`,
`Graphic.backdrop_blur`, `Button_Style`, or a `Palette` chrome surface.
When a `Graphic` sets `Graphic.backdrop_blur` without an explicit
`Graphic.surface`, the host emits a synthetic `"surface"` object with
`"state": "normal"`, `"color"` taken from `Graphic.fill`, and
`"backdrop_blur"` (`{"radius", "tint", "fallback"?}`).

## Rendering Paths

### Live GPU path (OpenGL, Metal, Direct3D, Vulkan)

On hardware-accelerated SDL3 renderers, the host captures the expanded blur
footprint from the active scene render target (`h.damage.target` when dirty
regions are active, or a cached scene render target when dirty regions are
disabled) with clamp-to-edge padding, runs a multi-pass 5-tap pyramid
downsample/upsample blur (center + 4 diagonal bilinear taps with equal 1/5
running-average weights) via SDL3 render targets with `SDL_SCALEMODE_LINEAR`,
overlays `tint`, masks the result to a position-independent cached
anti-aliased shape silhouette, and composites it at the element's `opacity`.
When `radius <= 0`, the blur pyramid is skipped and `tint` is painted directly
for smooth radius animations.

### Deterministic software / `--snap` fallback

On the software renderer (used by `--snap`, `--final-frame`, headless runs, and
`sdlhost.render_png`), when system high-contrast mode is active
(`Contrast_Mode.High`), or when `DAGDA_BACKDROP_BLUR=0` is set, the host paints
the deterministic solid/tinted fallback colour (`backdrop_blur_fallback_color`)
clipped to the exact same anti-aliased shape so headless snapshots stay 100%
byte-identical across machines.

The environment variable `DAGDA_BACKDROP_BLUR` overrides the selection for
diagnostics and testing (read once per `Host` and cached for that host's
lifetime):

- `DAGDA_BACKDROP_BLUR=0` (or `off`, `fallback`): force the deterministic
  fallback even on GPU renderers.
- `DAGDA_BACKDROP_BLUR=1` (or `on`, `force`): force the live multi-pass blur
  even on the software renderer.

## Dirty-Region Tracking

In `dagda/sdlhost/damage.odin`, each active live blurred element registers its
expanded blur footprint (`bounds` expanded by `dagda.backdrop_blur_halo_px`).
Whenever *any* tile overlapping that expanded footprint becomes dirty—including
when an element strictly behind the blurred panel or inside its blur halo
changes without modifying the blurred panel itself—all tiles in the footprint
are marked dirty and coalesced into a single unsplit dirty rectangle so partial
repaints remain pixel-identical to full repaints under `DAGDA_DAMAGE_CHECK=1`.

## Example

Build and inspect the interactive demo:

```sh
./scripts/odin.sh build examples/backdrop-blur -collection:dagda=. -out:build/backdrop-blur
./build/backdrop-blur --dark --snap build/backdrop-blur-dark.png
./build/backdrop-blur --light --snap build/backdrop-blur-light.png
python3 examples/backdrop-blur/tests/e2e_backdrop_blur.py
```
