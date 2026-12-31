#!/usr/bin/env python3
"""End-to-end acceptance test for surfaces (#312).

Covers the gallery at 1x and 2x on the software renderer, the driver tree
for resting, disabled and toggled states, live hover and pressed pixels
and the pressed offset, and software/GPU pixel parity when a GPU renderer
is available (cocoa/metal on macOS, offscreen/opengl elsewhere), at 1x
and 2x. The image row is a nine-slice skin button captured normal,
hover, pressed, disabled and toggled on, and a tiled image ellipse.
The bottom row is a shape with a hard surface shadow; the raised button's
shadow shrinks while pressed. Beside it, a bevelled rounded rectangle, a
bevelled triangle path and a rotated bevelled ellipse have anti-aliased
edges (coverage in the CPU raster), and GPU parity includes those edge
pixels and the image ellipse's.
"""

import json
import os
import platform
import select
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]

SHEET = (26, 31, 42)
PLAIN = (52, 108, 194)
FILL = (210, 60, 50)
LIGHT = (255, 230, 210)
DARK = (90, 20, 20)
ELLIPSE = (40, 90, 200)
PATH0 = (255, 80, 40)
PATH1 = (40, 80, 220)
GRAD0 = (255, 90, 40)
GRAD1 = (40, 70, 210)
RAISED = (200, 50, 40)
RAISED_LIGHT = (255, 236, 220)
RAISED_DARK = (80, 16, 16)
RAISED_HOVER = (224, 72, 60)
RAISED_PRESSED = (170, 40, 32)
GRAY = (120, 120, 120)
GREEN = (40, 160, 90)
ORANGE = (220, 140, 20)
RIM = (20, 28, 48)
SKIN_TOP = (70, 150, 230)
SKIN_BOTTOM = (40, 110, 200)
HOVER_TOP = (110, 180, 250)
HOVER_BOTTOM = (70, 140, 230)
PRESSED_TOP = (30, 80, 160)
PRESSED_BOTTOM = (20, 60, 130)
DISABLED_TOP = (150, 150, 156)
DISABLED_BOTTOM = (120, 120, 126)
TILE_A = (236, 214, 160)
TILE_B = (150, 90, 60)
# Image buttons: x of each, top y, size. Labels sit in the middle third.
SKIN_XS = (16, 170, 324)
SKIN_Y = 242
HARD = (40, 48, 70)
SHADOW_FACE = (72, 110, 160)
# The surface-shadow rectangle (id 14) sits in the bottom row.
SHADOW_ID = 14
SHADOW_RECT = (16, 306, 100, 48)
SHADOW_PX = (120, 330)  # inside its hard shadow, right of the face

# GPU regions for shadows. The hard strip is inside the blur-0 offset and
# clear of the shape edge. The soft strip is the gap under the raised
# button, clear of both faces. Glyphs and anti-aliased edges are not in
# either (#319). A GPU renderer blends a shadow's cached raster itself, so
# these pixels may differ from software by SHADOW_GPU_LEVELS per channel.
SHADOW_GPU_LEVELS = 1
SHADOW_EXACT = (
    (118, 322, 123, 338),
    (210, 160, 270, 166),
)

# Anti-aliased surface edges: the whole box of each shape, edges included,
# is painted by the CPU raster and must match software exactly on a GPU.
EDGE_BOXES = (
    (149, 305, 271, 363),  # rect.round_bevel, rounded and bevelled
    (289, 305, 361, 363),  # path.bevel, a bevelled triangle
    (370, 297, 470, 371),  # ellipse.rotated, rotated 20 degrees
    (249, 15, 371, 97),    # path.grad
)
EDGE_LIGHT = (220, 255, 240)


