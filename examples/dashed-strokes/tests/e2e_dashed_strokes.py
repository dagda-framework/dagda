#!/usr/bin/env python3
"""Dashed strokes (#240): real PNG pixels and driver identity on dummy/offscreen.

At 1x and 2x (window density / zoom): dashed rectangle, radius-2/stroke-4
rectangle (rounded outer, square inner contour), dashed Frame over a filled
rectangle (hit-test passes through the decoration to the element beneath),
dashed line, rotated dashed rectangle (gaps show the fill), dashed ellipse,
solid fallback (gap=0), a tiny clamped pattern, and a shape clipped by the
canvas edge. One canvas element per shape: inspect reports exactly the
10 declared IDs.
"""
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
Window = runpy.run_path(str(ROOT / "examples/label-style/tests/e2e_label_style.py"))["Window"]
SHEET = (26, 31, 42)
STROKE = {
    "rect": (250, 240, 200), "radius": (255, 120, 120), "frame": (120, 220, 255),
    "line": (255, 180, 80), "ellipse": (180, 255, 160), "solid": (255, 90, 90),
    "tiny": (120, 240, 255), "rot": (255, 255, 120), "clip": (200, 200, 255),
}


def runs(shot, y, x0, x1, target, scale):
    out, cur, st = [], None, x0
    for x in range(x0, x1 + 1):
        on = shot.at(x, y) == target
        if cur is None:
            cur, st = on, x
        elif on != cur:
            out.append((cur, st, x - 1)); cur, st = on, x
    out.append((cur, st, x1))
    return out


def exercise(window, client, scale):
    window.wait(lambda line: line.startswith("Listening "))
    elements = window.inspect()
    # Driver ID count: ten declared elements, no per-dash helper elements.
    assert sorted(e["id"] for e in elements.values()) == list(range(1, 11)), elements.keys()
    assert len(elements) == 10
    shot = window.shot(scale)

    def expect(x, y, rgb):
        assert shot.at(x, y) == rgb, (scale, x, y, shot.at(x, y), rgb)

    # Dashed rectangle: dash at the contour start, then a gap showing fill.
    top = runs(shot, 21, 30, 110, STROKE["rect"], scale)
    assert top[0][0] and top[1][0] is False and top[2][0], top
    expect(50, 25, (16, 60, 120))           # interior fill below the stroke
    expect(50, 21, (16, 60, 120))           # top-border gap shows the fill, not the backdrop
    expect(21, 60, STROKE["rect"])           # left contour dash
    # Radius 2 with stroke 4: rounded outer / square inner still dashes.
    rad = runs(shot, 21, 214, 290, STROKE["radius"], scale)
    assert rad[0][0] and rad[1][0] is False and rad[2][0], rad
    # Frame dashes over the filled rectangle beneath; centre hit-tests
    # through the decoration to dash.under (id 4), never the frame (id 5).
    frm = runs(shot, 131, 24, 100, STROKE["frame"], scale)
    assert frm[0][0] and frm[1][0] is False and frm[2][0], frm
    expect(33, 131, SHEET)                   # transparent fill: gap reveals the backdrop
    expect(95, 172, (90, 40, 140))
    code, hit = run_client_at(window, client, scale)
    assert hit == 4, hit
    # Dashed line: on at the start point, off in the first gap, on later,
    # and the final dash reaches the endpoint.
    expect(202, 132, STROKE["line"])
    expect(215, 136, SHEET)
    expect(280, 163, STROKE["line"])
    expect(368, 199, STROKE["line"])
    # Rotated dashed rectangle: scanning the rotated top contour (mid-band)
    # finds both stroke dashes and gaps showing the exact fill, as at zero
    # angle. (A scan, not one edge pixel: window screenshots can shift an
    # exact contour-boundary pixel by one device pixel.)
    import math
    cs, sn = math.cos(math.radians(25)), math.sin(math.radians(25))
    def rot(px_, py_):
        dx, dy = px_ - 370, py_ - 267
        return (370 + dx * cs - dy * sn, 267 + dx * sn + dy * cs)
    seen = {"stroke": 0, "fill": 0}
    for s_ in range(2, 138, 2):
        gx, gy = rot(300 + s_, 236.5)
        c = shot.at(gx, gy)
        if c == STROKE["rot"]:
            seen["stroke"] += 1
        elif c == (20, 100, 60):
            seen["fill"] += 1
    assert seen["stroke"] >= 5 and seen["fill"] >= 5, seen
    expect(370, 267, (20, 100, 60))
    found_stroke = any(shot.at(x, y) == STROKE["rot"]
                       for x in range(310, 440, 3) for y in range(215, 315, 3))
    assert found_stroke, "rotated dashed stroke not found"
    # Dashed ellipse: stroke at the rightmost and top contour points.
    expect(159, 279, STROKE["ellipse"])
    expect(89, 236, STROKE["ellipse"])
    expect(89, 279, (30, 50, 30))
    # Solid fallback (gap=0): the whole top contour is stroke.
    solid = runs(shot, 321, 195, 305, STROKE["solid"], scale)
    assert solid == [(True, 195, 305)], solid
    # Tiny dash+gap with a sub-pixel (0.5) stroke: clamped to a bounded
    # dotted pattern (one device pixel per phase), still alternating with
    # no long runs on some device row of the top contour.
    found = False
    for dev_y in range(int(319 * scale), int(324 * scale)):
        dev = [tuple(shot.px[(dev_y * shot.w + x) * 3:(dev_y * shot.w + x) * 3 + 3])
               for x in range(int(345 * scale), int(375 * scale))]
        on = sum(1 for c in dev if c == STROKE["tiny"])
        longest, cur = 0, 0
        for c in dev:
            cur = cur + 1 if c == STROKE["tiny"] else 0
            longest = max(longest, cur)
        if on >= 5 and len(dev) - on >= 5 and longest <= 2:
            found = True
            break
    assert found, f"no dotted sub-pixel row at scale {scale}"
    # Clipped at the canvas edge: fill reaches the last canvas column.
    expect(478, 60, (60, 30, 90))
    expect(445, 21, STROKE["clip"])


def run_client_at(window, client, scale):
    x, y = 95 * scale, 172 * scale
    proc = subprocess.run([str(client), str(window.sock), "hit-test", str(x), str(y)],
                          capture_output=True, text=True, timeout=10)
    result = json.loads(proc.stdout)
    assert result.get("ok") is True, result
    return proc.returncode, result["id"]


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    compiler = env.get("ODIN", str(ROOT / "scripts/odin.sh"))
    with tempfile.TemporaryDirectory(prefix="dagda-dashed-") as tmp:
        tmp = Path(tmp)
        binary, client = tmp / "dashed-strokes", tmp / "client"
        for package, out in (("examples/dashed-strokes", binary), ("examples/dagda-client", client)):
            subprocess.run([compiler, "build", package, f"-collection:dagda={ROOT}", f"-out:{out}"],
                           cwd=ROOT, check=True)
        for scale in (1, 2):
            win = Window(binary, client, f"{480 * scale}x{360 * scale}", env, tmp)
            try:
                exercise(win, client, scale)
            finally:
                win.close()
    print("dashed strokes: all pixel/driver checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
