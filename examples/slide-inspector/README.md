# Slide inspector

A presentation editor's slide inspector, built only from what Dagda offers today: the `controls` package, the host's colour pickers, dropdowns, tooltips and gradients, and advertised edits for agents.

- **Left:** one thumbnail per slide. Each is drawn from the same model as the canvas, so every change shows in both at once. Click a slide, or use Up and Down, to select it. Alt+Up and Alt+Down move the selected slide, as do **Move up** and **Move down** on the toolbar.
- **Centre:** the selected slide, with its title, body and one shape.
- **Right:** the inspector, in three tabs of collapsible groups:
  - **Slide:** layout; background (solid or gradient, colour, end colour, angle); transition (effect and duration).
  - **Text:** title text; title font, size, colour, alignment and weight; body size and colour.
  - **Shape:** rectangle or ellipse; fill colour and opacity; border width and colour; corner radius; drop shadow and blur.
- **Dependent controls:**
  - The end colour and angle appear only for a gradient. The blur appears only with a shadow.
  - The duration is disabled when the transition is None. The border colour is disabled at width 0, and the corner radius for an ellipse.
  - A disabled control is shown faded, offers no actions, is skipped by Tab and refuses driver edits.

Colours come from the host colour picker (`dagda/color_picker.odin`). Each colour button opens the deck's palette of 16 swatches plus **More colours…**. Hovering a swatch previews it on the slide, and Escape puts the slide back.

```sh
./scripts/odin.sh build examples/slide-inspector -collection:dagda=. -out:build/slide-inspector
./build/slide-inspector                                    # light/dark follow the system
./build/slide-inspector --theme dark --tab shape --slide 5 --snap build/slides.png --tree build/slides.json
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/slide-inspector/tests/e2e_slide_inspector.py
```

`--theme light|dark`, `--tab slide|text|shape` and `--slide N` choose the first frame. Every other flag is a host flag (`--size`, `--snap`, `--tree`, `--socket`, `--control-stdin`). The app prints `READY`, then one line per change: `CHANGE <role> <value> <Local|Driver>`.

## How an agent drives it

Everything the inspector shows has a stable ID and a role named after what it edits, such as `slide.background.color`, `slide.transition.duration`, `text.title.size` and `shape.corner_radius`. An agent changes these controls in four ways:

| Control | How a driver changes it |
| --- | --- |
| Thumbnail, tab, group header, segment, checkbox, switch | `invoke <id> activate`, the same handler a click reaches |
| Dropdown (layout, transition, font) | `invoke <option id> activate`. The options are listed as elements (`slide.layout.option`, ...) whether or not the list is open. |
| Colour | `invoke <swatch id> activate` (`slide.background.color.swatch`, ...), or the `set_color` edit with any `#RRGGBB` |
| Slider | the `set_value` edit, for example `24`, `24 px` or `0.6s`, snapped to the step. A value out of range is refused. |
| Title text | the `set_text` edit |

`inspect <role>` reports each control's value on the control itself:
- **Slider:** `"text":"0.6 s"`.
- **Colour button:** `"text":"#2F6FE0"` and `"color_picker":{"value":"#2F6FE0FF",...}`.
- **Dropdown:** `"dropdown":{"selected":<option id>}` and its text.
- **Toggle:** `"toggle":"on|off"`.
- **Thumbnail:** the selected thumbnail is the one with `"toggle":"on"`.
- **Disabled control:** `"disabled":true` and `"actions":[]`.

A slider's range, step and unit are in its tooltip (`"tooltip":{"text":"Transition duration: 0.2 to 3.0 seconds, step 0.1. Set with the set_value edit"}`).

A restyle of slide 4, using the driver only. The inspector builds only the open tab, so the agent opens a tab before it uses that tab's controls:

```sh
SOCK_DIR=$(mktemp -d /tmp/dagda-slides.XXXXXX)
SOCK=$SOCK_DIR/app.sock
SDL_VIDEODRIVER=dummy ./build/slide-inspector --theme light --socket "$SOCK" &
APP=$!
for _ in $(seq 100); do [ -S "$SOCK" ] && break; sleep 0.1; done
C=./build/dagda-client

$C "$SOCK" inspect slide.thumbnail          # ids 10100..10600, text = slide titles
$C "$SOCK" invoke 10400 activate            # select "Roadmap"
$C "$SOCK" inspect slide.layout.option      # 400..403
$C "$SOCK" invoke 402 activate              # Two content
$C "$SOCK" invoke 102 activate              # background: Gradient (the end colour and angle appear)
$C "$SOCK" inspect slide.background.end_color.swatch
$C "$SOCK" invoke 1115 activate             # end colour: Violet
$C "$SOCK" edits 105                        # {"revision":N,"edits":[{"name":"set_value","argument":"text"}]}
$C "$SOCK" commit 105 set_value N text 45   # angle 45 degrees (N from edits)
$C "$SOCK" invoke 37 activate               # the Shape tab
$C "$SOCK" commit 133 set_color N text '#22A06B'   # fill, any colour
$C "$SOCK" commit 137 set_value N text 40          # corner radius
$C "$SOCK" capture 6000 --out build/slide-canvas.png       # the canvas slide
$C "$SOCK" capture 10400 --out build/slide-thumbnail.png   # its thumbnail: same colours
kill "$APP"; wait "$APP"; rmdir "$SOCK_DIR"
```

Each `commit` needs the current revision from `edits <id>`; the `dagda edit` command ([docs/cli.md](../../docs/cli.md)) reads it for you. The test's `agent` case runs this restyle. It then checks the pixels of the canvas and the thumbnail: the shape's fill, and the gradient's two ends.

## Test

`tests/e2e_slide_inspector.py` runs the app headless and drives it with pointer and key lines on `--control-stdin` and with `dagda-client`. It covers:
- discovery by role;
- selecting slides by click, keyboard and driver, and reordering them with Alt+Up and Alt+Down;
- the background colour by pointer (with hover preview and Escape) and by driver (swatch invoke and `set_color`), with the thumbnail's pixels checked after each commit;
- the corner radius by pointer press, keyboard (Right, End, Home) and `set_value`, with bad values refused;
- every dependent control enabling, disabling, showing and hiding;
- collapsible groups;
- the driver-only restyle above.