def read_png_rgb(path: Path):
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"not a PNG: {path}"
    pos = 8
    w = h = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length, ctype = struct.unpack(">I4s", data[pos : pos + 8])
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bit_depth, color_type, _, _, _ = struct.unpack(">IIBBBBB", chunk)
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    assert bit_depth == 8 and color_type in (2, 6), f"unsupported PNG format: {bit_depth}/{color_type}"
    bpp = 3 if color_type == 2 else 4
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(w * h * 3)
    prev = bytearray(stride)
    idx = 0
    for y in range(h):
        flt = raw[idx]
        idx += 1
        row = bytearray(raw[idx : idx + stride])
        idx += stride
        if flt == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif flt == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif flt == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif flt == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        elif flt != 0:
            raise AssertionError(f"unsupported PNG filter {flt}")
        prev = row
        row_out = y * w * 3
        if bpp == 3:
            out[row_out : row_out + w * 3] = row
        else:
            for x in range(w):
                out[row_out + x * 3 + 0] = row[x * 4 + 0]
                out[row_out + x * 3 + 1] = row[x * 4 + 1]
                out[row_out + x * 3 + 2] = row[x * 4 + 2]
    return w, h, bytes(out)


def pixel(buf, w, x, y):
    off = (y * w + x) * 3
    return (buf[off], buf[off + 1], buf[off + 2])


def lum(rgb):
    return rgb[0] + rgb[1] + rgb[2]


def at(x, y, scale):
    return x * scale, y * scale


def last_of(x, y, bw, bh, scale):
    return (x + bw) * scale - 1, (y + bh) * scale - 1


class LineReader:
    def __init__(self, stream):
        self.fd = stream.fileno()
        self.buf = bytearray()

    def read_line(self, timeout=5.0):
        deadline = time.monotonic() + timeout
        while True:
            nl = self.buf.find(b"\n")
            if nl >= 0:
                raw = bytes(self.buf[:nl])
                del self.buf[: nl + 1]
                return raw.decode("utf-8", errors="replace").rstrip("\r")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"timed out waiting for line; partial={bytes(self.buf)!r}")
            r, _, _ = select.select([self.fd], [], [], min(0.2, remaining))
            if r:
                chunk = os.read(self.fd, 4096)
                if not chunk:
                    raise EOFError("window exited")
                self.buf.extend(chunk)


def check_gallery(buf, w, h, scale):
    assert (w, h) == (480 * scale, 380 * scale), (w, h, scale)

    def expect(x, y, rgb, label):
        got = pixel(buf, w, x, y)
        assert got == rgb, f"{label} at ({x},{y}) scale {scale}: {got} != {rgb}"

    expect(*at(16, 16, scale), LIGHT, "rect light corner")
    expect(*at(16, 40, scale), LIGHT, "rect left")
    expect(*at(60, 16, scale), LIGHT, "rect top")
    expect(*last_of(16, 16, 96, 64, scale), DARK, "rect dark corner")
    expect(*at(60, 40, scale), FILL, "rect fill")
    expect(*at(21, 40, scale), LIGHT, "rect band")
    expect(*at(22, 40, scale), FILL, "rect inside band")
    expect(*at(180, 48, scale), ELLIPSE, "ellipse")
    expect(*at(310, 16, scale), PATH0, "path top")
    expect(310 * scale, (16 + 80) * scale - 1, PATH1, "path bottom")
    expect(*at(20, 110, scale), GRAD0, "button gradient top")
    expect(20 * scale, (110 + 48) * scale - 1, GRAD1, "button gradient bottom")
    expect(*at(170, 110, scale), RAISED_LIGHT, "raised corner")
    expect(*at(178, 118, scale), RAISED, "raised fill")
    expect(*at(332, 118, scale), GRAY, "disabled")
    expect(*at(24, 184, scale), GREEN, "toggled")
    expect(*at(170, 180, scale), ORANGE, "offset resting")
    expect(*at(328, 180, scale), PLAIN, "plain")
    # Tiled image clipped to an ellipse: 8pt tile of 4pt cells.
    expect(*at(384, 16, scale), SHEET, "image ellipse corner")
    expect(*at(424, 56, scale), TILE_A, "image ellipse tile a")
    expect(*at(428, 56, scale), TILE_B, "image ellipse tile b")
    expect(*at(424, 60, scale), TILE_B, "image ellipse tile b below")
    # Nine-slice skins: transparent rounded corners, a 1pt rim and 4pt
    # corners at both scales, a stretched two-tone face.
    for x0, top, bottom, label in (
        (16, SKIN_TOP, SKIN_BOTTOM, "skin normal"),
        (170, DISABLED_TOP, DISABLED_BOTTOM, "skin disabled"),
        (324, SKIN_TOP, SKIN_BOTTOM, "skin toggled"),
    ):
        expect(*at(x0, 242, scale), SHEET, f"{label} corner")
        expect(*at(x0 + 1, 243, scale), RIM, f"{label} corner rim")
        expect(*at(x0 + 70, 242, scale), RIM, f"{label} top rim")
        expect(*at(x0, 266, scale), RIM, f"{label} left rim")
        expect(*at(x0 + 8, 252, scale), top, f"{label} face top")
        expect(*at(x0 + 8, 265, scale), top, f"{label} face top edge")
        expect(*at(x0 + 8, 266, scale), bottom, f"{label} face bottom edge")
        expect(*at(x0 + 8, 282, scale), bottom, f"{label} face bottom")
        expect(*last_of(x0, 242, 140, 48, scale), SHEET, f"{label} far corner")
    expect(*at(40, 326, scale), SHADOW_FACE, "surface-shadow face")
    expect(*at(120, 330, scale), HARD, "hard surface shadow")
    expect(*at(132, 330, scale), SHEET, "past the hard shadow")
    sx, sy = at(240, 162, scale)
    under = pixel(buf, w, sx, sy)
    assert lum(under) < lum(SHEET), f"raised shadow at ({sx},{sy}) scale {scale}: {under}"
    check_edges(buf, w, scale)


