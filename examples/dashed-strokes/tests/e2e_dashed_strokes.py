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
import math
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
Window = runpy.run_path(str(ROOT / "examples/label-style/tests/e2e_label_style.py"))["Window"]
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]
SHEET = (26, 31, 42)
STROKE = {
    "rect": (250, 240, 200), "radius": (255, 120, 120), "frame": (120, 220, 255),
    "line": (255, 180, 80), "ellipse": (180, 255, 160), "solid": (255, 90, 90),
    "tiny": (120, 240, 255), "rot": (255, 255, 120), "clip": (200, 200, 255),
    "level": (255, 0, 0), "level_dashed": (0, 200, 255),
    "upright": (255, 0, 255), "upright_dashed": (0, 255, 0),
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
    # Driver ID count: fourteen declared elements, no per-dash helper elements.
    assert sorted(e["id"] for e in elements.values()) == list(range(1, 15)), elements.keys()
    assert len(elements) == 14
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
    check_axis_lines(shot, scale)
    check_axis_line_driver(window, client, scale, tmp_dir=window.tmp)


def check_axis_line_driver(window, client, scale, tmp_dir):
    """Driver tree, capture and hit-test for level and upright lines (#335)."""
    s = scale

    def client_json(*args):
        proc = subprocess.run([str(client), str(window.sock), *args],
                              capture_output=True, text=True, timeout=10, check=True)
        res = json.loads(proc.stdout)
        assert res.get("ok") is True, (args, res)
        return res

    # tree reports stroked drawn/drawn_pixels for 11..14 while keeping
    # declared bounds and leaving other elements (including sloped line 6) unchanged.
    tree = client_json("tree")
    by_id = {e["id"]: e for e in tree["elements"]}
    assert by_id[6]["drawn"] == {"x": 200 * s, "y": 130 * s, "width": 170 * s, "height": 70 * s}, by_id[6]
    assert by_id[3]["drawn"] == {"x": 400 * s, "y": 20 * s, "width": 80 * s, "height": 84 * s}, by_id[3]

    cases = (
        # id, name, centre, miss_pt, drawn_logical, solid
        (11, "level", (230 * s, 230 * s), (230 * s, 224 * s),
         {"x": 180 * s, "y": 228 * s, "width": 100 * s, "height": 4 * s}, True),
        (12, "level_dashed", (230 * s, 270 * s), (230 * s, 276 * s),
         {"x": 180 * s, "y": (270 - 1.5) * s, "width": 100 * s, "height": 3 * s}, False),
        (13, "upright", (400 * s, 155 * s), (394 * s, 155 * s),
         {"x": 398 * s, "y": 115 * s, "width": 4 * s, "height": 80 * s}, True),
        (14, "upright_dashed", (440 * s, 155 * s), (434 * s, 155 * s),
         {"x": (440 - 1.5) * s, "y": 115 * s, "width": 3 * s, "height": 80 * s}, False),
    )
    for eid, name, (cx, cy), (mx, my), want_drawn, solid in cases:
        el = by_id[eid]
        assert el["drawn"] == want_drawn, (eid, s, el["drawn"], want_drawn)
        want_px = {
            "x": math.floor(want_drawn["x"]),
            "y": math.floor(want_drawn["y"]),
            "width": math.ceil(want_drawn["x"] + want_drawn["width"]) - math.floor(want_drawn["x"]),
            "height": math.ceil(want_drawn["y"] + want_drawn["height"]) - math.floor(want_drawn["y"]),
        }
        assert el["drawn_pixels"] == want_px, (eid, s, el["drawn_pixels"], want_px)

        # hit-test on centre returns eid; just outside misses.
        ht = client_json("hit-test", str(cx), str(cy))
        assert ht["id"] == eid, (eid, s, ht)
        ht_miss = client_json("hit-test", str(mx), str(my))
        assert ht_miss["id"] is None, (eid, s, ht_miss)

        # capture <id> returns the line's stroke band PNG.
        out_png = tmp_dir / f"cap-{eid}-{s}x.png"
        cap = client_json("capture", str(eid), "--out", str(out_png))
        assert cap["rect"] == want_drawn, (eid, s, cap)
        assert cap["rect_pixels"] == want_px, (eid, s, cap)
        w, h, px = decode_png_rgb(out_png)
        assert (w, h) == (want_px["width"], want_px["height"]), (eid, s, (w, h), want_px)
        color = STROKE[name]
        pixels = [tuple(px[i:i + 3]) for i in range(0, len(px), 3)]
        if solid:
            assert all(p == color for p in pixels), (eid, s, "non-stroke pixel in solid capture")
        else:
            assert color in pixels and SHEET in pixels, (eid, s, "dashed capture missing stroke or gap")


def band(centre, width, scale):
    """Device pixels [lo, hi) whose centres lie in centre +- width/2."""
    return (math.ceil((centre - width / 2) * scale - 0.5),
            math.ceil((centre + width / 2) * scale - 0.5))


def check_axis_lines(shot, scale):
    """Level and upright lines (#320): the stroke band across the line, the
    bounds along it, solid or dashed (10 on, 6 off), nothing outside."""
    s = scale

    def dev(x, y):
        i = (y * shot.w + x) * 3
        return tuple(shot.px[i:i + 3])

    def ink_in(color, x0, y0, x1, y1):
        return [(x, y) for y in range(y0, y1) for x in range(x0, x1) if dev(x, y) == color]

    lines = (
        # name, upright, across centre, along start, length, stroke width, dashed
        ("level", False, 230, 180, 100, 4, False),
        ("level_dashed", False, 270, 180, 100, 3, True),
        ("upright", True, 400, 115, 80, 4, False),
        ("upright_dashed", True, 440, 115, 80, 3, True),
    )
    for name, upright, centre, start, length, width, dashed in lines:
        color = STROKE[name]
        lo, hi = band(centre, width, s)
        a0, a1 = start * s, (start + length) * s
        # Search well beyond the band and the ends.
        pad = 8 * s
        if upright:
            found = ink_in(color, lo - pad, a0 - pad, hi + pad, a1 + pad)
            across = [x for x, _ in found]
            along = [y for _, y in found]
        else:
            found = ink_in(color, a0 - pad, lo - pad, a1 + pad, hi + pad)
            across = [y for _, y in found]
            along = [x for x, _ in found]
        assert found, (name, scale, "draws nothing")
        assert min(across) == lo and max(across) == hi - 1, (name, scale, min(across), max(across), lo, hi)
        assert min(along) >= a0 and max(along) < a1, (name, scale, min(along), max(along), a0, a1)
        assert hi - lo == width * s, (name, scale, lo, hi)

        def at(t, j):  # t along the line in canvas units, j a device row/column across it
            d = int((start + t) * s)
            return dev(j, d) if upright else dev(d, j)

        if not dashed:
            assert len(found) == length * s * (hi - lo), (name, scale, len(found))
            continue
        # Whole-pixel dashes: every dash is exactly its length (10, or what
        # is left at the end) on every row of the band, on every renderer.
        for j in range(lo, hi):
            runs_ = []
            for t in range(0, length * s):
                d = start * s + t
                on = (dev(j, d) if upright else dev(d, j)) == color
                if on and (not runs_ or runs_[-1][1] != t):
                    runs_.append([t, t + 1])
                elif on:
                    runs_[-1][1] = t + 1
            want = [[k * 16 * s, min(k * 16 + 10, length) * s] for k in range((length + 15) // 16)]
            assert runs_ == want, (name, scale, j, runs_, want)
        k = 0
        while k * 16 < length:
            for j in range(lo, hi):
                assert at(k * 16 + min(5, (length - k * 16) / 2), j) == color, (name, scale, "dash", k, j)
                if k * 16 + 13 < length:
                    assert at(k * 16 + 13, j) == SHEET, (name, scale, "gap", k, j)
            k += 1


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
        # Headless --tree reports the same stroked drawn bounds for 11..14 and
        # leaves non-axis elements (1..10, including sloped line 6) unchanged.
        tree_path = tmp / "tree.json"
        subprocess.run([str(binary), "--tree", str(tree_path)], env=env, check=True)
        tree = json.loads(tree_path.read_text())
        by_id = {e["id"]: e for e in tree["elements"]}
        assert by_id[6]["drawn"] == {"x": 200, "y": 130, "width": 170, "height": 70}, by_id[6]
        assert by_id[11]["drawn"] == {"x": 180, "y": 228, "width": 100, "height": 4}, by_id[11]
        assert by_id[11]["drawn_pixels"] == {"x": 180, "y": 228, "width": 100, "height": 4}, by_id[11]
        assert by_id[13]["drawn"] == {"x": 398, "y": 115, "width": 4, "height": 80}, by_id[13]
        assert by_id[13]["drawn_pixels"] == {"x": 398, "y": 115, "width": 4, "height": 80}, by_id[13]
    print("dashed strokes: all pixel/driver checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
