# Shapes

Run `./scripts/odin.sh run examples/shapes -collection:dagda=.` from the repository root. Drag a shape to move it, drag a corner or side handle to resize it, and press Escape to cancel a drag. Space toggles the image between centered aspect fit and stretch.

Declare `.Rectangle`, `.Ellipse`, `.Line`, or `.Image` in the canvas. Supply a matching element ID in the borrowed `App.graphics` table. A transparent fill or stroke omits that paint. Stroke width and rectangle corner radius are measured in canvas units. An ellipse fills its bounds by default. An explicit positive radius caps its shorter semi-axis and keeps its proportions. A line's endpoints are fractions of its bounds and its stroke has square caps. All four kinds use the same rectangular bounds for driver hit-testing and selection, including transparent areas, so corner handles remain reachable.

For an image, set the graphic's `image_id` to a stable asset ID in `App.images`. Supply packed RGBA8 pixels plus dimensions, or PNG/JPEG bytes. Multiple elements can share an asset. Keep the tables and their backing bytes alive through the run, and refresh entries in the host-thread builder. Use a new asset ID when the pixels change. Resizing, moving, or rebuilding reuses the original texture. Clear a borrowed slot in place with `{}` to remove its asset. The next rebuild releases the texture when no populated slot has that asset ID. ID zero is valid.

The application owns the rectangles. The host captures the target and its edge region on press and delivers move, release, and cancel through `on_pointer`. Driver inspect reports the element kinds as `rectangle`, `ellipse`, `line`, and `image`.