def blend_of(a, b, got):
    """True when got lies strictly between colours a and b on every channel
    that differs (a partly covered edge pixel)."""
    if got in (a, b):
        return False
    return all(min(x, y) <= g <= max(x, y) for x, y, g in zip(a, b, got))


def check_edges(buf, w, scale):
    # Rounded bevelled rectangle: the straight left side is whole pixels of
    # the light band; the top-left corner's 45-degree pixel is a blend of
    # the band and the sheet, not a stair step.
    assert pixel(buf, w, 150 * scale, 334 * scale) == EDGE_LIGHT, pixel(buf, w, 150 * scale, 334 * scale)
    k = int((150 + 14 * (1 - 0.7071)) * scale), int((306 + 14 * (1 - 0.7071)) * scale)
    assert blend_of(SHEET, EDGE_LIGHT, pixel(buf, w, *k)), (scale, k, pixel(buf, w, *k))
    # Partial pixels along each curved or slanted edge: count the distinct
    # colours in a strip across the ellipse's top-left quarter of the
    # rotated ellipse and along the triangle's left side.
    for box, label in (((380, 312, 410, 336), "rotated ellipse"), ((292, 310, 324, 360), "triangle")):
        x0, y0, x1, y1 = (v * scale for v in box)
        colours = {pixel(buf, w, x, y) for y in range(y0, y1) for x in range(x0, x1)}
        assert len(colours) >= 12, f"{label} {scale}x: {len(colours)} colours, edges look hard"
    # The image ellipse's rim mixes tile and sheet colours.
    x0, y0 = 384 * scale, 16 * scale
    colours = {pixel(buf, w, x, y) for y in range(y0, y0 + 20 * scale) for x in range(x0, x0 + 20 * scale)}
    assert len(colours) >= 12, f"image ellipse {scale}x: {len(colours)} colours"


