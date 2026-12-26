#!/usr/bin/env python3
"""End-to-end test of examples/slide-inspector.

Drives the real app through --control-stdin (pointer clicks, hover, keys) and
through the driver socket with build/dagda-client (inspect, invoke, edits,
commit, capture), and checks pixels where it matters.

  discover   An agent finds every control by role: values on the controls
             themselves, ranges in tooltips, dropdown options and swatches as
             elements, and the advertised edits of sliders and colours.
  select     Slides are selected by click and by Up/Down; Alt+Down and
             Alt+Up move the selected slide; the driver selects by invoke.
  picker     Background colour by pointer: open, hover previews on the
             canvas, Escape restores, a swatch click commits; then by driver
             (swatch invoke, and set_color for a colour off the palette).
             The thumbnail's pixels follow every commit.
  slider     Corner radius by pointer (press on the track), by keyboard
             (Right, End, Home) and by driver (set_value); out-of-range and
             malformed values are refused.
  dependent  Duration is disabled for no transition (no actions, edits
             refused) and enabled again; gradient options and shadow blur
             appear only when they apply; the border colour is disabled at
             width 0 and the corner radius for an ellipse.
  groups     A collapsed group hides its controls (pointer and driver).
  agent      A driver-only restyle of one slide end to end, verified on the
             captured canvas and thumbnail.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/slide-inspector/tests/e2e_slide_inspector.py
"""

import json
import os
import runpy
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
TIMEOUT = 5.0
CASES = ["discover", "select", "picker", "slider", "dependent", "groups", "agent"]
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]

# IDs the example documents (examples/slide-inspector/model.odin, main.odin).
BG_COLOR, BG_END, BG_ANGLE, DURATION = 103, 104, 105, 108
TITLE_SIZE, TITLE_COLOR, TITLE_TEXT = 111, 112, 120
FILL, OPACITY, BORDER_COLOR, BORDER_WIDTH, RADIUS, SHADOW, SHADOW_BLUR = 133, 134, 135, 136, 137, 138, 139
PICKERS = [BG_COLOR, BG_END, TITLE_COLOR, 119, FILL, BORDER_COLOR]
PALETTE = {"White": "#FFFFFF", "Paper": "#F6F1E7", "Navy": "#1B2A4A", "Blue": "#2F6FE0", "Teal": "#14B8A6",
           "Green": "#22A06B", "Amber": "#F5B83D", "Red": "#E5484D", "Violet": "#8B5CF6", "Ink": "#0B1220"}
PALETTE_ORDER = ["White", "Paper", "Mist", "Slate", "Charcoal", "Ink", "Navy", "Blue", "Sky", "Teal", "Green",
                 "Lime", "Amber", "Orange", "Red", "Violet"]


def swatch(picker, name):
    return 1000 + 100 * PICKERS.index(picker) + PALETTE_ORDER.index(name)


def rgb(hex_):
    return tuple(int(hex_[i:i + 2], 16) for i in (1, 3, 5))


def near(a, b, tol=6):
    return all(abs(x - y) <= tol for x, y in zip(a, b))


def thumb(uid):
    return 10000 + 100 * uid


