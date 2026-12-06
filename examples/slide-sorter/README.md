# Slide sorter

A canvas builder that adapts its layout to the window (issue #188).

`sdlhost.current_viewport()` returns the logical window size, in points, that the frame being built is resolved against. It is available inside `App.view` and `App.canvas` builders only: on the first frame, after every resize, and after fullscreen changes. Anywhere else, including action handlers and other threads, it returns `ok = false`.

This example declares `canvas.size` equal to the viewport, so one canvas point maps to one window point. It fits as many 16:9 previews of at least 240 points as the width allows. A 560-point window shows two columns; at 1180 points there are four. Pointer presses, driver `hit-test`, `inspect` bounds and `invoke` all see the layout of the latest build.

```odin
canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	vp, ok := sdlhost.current_viewport()
	if !ok || vp.width <= 0 { vp = {1180, 720} } // minimized
	cols := clamp(int((vp.width - GAP) / (MIN_TILE + GAP)), 1, MAX_COLS)
	// ... place tiles ...
	return {size = vp, elements = ...}
}
```

Notes:
- `Canvas_Proc` keeps its signature, so existing builders compile unchanged.
- The size can be zero while a window is minimized.
- A visible menu bar overlays the top `sdlhost.MENU_BAR_HEIGHT` points; it does not shrink the viewport.
- If the rows are taller than the window, this example makes the canvas taller, and the host fits it by scaling down. A real sorter would scroll instead.

Output: `READY`, `LAYOUT <cols> <W>x<H>` when the layout changes, `SELECT <n> Local|Driver`.

```sh
./scripts/odin.sh run examples/slide-sorter -collection:dagda=. -- --size 560x720
SDL_VIDEODRIVER=dummy python3 examples/slide-sorter/tests/e2e_slide_sorter.py
SDL_VIDEODRIVER=offscreen python3 examples/slide-sorter/tests/e2e_slide_sorter.py
```