def check_tree(doc):
    els = {e["role"]: e for e in doc["elements"]}
    bevel = els["rect.bevel"]["surface"]
    assert bevel["state"] == "normal", bevel
    assert bevel["bevel"]["kind"] == "raised" and bevel["bevel"]["width"] == 6, bevel
    assert bevel["color"] == {"r": 210, "g": 60, "b": 50, "a": 255}, bevel
    assert "pressed_offset" not in bevel
    assert els["path.grad"]["surface"]["gradient"]["kind"] == "linear"
    assert els["btn.disabled"]["surface"]["state"] == "disabled"
    assert els["btn.disabled"]["surface"]["color"]["r"] == 120
    assert "pressed_offset" not in els["btn.disabled"]["surface"]
    assert els["btn.toggle"]["surface"]["state"] == "toggled"
    assert els["btn.offset"]["surface"]["state"] == "normal"
    assert "pressed_offset" not in els["btn.offset"]["surface"]
    assert "surface" not in els["btn.plain"], els["btn.plain"]
    assert "shadow" not in els["btn.plain"], els["btn.plain"]
    assert els["ellipse.flat"]["surface"]["state"] == "normal"
    assert "image" not in els["ellipse.flat"]["surface"]
    assert els["ellipse.image"]["surface"]["image"] == {
        "id": 5, "fit": "tile",
        "slice": {"left": 0, "top": 0, "right": 0, "bottom": 0, "tile_center": False},
    }, els["ellipse.image"]
    skin = {"left": 8, "top": 8, "right": 8, "bottom": 8, "tile_center": False}
    for role, state, image_id in (
        ("btn.image", "normal", 1),
        ("btn.image_off", "disabled", 4),
        ("btn.image_on", "toggled", 1),
    ):
        surf = els[role]["surface"]
        assert surf["state"] == state, (role, surf)
        assert surf["image"] == {"id": image_id, "fit": "nine_slice", "slice": skin}, (role, surf)
        assert surf["color"] == {"r": 0, "g": 0, "b": 0, "a": 0}, (role, surf)
        assert "shadow" not in surf, (role, surf)
    raised = els["btn.raised"]
    assert raised["shadow"]["blur"] == 10 and raised["shadow"]["offset"] == {"x": 0, "y": 4}, raised["shadow"]
    assert raised["surface"]["shadow"]["blur"] == 10, raised["surface"]
    assert raised["drawn"] == raised["bounds"]
    rect = els["rect.shadow"]
    assert rect["id"] == SHADOW_ID, rect
    assert rect["shadow"] == {
        "offset": {"x": 8, "y": 8}, "blur": 0, "spread": 0,
        "color": "#283046", "rgba": [40, 48, 70, 255],
    }, rect.get("shadow")
    assert rect["surface"]["shadow"]["offset"] == {"x": 8, "y": 8}, rect["surface"]
    assert rect["drawn"] == rect["bounds"]
    assert "shadow" not in els["rect.bevel"], els["rect.bevel"]
    for role in ("rect.round_bevel", "path.bevel", "ellipse.rotated"):
        surf = els[role]["surface"]
        assert surf["bevel"]["width"] == 4 and "gradient" in surf, (role, surf)


def assert_regions(label, buf, w, other, ow, scale, regions):
    for x0, y0, x1, y1 in regions:
        for y in range(y0 * scale, y1 * scale):
            for x in range(x0 * scale, x1 * scale):
                got = pixel(buf, w, x, y)
                want = pixel(other, ow, x, y)
                assert got == want, f"{label} {scale}x at ({x},{y}): {got} vs software {want}"


def report_edge_diffs(label, buf, w, other):
    worst, at, over2 = 0, None, 0
    for i in range(0, len(buf), 3):
        d = max(abs(buf[i + c] - other[i + c]) for c in range(3))
        if d > 2:
            over2 += 1
        if d > worst:
            worst, at = d, ((i // 3) % w, (i // 3) // w)
    print(f"e2e_surfaces: {label} edges: worst {worst} at {at}, {over2} pixels over 2 (#319)")


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-surfaces-e2e-") as td:
        tmp = Path(td)
        app_bin = tmp / "surfaces"
        client_bin = tmp / "dagda-client"
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/surfaces"),
             f"-collection:dagda={ROOT}", f"-out:{app_bin}"],
            check=True,
        )
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/dagda-client"),
             f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
        )

        sw = {}
        for scale in (1, 2):
            png = tmp / f"sw_{scale}x.png"
            tree = tmp / f"sw_{scale}x.json"
            env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
            subprocess.run(
                [str(app_bin), "--size", f"{480 * scale}x{380 * scale}", "--snap", str(png), "--tree", str(tree)],
                env=env, check=True, timeout=30, stdout=subprocess.DEVNULL,
            )
            w, h, buf = read_png_rgb(png)
            check_gallery(buf, w, h, scale)
            check_tree(json.loads(tree.read_text()))
            sw[scale] = (w, h, buf)

        gpu_note = gpu_parity(app_bin, tmp, sw)

        live_states(app_bin, client_bin, tmp)
        print(f"e2e_surfaces: OK (1x/2x software + driver tree + hover/pressed + image skins + shadows; {gpu_note})")