class App:
    def __init__(self, binary, client, env, tmp):
        self.client, self.tmp, self.shots = client, Path(tmp), 0
        self.sock = Path(tmp) / "app.sock"
        self.proc = subprocess.Popen(
            [str(binary), "--theme", "light", "--size", "1280x800", "--control-stdin", "--socket", str(self.sock)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.buf, self.lines = bytearray(), []

    # --- stdout and control-stdin ---
    def _pump(self, wait):
        ready, _, _ = select.select([self.proc.stdout.fileno()], [], [], max(0.0, wait))
        if ready:
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                raise EOFError(f"app exited: {self.proc.stderr.read().decode(errors='replace')}")
            self.buf.extend(chunk)
            while (nl := self.buf.find(b"\n")) >= 0:
                self.lines.append(self.buf[:nl].decode())
                del self.buf[: nl + 1]

    def drain(self):
        while select.select([self.proc.stdout.fileno()], [], [], 0)[0]:
            self._pump(0)

    def wait(self, pred, start=0):
        deadline = time.monotonic() + TIMEOUT
        while True:
            for line in self.lines[start:]:
                if pred(line):
                    return line
            if time.monotonic() > deadline:
                raise TimeoutError(f"no matching line in {self.lines[start:]}")
            self._pump(deadline - time.monotonic())

    def send(self, *cmds):
        for cmd in cmds:
            start = len(self.lines)
            self.proc.stdin.write((cmd + "\n").encode())
            self.proc.stdin.flush()
            line = self.wait(lambda l: l.startswith("CONTROL_"), start)
            assert line.startswith("CONTROL_OK"), (cmd, line)

    def changes(self, start):
        self.drain()
        return [l for l in self.lines[start:] if l.startswith("CHANGE ")]

    # --- driver ---
    def call(self, *args):
        out = subprocess.run([str(self.client), str(self.sock), *map(str, args)],
                             capture_output=True, text=True, timeout=TIMEOUT).stdout
        self.drain()
        return json.loads(out)

    def elements(self, role=None):
        resp = self.call("inspect", *([role] if role else []))
        assert resp.get("ok") is True, resp
        return resp["elements"]

    def el(self, key):
        """One element by ID (int) or by role (str, must be unique)."""
        if isinstance(key, int):
            found = [e for e in self.elements() if e["id"] == key]
        else:
            found = self.elements(key)
        assert len(found) == 1, (key, found)
        return found[0]

    def has(self, key):
        return any(e["id"] == key for e in self.elements())

    def text(self, key):
        return self.el(key)["text"]

    def invoke(self, el_id):
        resp = self.call("invoke", el_id, "activate")
        assert resp.get("ok") is True, (el_id, resp)

    def edit(self, el_id, name, value):
        rev = self.call("edits", el_id)["revision"]
        return self.call("commit", el_id, name, rev, "text", value)

    def capture_pixel(self, el_id, fx=0.5, fy=0.5):
        self.shots += 1
        path = self.tmp / f"cap{self.shots}.png"
        resp = self.call("capture", el_id, "--out", path)
        assert resp.get("ok") is True, resp
        w, h, px = decode_png_rgb(path)
        x, y = int(w * fx), int(h * fy)
        return tuple(px[(y * w + x) * 3:(y * w + x) * 3 + 3])

    # --- pointer ---
    def centre(self, el_id, fx=0.5):
        b = self.el(el_id)["bounds"]
        assert b["width"] > 0, (el_id, b)
        return b["x"] + b["width"] * fx, b["y"] + b["height"] / 2

    def click(self, el_id, fx=0.5):
        x, y = self.centre(el_id, fx)
        self.send(f"click {x} {y}")

    def hover(self, el_id):
        x, y = self.centre(el_id)
        self.send(f"hover {x} {y}")

    def selected_uid(self):
        on = [e for e in self.elements("slide.thumbnail") if e.get("toggle") == "on"]
        assert len(on) == 1, on
        return (on[0]["id"] - 10000) // 100

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)


def run(app, passed):
    app.wait(lambda l: l == "READY")

    # discover ----------------------------------------------------------------
    els = app.elements()
    roles = {e["role"] for e in els}
    for r in ("slide.layout", "slide.background.kind", "slide.background.color", "slide.transition",
              "slide.transition.duration", "slide.thumbnail", "slide.canvas.background", "inspector.tabs"):
        assert r in roles, r
    thumbs = app.elements("slide.thumbnail")
    assert [t["text"] for t in thumbs] == ["Quarterly update", "Where we are", "Customer growth", "Roadmap",
                                           "Risks and mitigations", "Questions"], thumbs
    assert app.selected_uid() == 2
    dur = app.el("slide.transition.duration")
    assert dur["text"] == "0.6 s" and "0.2 to 3.0 seconds" in dur["tooltip"]["text"], dur
    layout = app.el("slide.layout")
    assert layout["text"] == "Title and content" and layout["dropdown"]["selected"] == 401, layout
    options = app.elements("slide.layout.option")
    assert [o["text"] for o in options] == ["Title slide", "Title and content", "Two content", "Section header"]
    bg = app.el("slide.background.color")
    assert bg["color_picker"]["value"] == "#FFFFFFFF" and bg["text"] == "#FFFFFF", bg
    assert len(app.elements("slide.background.color.swatch")) == 16
    assert app.call("edits", DURATION)["edits"] == [{"name": "set_value", "argument": "text"}]
    assert app.call("edits", BG_COLOR)["edits"] == [{"name": "set_color", "argument": "text"}]
    passed.append("discover")

    # select ------------------------------------------------------------------
    start = len(app.lines)
    app.click(thumb(3))
    assert app.selected_uid() == 3 and app.text("inspector.title") == "Slide 3"
    app.send("key down")
    assert app.selected_uid() == 4, "Down selects the next slide"
    app.send("key up")
    assert app.selected_uid() == 3
    app.send("key alt+down")  # move "Customer growth" below "Roadmap"
    order = [t["text"] for t in app.elements("slide.thumbnail")]
    assert order[2:4] == ["Roadmap", "Customer growth"], order
    assert app.selected_uid() == 3 and app.text("editor.status").startswith("Slide 4 of 6")
    assert app.text(thumb(3)) == "Customer growth"
    app.send("key alt+up")
    order = [t["text"] for t in app.elements("slide.thumbnail")]
    assert order[2:4] == ["Customer growth", "Roadmap"], order
    app.invoke(thumb(2))
    assert app.selected_uid() == 2
    got = app.changes(start)
    assert got == ["CHANGE slide.selected 3 Local", "CHANGE slide.selected 4 Local", "CHANGE slide.selected 3 Local",
                   "CHANGE slide.order 4 Local", "CHANGE slide.order 3 Local", "CHANGE slide.selected 2 Driver"], got
    passed.append("select")

    # picker ------------------------------------------------------------------
    canvas_bg = app.el("slide.canvas.background")["id"]
    assert near(app.capture_pixel(canvas_bg, 0.05, 0.95), rgb("#FFFFFF"))
    app.click(BG_COLOR)
    assert app.el(BG_COLOR)["color_picker"]["expanded"] is True
    app.hover(swatch(BG_COLOR, "Violet"))
    assert near(app.capture_pixel(canvas_bg, 0.05, 0.95), rgb("#8B5CF6")), "hover previews on the canvas"
    app.send("key escape")
    assert app.el(BG_COLOR)["color_picker"]["expanded"] is False
    assert near(app.capture_pixel(canvas_bg, 0.05, 0.95), rgb("#FFFFFF")), "Escape restores"
    start = len(app.lines)
    app.click(BG_COLOR)
    app.click(swatch(BG_COLOR, "Red"))
    assert app.el(BG_COLOR)["color_picker"]["value"] == "#E5484DFF"
    assert near(app.capture_pixel(canvas_bg, 0.05, 0.95), rgb("#E5484D"))
    assert near(app.capture_pixel(thumb(2) + 1, 0.05, 0.95), rgb("#E5484D")), "thumbnail follows"
    app.invoke(swatch(BG_COLOR, "Teal"))
    assert app.text(BG_COLOR) == "#14B8A6"
    assert near(app.capture_pixel(thumb(2) + 1, 0.05, 0.95), rgb("#14B8A6"))
    assert app.edit(BG_COLOR, "set_color", "#123456").get("ok") is True
    assert app.el(BG_COLOR)["color_picker"]["value"] == "#123456FF"
    assert near(app.capture_pixel(thumb(2) + 1, 0.05, 0.95), (0x12, 0x34, 0x56))
    assert app.edit(BG_COLOR, "set_color", "teal-ish").get("ok") is False
    got = app.changes(start)
    assert got[0] == "CHANGE slide.background.color #E5484D Local", got
    assert got[1] == "CHANGE slide.background.color #14B8A6 Driver", got
    assert got[2].startswith("CHANGE slide.background.color #123456 "), got
    passed.append("picker")

    # slider ------------------------------------------------------------------
    app.click(app.el("inspector.tab.shape")["id"])
    assert app.text(RADIUS) == "12 px"
    track = app.el(RADIUS)["bounds"]
    # A press at the track's middle (the thumb travels its width less 16).
    app.send(f"click {track['x'] + 8 + (track['width'] - 16) * 0.5} {track['y'] + track['height'] / 2}")
    assert app.text(RADIUS) == "30 px", app.text(RADIUS)
    app.send("key right")
    assert app.text(RADIUS) == "32 px"
    app.send("key end")
    assert app.text(RADIUS) == "60 px"
    app.send("key home")
    assert app.text(RADIUS) == "0 px"
    assert app.edit(RADIUS, "set_value", "24").get("ok") is True
    assert app.text(RADIUS) == "24 px"
    assert app.edit(RADIUS, "set_value", "25 px").get("ok") is True  # snapped to the step
    assert app.text(RADIUS) == "26 px"
    assert app.edit(RADIUS, "set_value", "80").get("error") == "Not_Handled"
    assert app.edit(RADIUS, "set_value", "round").get("error") == "Not_Handled"
    assert app.text(RADIUS) == "26 px"
    passed.append("slider")

    # dependent ---------------------------------------------------------------
    # Duration: disabled for no transition (pointer on the dropdown).
    app.click(app.el("inspector.tab.slide")["id"])
    app.click(app.el("slide.transition")["id"])
    assert app.el("slide.transition")["dropdown"]["expanded"] is True
    app.click(app.elements("slide.transition.option")[0]["id"])  # None
    d = app.el(DURATION)
    assert d.get("disabled") is True and d["actions"] == [], d
    assert app.edit(DURATION, "set_value", "1.2").get("error") == "Not_Handled"
    assert app.call("invoke", DURATION, "activate").get("ok") is False  # refused by the host
    before = app.text(DURATION)
    app.click(DURATION, fx=0.9)  # a press on the track moves nothing
    assert app.text(DURATION) == before
    assert app.text("editor.status.transition") == "No transition"
    app.invoke(app.elements("slide.transition.option")[2]["id"])  # Push, by driver
    d = app.el(DURATION)
    assert "disabled" not in d and d["actions"] == ["activate"], d
    assert app.edit(DURATION, "set_value", "1.2").get("ok") is True
    assert app.text("editor.status.transition") == "Push transition, 1.2 s"
    # Gradient options appear only for a gradient.
    assert not app.has(BG_END) and not app.has(BG_ANGLE)
    app.click(app.el("slide.background.kind.gradient")["id"])
    assert app.has(BG_END) and app.text(BG_ANGLE) == "90°"
    app.invoke(app.el("slide.background.kind.solid")["id"])
    assert not app.has(BG_END) and not app.has(BG_ANGLE)
    # Shape tab: border colour, corner radius and shadow blur.
    app.invoke(app.el("inspector.tab.shape")["id"])
    assert app.el(BORDER_COLOR)["color_picker"]["enabled"] is False
    assert app.edit(BORDER_COLOR, "set_color", "#000000").get("error") == "Not_Handled"
    assert app.edit(BORDER_WIDTH, "set_value", "3").get("ok") is True
    assert app.el(BORDER_COLOR)["color_picker"]["enabled"] is True
    app.click(app.el("shape.kind.ellipse")["id"])
    assert app.el(RADIUS).get("disabled") is True
    assert app.call("invoke", RADIUS, "activate").get("ok") is False
    app.invoke(app.el("shape.kind.rectangle")["id"])
    assert "disabled" not in app.el(RADIUS)
    assert app.has(SHADOW_BLUR)
    app.click(SHADOW)
    assert app.el(SHADOW)["toggle"] == "off" and not app.has(SHADOW_BLUR)
    app.invoke(SHADOW)
    assert app.has(SHADOW_BLUR)
    passed.append("dependent")

    # groups ------------------------------------------------------------------
    corners = app.el("group.shape.corners")
    app.click(corners["id"])
    assert not app.has(RADIUS)
    app.invoke(corners["id"])
    assert app.has(RADIUS)
    passed.append("groups")

    # agent: a driver-only restyle of slide 4 --------------------------------
    start = len(app.lines)
    app.invoke(thumb(4))
    app.invoke(app.el("inspector.tab.slide")["id"])
    two = [o for o in app.elements("slide.layout.option") if o["text"] == "Two content"][0]
    app.invoke(two["id"])
    app.invoke(app.el("slide.background.kind.gradient")["id"])
    app.invoke(swatch(BG_COLOR, "Navy"))
    app.invoke(swatch(BG_END, "Violet"))
    assert app.edit(BG_ANGLE, "set_value", "45").get("ok") is True
    app.invoke(app.el("inspector.tab.text")["id"])
    assert app.edit(TITLE_TEXT, "set_text", "Roadmap ahead").get("ok") is True
    app.invoke(swatch(TITLE_COLOR, "Amber"))
    assert app.edit(TITLE_SIZE, "set_value", "56").get("ok") is True
    app.invoke(app.el("inspector.tab.shape")["id"])
    assert app.edit(FILL, "set_color", "#22A06B").get("ok") is True
    assert app.edit(RADIUS, "set_value", "40").get("ok") is True
    # Verify through inspect...
    assert app.text("editor.status") == "Slide 4 of 6  ·  Two content", app.text("editor.status")
    assert app.text(thumb(4)) == "Roadmap ahead"
    assert app.el("slide.canvas.title")["text"] == "Roadmap ahead"
    assert app.el(FILL)["color_picker"]["value"] == "#22A06BFF" and app.text(RADIUS) == "40 px"
    # ...and through pixels: the canvas and the thumbnail agree.
    shape_c = app.el("slide.canvas.shape")["id"]
    shape_t = thumb(4) + 2
    assert near(app.capture_pixel(shape_c), rgb("#22A06B")), app.capture_pixel(shape_c)
    assert near(app.capture_pixel(shape_t), rgb("#22A06B")), app.capture_pixel(shape_t)
    # The gradient runs Navy (top left, 45 degrees) to Violet (bottom right).
    for el_id in (canvas_bg, thumb(4) + 1):
        tl, br = app.capture_pixel(el_id, 0.03, 0.05), app.capture_pixel(el_id, 0.97, 0.95)
        assert near(tl, rgb("#1B2A4A"), 30) and near(br, rgb("#8B5CF6"), 30), (el_id, tl, br)
    got = [l.rsplit(" ", 1)[1] for l in app.changes(start)]
    assert len(got) >= 10 and set(got) == {"Driver"}, app.changes(start)
    passed.append("agent")


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env["DAGDA_CARET_BLINK"] = "0"
    with tempfile.TemporaryDirectory(prefix="dagda-slide-inspector-") as tmp:
        binary, client = Path(tmp) / "slide-inspector", Path(tmp) / "client"
        for pkg, out in (("examples/slide-inspector", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        app = App(binary, client, env, tmp)
        passed = []
        try:
            run(app, passed)
        except Exception as exc:
            import traceback
            traceback.print_exc()
            print(f"FAIL after {passed}: {exc!r}")
        finally:
            app.close()
    for name in passed:
        print(f"PASS {name}")
    print(f"{len(passed)}/{len(CASES)} slide inspector cases passed on {env['SDL_VIDEODRIVER']}")
    sys.exit(0 if passed == CASES else 1)


if __name__ == "__main__":
    main()