def gpu_regions(scale):
    """Logical regions every pixel of which a CPU raster paints: the
    bevelled rectangle, the image ellipse's box, the image buttons clear
    of their labels, the shadow strips and the edge shapes. A surface's
    own anti-aliased edge is CPU coverage composited exactly, so it is in;
    glyphs and #300 flat contours are blended by each renderer's own
    arithmetic (#319) and are left out."""
    regions = [(16, 16, 112, 80), (383, 15, 465, 97), *EDGE_BOXES]
    for x0 in SKIN_XS:
        regions += [
            (x0, SKIN_Y, x0 + 140, SKIN_Y + 10),
            (x0, SKIN_Y + 38, x0 + 140, SKIN_Y + 48),
            (x0, SKIN_Y, x0 + 34, SKIN_Y + 48),
            (x0 + 106, SKIN_Y, x0 + 140, SKIN_Y + 48),
        ]
    return regions


GPU_SAMPLES = [
    (180, 48), (310, 16), (310, 95),
    (20, 110), (20, 157), (170, 110), (178, 118),
    (332, 118), (24, 184), (170, 180), (328, 180),
]


def gpu_parity(app_bin, tmp, sw):
    if platform.system() == "Darwin":
        gpu = dict(SDL_VIDEODRIVER="cocoa", SDL_RENDER_DRIVER="metal", SDL_AUDIODRIVER="dummy")
    else:
        gpu = dict(SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy")
    name = gpu["SDL_RENDER_DRIVER"]
    checked = []
    for scale in (1, 2):
        out = tmp / f"gpu_{scale}x"
        out.mkdir()
        run = subprocess.run(
            [str(app_bin), "--size", f"{480 * scale}x{380 * scale}", "--final-frame", str(out)],
            env=dict(os.environ, **gpu), capture_output=True, text=True, timeout=60,
        )
        if run.returncode != 0 or not (out / "frame.png").exists():
            print(f"e2e_surfaces: {name} unavailable: {run.stderr.strip()[:200]}")
            break
        gw, gh, gbuf = read_png_rgb(out / "frame.png")
        w, h, buf = sw[scale]
        if (gw, gh) != (w, h):
            print(f"e2e_surfaces: {name} {scale}x skipped: the window was {gw}x{gh}")
            continue
        for x0, y0, x1, y1 in gpu_regions(scale):
            for y in range(y0 * scale, y1 * scale):
                for x in range(x0 * scale, x1 * scale):
                    g, s = pixel(gbuf, gw, x, y), pixel(buf, w, x, y)
                    assert g == s, f"{name} {scale}x at ({x},{y}): {g} vs software {s}"
        for x0, y0, x1, y1 in SHADOW_EXACT:
            for y in range(y0 * scale, y1 * scale):
                for x in range(x0 * scale, x1 * scale):
                    g, s = pixel(gbuf, gw, x, y), pixel(buf, w, x, y)
                    d = max(abs(a - b) for a, b in zip(g, s))
                    assert d <= SHADOW_GPU_LEVELS, f"{name} {scale}x shadow at ({x},{y}): {g} vs software {s}"
        for x, y in GPU_SAMPLES:
            g, s = pixel(gbuf, gw, x * scale, y * scale), pixel(buf, w, x * scale, y * scale)
            assert g == s, f"{name} {scale}x sample ({x},{y}): {g} vs software {s}"
        report_edge_diffs(f"{name} {scale}x", gbuf, gw, buf)
        checked.append(f"{scale}x")
    if not checked:
        return f"no GPU parity on this host ({name})"
    return f"exact {name} parity at {', '.join(checked)} (shadows within {SHADOW_GPU_LEVELS})"


def live_states(app_bin, client_bin, tmp):
    sock = tmp / "app.sock"
    env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
    proc = subprocess.Popen(
        [str(app_bin), "--socket", str(sock), "--control-stdin"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
    )
    reader = LineReader(proc.stdout)

    def note(line):
        if line.startswith("CONTROL_ERR"):
            raise AssertionError(f"host refused control command: {line}")
        return line.startswith("CONTROL_OK")

    def settle():
        proc.stdin.write(b"window-info\n")
        proc.stdin.flush()
        while True:
            line = reader.read_line()
            if note(line) and "window-info" in line:
                return

    def send(batch):
        proc.stdin.write("".join(line + "\n" for line in batch).encode("utf-8"))
        proc.stdin.flush()
        seen = 0
        while seen < len(batch):
            if note(reader.read_line()):
                seen += 1
        settle()

    def screenshot(name):
        path = tmp / f"{name}.png"
        send([f"screenshot {path}"])
        return path

    def inspect_map():
        settle()
        out = subprocess.check_output([str(client_bin), str(sock), "inspect"], text=True, timeout=10)
        return {e["role"]: e for e in json.loads(out)["elements"]}

    try:
        while reader.read_line() != "READY":
            pass
        deadline = time.monotonic() + 5.0
        while not sock.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        assert sock.exists(), f"socket not created at {sock}"
        settle()

        def client_json(*args):
            out = subprocess.check_output([str(client_bin), str(sock), *args], text=True, timeout=10)
            return json.loads(out)

        rw, rh, rest = read_png_rgb(screenshot("rest"))
        assert pixel(rest, rw, *SHADOW_PX) == HARD, pixel(rest, rw, *SHADOW_PX)
        assert lum(pixel(rest, rw, 240, 162)) < lum(SHEET), pixel(rest, rw, 240, 162)
        sx0, sy0, sw0, sh0 = SHADOW_RECT
        plain = client_json("capture", str(SHADOW_ID), "--out", str(tmp / "rect-only.png"))
        assert plain["rect_pixels"] == {"x": sx0, "y": sy0, "width": sw0, "height": sh0}, plain["rect_pixels"]
        wide = client_json("capture", str(SHADOW_ID), "--shadow", "--out", str(tmp / "rect-shadow.png"))
        r = wide["rect_pixels"]
        assert r["x"] + r["width"] > sx0 + sw0 and r["y"] + r["height"] > sy0 + sh0, r
        cw, ch, cbuf = read_png_rgb(tmp / "rect-shadow.png")
        assert (cw, ch) == (r["width"], r["height"])
        assert pixel(cbuf, cw, SHADOW_PX[0] - r["x"], SHADOW_PX[1] - r["y"]) == HARD
        hit = client_json("hit-test", str(SHADOW_PX[0]), str(SHADOW_PX[1]))
        assert hit["id"] != SHADOW_ID, hit
        resting = inspect_map()["btn.raised"]
        assert resting["shadow"]["blur"] == 10, resting.get("shadow")
        assert resting["surface"]["shadow"]["blur"] == 10, resting["surface"]

        send(["move 240 134"])
        hover_el = inspect_map()["btn.raised"]
        assert hover_el["shadow"]["blur"] == 10, hover_el.get("shadow")
        hover = hover_el["surface"]
        assert hover["state"] == "hover", hover
        assert hover["color"] == {"r": 224, "g": 72, "b": 60, "a": 255}, hover
        assert hover["bevel"]["kind"] == "raised", hover
        hw, hh, hbuf = read_png_rgb(screenshot("hover"))
        assert pixel(hbuf, hw, 178, 118) == RAISED_HOVER, pixel(hbuf, hw, 178, 118)
        assert pixel(hbuf, hw, 171, 111) == RAISED_LIGHT, pixel(hbuf, hw, 171, 111)

        send(["down 240 134"])
        pressed_el = inspect_map()["btn.raised"]
        assert pressed_el["shadow"]["blur"] == 2 and pressed_el["shadow"]["offset"] == {"x": 0, "y": 1}, pressed_el.get("shadow")
        pressed = pressed_el["surface"]
        assert pressed["state"] == "pressed", pressed
        assert pressed["color"] == {"r": 170, "g": 40, "b": 32, "a": 255}, pressed
        assert pressed["bevel"]["kind"] == "inset", pressed
        assert pressed["shadow"]["blur"] == 2, pressed
        assert "pressed_offset" not in pressed
        pw, ph, pbuf = read_png_rgb(screenshot("pressed"))
        assert pixel(pbuf, pw, 178, 118) == RAISED_PRESSED, pixel(pbuf, pw, 178, 118)
        assert pixel(pbuf, pw, 240, 162) == SHEET, pixel(pbuf, pw, 240, 162)
        assert pixel(pbuf, pw, *SHADOW_PX) == HARD, pixel(pbuf, pw, *SHADOW_PX)
        # Inset: the top-left edge is dark and the bottom-right edge light.
        assert pixel(pbuf, pw, 171, 111) == RAISED_DARK, pixel(pbuf, pw, 171, 111)
        assert pixel(pbuf, pw, 308, 156) == RAISED_LIGHT, pixel(pbuf, pw, 308, 156)

        # A button with only surface keeps its gradient while hovered.
        send(["up 240 134", "move 86 134"])
        grad_hover = inspect_map()["btn.grad"]["surface"]
        assert grad_hover["state"] == "hover" and "gradient" in grad_hover, grad_hover

        send(["up 240 134", "down 240 200"])
        nudged = inspect_map()["btn.offset"]["surface"]
        assert nudged["state"] == "pressed", nudged
        assert nudged["pressed_offset"] == {"x": 4, "y": 3}, nudged
        nw, nh, nbuf = read_png_rgb(screenshot("offset"))
        assert pixel(nbuf, nw, 170, 180) == SHEET, pixel(nbuf, nw, 170, 180)

        # The image skin: hover and pressed swap the nine-slice image, and
        # the pressed offset moves the face down a point.
        send(["up 240 200", "move 86 266"])
        skin = inspect_map()["btn.image"]["surface"]
        assert skin["state"] == "hover" and skin["image"]["id"] == 2, skin
        sw_, sh_, sbuf = read_png_rgb(screenshot("skin_hover"))
        assert pixel(sbuf, sw_, 24, 252) == HOVER_TOP, pixel(sbuf, sw_, 24, 252)
        assert pixel(sbuf, sw_, 24, 282) == HOVER_BOTTOM, pixel(sbuf, sw_, 24, 282)
        assert pixel(sbuf, sw_, 86, 242) == RIM, pixel(sbuf, sw_, 86, 242)
        assert pixel(sbuf, sw_, 16, 242) == SHEET, pixel(sbuf, sw_, 16, 242)

        send(["down 86 266"])
        skin = inspect_map()["btn.image"]["surface"]
        assert skin["state"] == "pressed" and skin["image"]["id"] == 3, skin
        assert skin["pressed_offset"] == {"x": 0, "y": 1}, skin
        sw_, sh_, sbuf = read_png_rgb(screenshot("skin_pressed"))
        assert pixel(sbuf, sw_, 24, 252) == PRESSED_TOP, pixel(sbuf, sw_, 24, 252)
        assert pixel(sbuf, sw_, 24, 282) == PRESSED_BOTTOM, pixel(sbuf, sw_, 24, 282)
        assert pixel(sbuf, sw_, 86, 242) == SHEET, pixel(sbuf, sw_, 86, 242)
        assert pixel(sbuf, sw_, 86, 243) == RIM, pixel(sbuf, sw_, 86, 243)

        # A disabled skin stays disabled under the pointer.
        send(["up 86 266", "move 240 266"])
        off = inspect_map()["btn.image_off"]["surface"]
        assert off["state"] == "disabled" and off["image"]["id"] == 4, off
        sw_, sh_, sbuf = read_png_rgb(screenshot("skin_disabled"))
        assert pixel(sbuf, sw_, 178, 252) == DISABLED_TOP, pixel(sbuf, sw_, 178, 252)

        proc.stdin.write(b"quit\n")
        proc.stdin.flush()
        _, err = proc.communicate(timeout=5.0)
        assert proc.returncode == 0, err.decode("utf-8", errors="replace")
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)


if __name__ == "__main__":
    main()
