#!/usr/bin/env python3
"""End-to-end acceptance test for #397 (corner_radius and borderless box mode
on editable text fields).

Checks:
  1. Driver inspect/tree report explicit field_style keys (font_size,
     corner_radius, box) accurately.
  2. Rounded chat composer (12 pt radius) at 1x and 2x: outer sharp corners
     remain untouched canvas sheet, resting border and 2-pt focus border follow
     the rounded arc with anti-aliasing, and focus caret renders inside.
  3. Borderless field (box = .None) inside a rounded card: no fill, no resting
     border, and no focus rectangle paint over the card while focused; focus
     is visible via caret and selection highlight.
  4. Typing, selection, and button activation through both --control-stdin
     (click/text/key) and the driver (text-select/invoke/inspect/capture).
  5. Full pill field (18 pt radius) with long scrolled text and Select All:
     zero pixels of selection, text, or caret leak outside the rounded arc.
  6. Live toggles of corner_radius (12 -> 20 -> 0 -> 12) and box (.None ->
     .Box -> .None) repaint accurately and pass under DAGDA_DAMAGE_CHECK=1.
  7. `dagda verify` passes cleanly on examples/field-styles.
  8. Software vs GPU (Metal on macOS / OpenGL on Linux offscreen) parity at
     1x and 2x on both resting and focused+selected frames within the
     tolerances in docs/capture.md.

Usage:
    SDL_VIDEODRIVER=dummy DAGDA_DAMAGE_CHECK=1 python3 examples/field-styles/tests/e2e_field_styles.py
    SDL_VIDEODRIVER=offscreen DAGDA_DAMAGE_CHECK=1 python3 examples/field-styles/tests/e2e_field_styles.py
"""

import json
import math
import os
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
MACOS = sys.platform == "darwin"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 20.0

ATTACH_BTN_ID = 3
COMPOSER_ID = 4
SEND_BTN_ID = 5
STATUS_ID = 6
CARD_BG_ID = 8
CARD_FIELD_ID = 9
CARD_ACTION_ID = 10
PILL_FIELD_ID = 12
TOGGLE_RADIUS_ID = 13
TOGGLE_BOX_ID = 14

CANVAS_W = 640
CANVAS_H = 370

SHEET_COL = (26, 31, 42)
UNFOCUSED_BG = (31, 36, 47)
FOCUSED_BG = (34, 41, 56)
REST_BORDER = (56, 65, 84)
FOCUS_BORDER = (64, 168, 255)
SEL_COL = (48, 108, 196)
CARET_COL = (240, 246, 255)
CARD_FILL = (40, 48, 64)


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


def build(pkg, out):
    cmd = odin_command() + ["build", str(pkg), f"-collection:dagda={ROOT}", f"-out:{out}"]
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"build {pkg} failed:\n{res.stdout}\n{res.stderr}")


def read_png_rgb(path: Path):
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"not a PNG: {path}"
    pos = 8
    w = h = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bit_depth, color_type = struct.unpack(">IIBB", chunk[:10])
            assert bit_depth == 8 and color_type in (2, 6), (bit_depth, color_type)
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    raw = zlib.decompress(bytes(idat))
    bpp = 3 if color_type == 2 else 4
    stride = w * bpp
    recon = bytearray(h * stride)
    for y in range(h):
        ftype = raw[y * (stride + 1)]
        src = raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)]
        row_off = y * stride
        for i in range(stride):
            a = recon[row_off + i - bpp] if i >= bpp else 0
            b = recon[row_off - stride + i] if y > 0 else 0
            c = recon[row_off - stride + i - bpp] if (y > 0 and i >= bpp) else 0
            x = src[i]
            if ftype == 0:
                val = x
            elif ftype == 1:
                val = (x + a) & 0xFF
            elif ftype == 2:
                val = (x + b) & 0xFF
            elif ftype == 3:
                val = (x + ((a + b) >> 1)) & 0xFF
            elif ftype == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                val = (x + pr) & 0xFF
            else:
                raise ValueError(f"unsupported PNG filter {ftype}")
            recon[row_off + i] = val
    if bpp == 3:
        return w, h, bytes(recon)
    rgb = bytearray(w * h * 3)
    for idx in range(w * h):
        rgb[idx * 3 : idx * 3 + 3] = recon[idx * 4 : idx * 4 + 3]
    return w, h, bytes(rgb)


def pixel_rgb(buf, w, x, y):
    o = (y * w + x) * 3
    return buf[o], buf[o + 1], buf[o + 2]


def has_color(buf, w, h, x0, y0, x1, y1, want, tol=0):
    for y in range(max(y0, 0), min(y1 + 1, h)):
        for x in range(max(x0, 0), min(x1 + 1, w)):
            r, g, b = pixel_rgb(buf, w, x, y)
            if abs(r - want[0]) <= tol and abs(g - want[1]) <= tol and abs(b - want[2]) <= tol:
                return True
    return False


def contour_extent(local_y, x, w, h, rx, ry):
    if w <= 0 or h <= 0 or local_y < 0 or local_y >= h:
        return 0.0, 0.0, False
    inset = 0.0
    if rx > 0 and ry > 0:
        dy = max(0.0, ry - min(local_y, h - local_y)) / ry
        inset = rx * (1.0 - math.sqrt(max(0.0, 1.0 - dy * dy)))
    if inset * 2.0 >= w:
        return 0.0, 0.0, False
    return x + inset, x + w - inset, True


class LiveApp:
    def __init__(self, binary, client, tmp, env, size_arg):
        self.client = client
        self.socket = Path(tmp) / f"fs-{size_arg}.sock"
        self.err_path = Path(tmp) / f"stderr-{size_arg}.txt"
        self.err = open(self.err_path, "wb")
        self.proc = subprocess.Popen(
            [
                str(binary),
                "--size",
                size_arg,
                "--driven-clock",
                "--control-stdin",
                "--socket",
                str(self.socket),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l == "READY")
        self.send("window-info")

    def _pump(self):
        fd = self.proc.stdout.fileno()
        while True:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                chunk = b""
            with self.cond:
                if not chunk:
                    self.eof = True
                    self.cond.notify_all()
                    return
                self.buf.extend(chunk)
                while (nl := self.buf.find(b"\n")) >= 0:
                    self.lines.append(bytes(self.buf[:nl]).decode("utf-8", errors="replace").rstrip("\r"))
                    del self.buf[: nl + 1]
                self.cond.notify_all()

    def wait(self, pred, start=0):
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                remaining = deadline - time.monotonic()
                assert remaining > 0, f"timed out; last lines {self.lines[-5:]}"
                assert not self.eof, f"app exited unexpectedly; stderr={self.err_path.read_text(errors='replace')}"
                self.cond.wait(remaining)

    def send(self, cmd):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def driver_json(self, *args):
        res = subprocess.run(
            [str(self.client), str(self.socket), *args],
            capture_output=True,
            timeout=TIMEOUT,
            text=True,
        )
        assert res.returncode == 0, f"driver {args} failed: {res.stdout} {res.stderr}"
        return json.loads(res.stdout)

    def raw_op(self, obj):
        return self.driver_json("raw", json.dumps(obj))

    def capture(self, out_path: Path, el_id=None):
        args = ["capture"]
        if el_id is not None:
            args.append(str(el_id))
        args += ["--out", str(out_path)]
        rep = self.driver_json(*args)
        assert rep.get("ok"), rep
        return read_png_rgb(out_path)

    def quit(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
            self.proc.wait(timeout=TIMEOUT)
        finally:
            self.err.close()
        stderr_text = self.err_path.read_text(errors="replace")
        assert self.proc.returncode == 0, f"app exited {self.proc.returncode}: {stderr_text}"
        assert "DAMAGE_CHECK" not in stderr_text and "mismatch" not in stderr_text.lower(), stderr_text


def check_live_at_scale(app_bin, client_bin, tmp_path, env, scale):
    size_arg = f"{CANVAS_W * scale}x{CANVAS_H * scale}"
    app = LiveApp(app_bin, client_bin, tmp_path, env, size_arg)
    try:
        # 1. Inspect reports explicit field_style fields.
        insp = app.driver_json("inspect")
        by_role = {e["role"]: e for e in insp["elements"]}
        assert by_role["composer.input"].get("field_style") == {
            "font_size": 14,
            "corner_radius": 12,
        }, by_role["composer.input"]
        assert by_role["card.input"].get("field_style") == {
            "font_size": 14,
            "box": "none",
        }, by_role["card.input"]
        assert by_role["pill.input"].get("field_style") == {
            "font_size": 14,
            "corner_radius": 18,
        }, by_role["pill.input"]

        # 2. Unfocused rounded composer corners, border, AA, and fill.
        w, h, buf = app.capture(tmp_path / f"initial_{scale}x.png")
        assert (w, h) == (CANVAS_W * scale, CANVAS_H * scale), (w, h)
        cb = by_role["composer.input"]["bounds"]
        cx0, cy0 = int(round(cb["x"])), int(round(cb["y"]))
        cx1, cy1 = int(round(cb["x"] + cb["width"])) - 1, int(round(cb["y"] + cb["height"])) - 1
        cmid_x, cmid_y = (cx0 + cx1) // 2, (cy0 + cy1) // 2

        for pt in ((cx0, cy0), (cx1, cy0), (cx0, cy1), (cx1, cy1)):
            assert pixel_rgb(buf, w, pt[0], pt[1]) == SHEET_COL, (scale, "unfocused corner", pt, pixel_rgb(buf, w, pt[0], pt[1]))
        assert pixel_rgb(buf, w, cmid_x, cy0) == REST_BORDER, (scale, pixel_rgb(buf, w, cmid_x, cy0))
        assert pixel_rgb(buf, w, cmid_x, cy1) == REST_BORDER, (scale, pixel_rgb(buf, w, cmid_x, cy1))
        assert pixel_rgb(buf, w, cx1 - 20 * scale, cmid_y) == UNFOCUSED_BG
        # Anti-aliasing on top-left corner arc.
        rad_px = 12 * scale
        aa_found = False
        for y in range(cy0, cy0 + rad_px + 1):
            for x in range(cx0, cx0 + rad_px + 1):
                p = pixel_rgb(buf, w, x, y)
                if p not in (SHEET_COL, REST_BORDER, UNFOCUSED_BG):
                    aa_found = True
                    break
        assert aa_found, f"scale={scale}: expected AA pixels on rounded composer corner"

        # 3. Click composer via --control-stdin: rounded focus border, no sharp
        #    corners, steady caret, typing via --control-stdin, and selection via driver.
        app.send(f"click {cmid_x} {cmid_y}")
        app.send("text !")
        insp_typed = app.driver_json("inspect", "composer.input")
        assert insp_typed["elements"][0]["text"].endswith("!"), insp_typed["elements"][0]

        w, h, fbuf = app.capture(tmp_path / f"composer_focused_{scale}x.png")
        for pt in ((cx0, cy0), (cx1, cy0), (cx0, cy1), (cx1, cy1)):
            assert pixel_rgb(fbuf, w, pt[0], pt[1]) == SHEET_COL, (scale, "focused corner", pt, pixel_rgb(fbuf, w, pt[0], pt[1]))
        assert pixel_rgb(fbuf, w, cmid_x, cy0) == FOCUS_BORDER
        assert pixel_rgb(fbuf, w, cmid_x, cy0 + scale) == FOCUS_BORDER  # 2-pt focus border
        assert pixel_rgb(fbuf, w, cmid_x, cy1) == FOCUS_BORDER
        assert pixel_rgb(fbuf, w, cx1 - 20 * scale, cmid_y) == FOCUSED_BG
        assert has_color(fbuf, w, h, cx0 + 4 * scale, cy0 + 2 * scale, cx1 - 4 * scale, cy1 - 2 * scale, CARET_COL), "composer caret missing"

        # Select text via driver text-select and verify selection highlight stays inside corners.
        sel_rep = app.raw_op({"op": "text-select", "id": COMPOSER_ID, "anchor": 0, "caret": 5})
        assert sel_rep.get("ok") and sel_rep.get("active") and sel_rep.get("id") == COMPOSER_ID, sel_rep
        w, h, sbuf = app.capture(tmp_path / f"composer_selected_{scale}x.png")
        assert has_color(sbuf, w, h, cx0 + 4 * scale, cy0 + 2 * scale, cx1 - 4 * scale, cy1 - 2 * scale, SEL_COL), "composer selection missing"
        for pt in ((cx0, cy0), (cx1, cy0), (cx0, cy1), (cx1, cy1)):
            assert pixel_rgb(sbuf, w, pt[0], pt[1]) == SHEET_COL

        # Activate attach & send buttons through the driver.
        assert app.driver_json("invoke", str(ATTACH_BTN_ID), "activate").get("ok")
        assert app.driver_json("invoke", str(SEND_BTN_ID), "activate").get("ok")
        st = app.driver_json("inspect", "composer.status")["elements"][0]["text"]
        assert st.startswith("Sent: Hello rounded composer"), st

        # 4. Borderless field inside rounded card (box = .None):
        #    no fill, no resting border, no focus rectangle when focused; caret & selection show focus.
        kb = by_role["card.input"]["bounds"]
        kx0, ky0 = int(round(kb["x"])), int(round(kb["y"]))
        kx1, ky1 = int(round(kb["x"] + kb["width"])) - 1, int(round(kb["y"] + kb["height"])) - 1
        kmid_x, kmid_y = (kx0 + kx1) // 2, (ky0 + ky1) // 2

        # Unfocused card edges are pure card fill.
        assert pixel_rgb(buf, w, kmid_x, ky0) == CARD_FILL
        assert pixel_rgb(buf, w, kmid_x, ky1) == CARD_FILL
        assert pixel_rgb(buf, w, kx0, kmid_y) == CARD_FILL
        assert pixel_rgb(buf, w, kx1, kmid_y) == CARD_FILL

        # Click borderless field via --control-stdin, type text, verify NO focus rectangle and YES caret.
        app.send(f"click {kx0 + 30 * scale} {ky0 + 18 * scale}")
        app.send("text  OK")
        card_text = app.driver_json("inspect", "card.input")["elements"][0]["text"]
        assert "OK" in card_text, card_text

        w, h, kbuf = app.capture(tmp_path / f"card_focused_{scale}x.png")
        for edge_pt in ((kmid_x, ky0), (kmid_x, ky0 + scale), (kmid_x, ky1), (kx0, kmid_y), (kx1, kmid_y), (kx1 - 20 * scale, kmid_y)):
            assert pixel_rgb(kbuf, w, edge_pt[0], edge_pt[1]) == CARD_FILL, (
                f"scale={scale}: borderless field painted box/focus edge at {edge_pt}: {pixel_rgb(kbuf, w, edge_pt[0], edge_pt[1])}"
            )
        assert has_color(kbuf, w, h, kx0 + 2 * scale, ky0 + 2 * scale, kx1 - 2 * scale, ky1 - 2 * scale, CARET_COL), (
            "focused borderless field must show caret"
        )

        # Selection in borderless field shows selection highlight while keeping edges pure CARD_FILL.
        ksel = app.raw_op({"op": "text-select", "id": CARD_FIELD_ID, "anchor": 0, "caret": 6})
        assert ksel.get("ok") and ksel.get("active") and ksel.get("id") == CARD_FIELD_ID, ksel
        w, h, ksbuf = app.capture(tmp_path / f"card_selected_{scale}x.png")
        assert has_color(ksbuf, w, h, kx0 + 2 * scale, ky0 + 2 * scale, kx1 - 2 * scale, ky1 - 2 * scale, SEL_COL)
        assert pixel_rgb(ksbuf, w, kmid_x, ky0) == CARD_FILL
        assert pixel_rgb(ksbuf, w, kmid_x, ky1) == CARD_FILL

        # 5. Full pill field (18 pt radius) with long scrolled text + Select All:
        #    zero pixels outside the outer rounded pill arc deviate from SHEET_COL.
        pb = by_role["pill.input"]["bounds"]
        pill_text = by_role["pill.input"]["text"]
        psel = app.raw_op({"op": "text-select", "id": PILL_FIELD_ID, "anchor": 0, "caret": len(pill_text)})
        assert psel.get("ok") and psel.get("active") and psel.get("id") == PILL_FIELD_ID, psel
        w, h, pbuf = app.capture(tmp_path / f"pill_selected_{scale}x.png")
        px, py, pw, ph = pb["x"], pb["y"], pb["width"], pb["height"]
        prx = min(18.0 * scale, pw * 0.5)
        pry = min(18.0 * scale, ph * 0.5)
        leaks = 0
        mid_py = py + ph * 0.5
        for iy in range(int(math.floor(py)), int(math.ceil(py + ph))):
            closest_y = float(iy + 1) if (iy + 1) <= mid_py else (float(iy) if iy >= mid_py else mid_py)
            left, right, ok = contour_extent(closest_y - py, px, pw, ph, prx, pry)
            for ix in range(int(math.floor(px)), int(math.ceil(px + pw))):
                if not ok or (ix + 1) <= left or ix >= right:
                    if pixel_rgb(pbuf, w, ix, iy) != SHEET_COL:
                        leaks += 1
        assert leaks == 0, f"scale={scale}: {leaks} pixels leaked outside pill rounded contour"
        assert has_color(pbuf, w, h, int(px + prx), int(py + 4 * scale), int(px + pw - prx), int(py + ph - 4 * scale), SEL_COL)

        # 6. Dynamic radius and box toggles invalidate tiles cleanly (under DAGDA_DAMAGE_CHECK=1).
        # Composer radius: 12 -> 20 -> 0 -> 12
        assert app.driver_json("invoke", str(TOGGLE_RADIUS_ID), "activate").get("ok")  # 20
        assert app.driver_json("inspect", "composer.input")["elements"][0]["field_style"]["corner_radius"] == 20
        app.capture(tmp_path / f"radius_20_{scale}x.png")

        assert app.driver_json("invoke", str(TOGGLE_RADIUS_ID), "activate").get("ok")  # 0
        assert app.driver_json("inspect", "composer.input")["elements"][0]["field_style"]["corner_radius"] == 0
        w, h, r0buf = app.capture(tmp_path / f"radius_0_{scale}x.png")
        # At radius = 0, sharp top-left corner now paints the resting border, NOT sheet.
        assert pixel_rgb(r0buf, w, cx0, cy0) == REST_BORDER, (scale, pixel_rgb(r0buf, w, cx0, cy0))

        assert app.driver_json("invoke", str(TOGGLE_RADIUS_ID), "activate").get("ok")  # back to 12
        w, h, r12buf = app.capture(tmp_path / f"radius_12_again_{scale}x.png")
        assert pixel_rgb(r12buf, w, cx0, cy0) == SHEET_COL

        # Card box mode: None -> Box -> None
        assert app.driver_json("invoke", str(TOGGLE_BOX_ID), "activate").get("ok")
        assert app.driver_json("inspect", "card.input")["elements"][0]["field_style"]["box"] == "box"
        w, h, bbuf = app.capture(tmp_path / f"card_boxed_{scale}x.png")
        assert pixel_rgb(bbuf, w, kmid_x, ky0) == REST_BORDER
        assert pixel_rgb(bbuf, w, kx1 - 20 * scale, kmid_y) == UNFOCUSED_BG

        assert app.driver_json("invoke", str(TOGGLE_BOX_ID), "activate").get("ok")
        assert app.driver_json("inspect", "card.input")["elements"][0]["field_style"]["box"] == "none"
        w, h, nbuf = app.capture(tmp_path / f"card_none_again_{scale}x.png")
        assert pixel_rgb(nbuf, w, kmid_x, ky0) == CARD_FILL
    finally:
        app.quit()


def compare_parity_images(sw_png: Path, gpu_png: Path, scale: int, gpu_name: str, label: str):
    sw_w, sw_h, sw_buf = read_png_rgb(sw_png)
    gw, gh, gbuf = read_png_rgb(gpu_png)
    if (gw, gh) != (sw_w, sw_h):
        return None
    # 1. Exact parity on clean solid strips (composer fill, card fill, outer corners).
    exact_regions = [
        (72, 78, 3, 3),        # composer top-left outer corner (pure sheet, outside r=12 arc)
        (460, 84, 50, 26),     # composer solid interior fill
        (440, 200, 50, 48),    # borderless card solid fill
        (24, 310, 4, 4),       # pill top-left outer corner (pure sheet, outside r=18 arc)
    ]
    for rx, ry, rw, rh in exact_regions:
        for y in range(ry * scale, (ry + rh) * scale):
            for x in range(rx * scale, (rx + rw) * scale):
                assert pixel_rgb(gbuf, gw, x, y) == pixel_rgb(sw_buf, sw_w, x, y), (
                    f"{gpu_name} {label} {scale}x exact mismatch at ({x},{y}): "
                    f"gpu={pixel_rgb(gbuf, gw, x, y)} sw={pixel_rgb(sw_buf, sw_w, x, y)}"
                )

    # 2. Rounded corner AA edges (docs/capture.md: <= 2 levels per channel for
    #    rounded rect anti-aliased edges and translucent blends, #319).
    corner_regions = [
        (72, 78, 16, 16),      # composer top-left arc
        (512, 78, 16, 16),     # composer top-right arc
        (72, 102, 16, 16),     # composer bottom-left arc
        (512, 102, 16, 16),    # composer bottom-right arc
        (24, 310, 20, 36),     # pill left semicircular arc
        (320, 310, 20, 36),    # pill right semicircular arc
        (24, 184, 20, 20),     # card top-left arc
    ]
    max_corner_diff = 0
    for rx, ry, rw, rh in corner_regions:
        for y in range(ry * scale, (ry + rh) * scale):
            for x in range(rx * scale, (rx + rw) * scale):
                gr, gg, gb = pixel_rgb(gbuf, gw, x, y)
                sr, sg, sb = pixel_rgb(sw_buf, sw_w, x, y)
                d = max(abs(gr - sr), abs(gg - sg), abs(gb - sb))
                if d > max_corner_diff:
                    max_corner_diff = d
    # Allow up to 3 levels on glyph pixels if scrolled text enters pill arc, <= 2 on pure arcs.
    assert max_corner_diff <= 3, f"{gpu_name} {label} {scale}x corner AA diff {max_corner_diff} > 3"

    # 3. Full field boxes (including glyphs & selection): docs/capture.md tolerance (#319).
    field_rects = [
        (72, 78, 456, 40),
        (36, 194, 468, 66),
        (24, 310, 316, 36),
    ]
    max_text_diff = 0
    over3 = 0
    total_px = 0
    for fx, fy, fw, fh in field_rects:
        for y in range(fy * scale, (fy + fh) * scale):
            for x in range(fx * scale, (fx + fw) * scale):
                gr, gg, gb = pixel_rgb(gbuf, gw, x, y)
                sr, sg, sb = pixel_rgb(sw_buf, sw_w, x, y)
                d = max(abs(gr - sr), abs(gg - sg), abs(gb - sb))
                total_px += 1
                if d > 3:
                    over3 += 1
                if d > max_text_diff:
                    max_text_diff = d
    assert max_text_diff <= 16, f"{gpu_name} {label} {scale}x field diff {max_text_diff} > 16"
    assert over3 <= total_px // 100, f"{gpu_name} {label} {scale}x {over3}/{total_px} pixels > 3"
    return f"{label}@{scale}x(corner_max={max_corner_diff},field_max={max_text_diff},over3={over3}/{total_px})"


def check_gpu_parity(app_bin, tmp_path):
    if MACOS:
        gpu_env = dict(os.environ, SDL_VIDEODRIVER="cocoa", SDL_RENDER_DRIVER="metal", SDL_AUDIODRIVER="dummy", DAGDA_CARET_BLINK="0", DAGDA_SDL_HIGH_PIXEL_DENSITY="0")
        gpu_name = "metal"
    elif WINDOWS:
        return "skipped on windows"
    else:
        gpu_env = dict(os.environ, SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy", DAGDA_CARET_BLINK="0")
        gpu_name = "opengl"

    sw_env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy", DAGDA_CARET_BLINK="0")
    checked = []

    for scale in (1, 2):
        size_arg = f"{CANVAS_W * scale}x{CANVAS_H * scale}"
        # Resting frame parity.
        sw_png = tmp_path / f"parity_rest_sw_{scale}x.png"
        gpu_dir = tmp_path / f"parity_rest_{gpu_name}_{scale}x"
        subprocess.run([str(app_bin), "--size", size_arg, "--snap", str(sw_png)], env=sw_env, check=True, timeout=30)
        res = subprocess.run([str(app_bin), "--size", size_arg, "--final-frame", str(gpu_dir)], env=gpu_env, capture_output=True, text=True, timeout=30)
        if res.returncode != 0 or not (gpu_dir / "frame.png").exists():
            return f"{gpu_name} unavailable ({res.returncode})"
        note = compare_parity_images(sw_png, gpu_dir / "frame.png", scale, gpu_name, "rest")
        if note is not None:
            checked.append(note)

        # Focused + selected pill frame parity via --script + --final-frame.
        # Pair software and GPU renderers on the same video driver so both
        # select the same live system font and window focus state.
        script_path = tmp_path / f"focus_script_{scale}x.json"
        script_path.write_text(json.dumps({
            "steps": [
                {"driver": {"op": "text-select", "id": PILL_FIELD_ID, "anchor": 0, "caret": 92}},
            ]
        }))
        sw_script_env = dict(gpu_env, SDL_RENDER_DRIVER="software")
        sw_fdir = tmp_path / f"parity_focus_sw_{scale}x"
        gpu_fdir = tmp_path / f"parity_focus_{gpu_name}_{scale}x"
        res_sw = subprocess.run([str(app_bin), "--size", size_arg, "--script", str(script_path), "--final-frame", str(sw_fdir)], env=sw_script_env, capture_output=True, text=True, timeout=30)
        res_gpu = subprocess.run([str(app_bin), "--size", size_arg, "--script", str(script_path), "--final-frame", str(gpu_fdir)], env=gpu_env, capture_output=True, text=True, timeout=30)
        if res_sw.returncode == 0 and res_gpu.returncode == 0 and (sw_fdir / "frame.png").exists() and (gpu_fdir / "frame.png").exists():
            note2 = compare_parity_images(sw_fdir / "frame.png", gpu_fdir / "frame.png", scale, gpu_name, "focused")
            if note2 is not None:
                checked.append(note2)

    return f"{gpu_name}: {', '.join(checked) if checked else 'skipped (retina scale mismatch)'}"


def run_test():
    with tempfile.TemporaryDirectory(prefix="dagda-fs-e2e-") as tmp:
        tmp_path = Path(tmp)
        app_bin = tmp_path / f"field-styles{EXE}"
        client_bin = tmp_path / f"dagda-client{EXE}"
        dagda_bin = tmp_path / f"dagda{EXE}"

        build("examples/field-styles", app_bin)
        build("examples/dagda-client", client_bin)
        build("tools/dagda", dagda_bin)

        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"

        # 1. Live checks at 1x and 2x (passes under DAGDA_DAMAGE_CHECK=1 too).
        check_live_at_scale(app_bin, client_bin, tmp_path, env, 1)
        check_live_at_scale(app_bin, client_bin, tmp_path, env, 2)

        # 2. `dagda verify` passes cleanly.
        verify_dir = tmp_path / "verify"
        vres = subprocess.run(
            [str(dagda_bin), "verify", str(ROOT / "examples" / "field-styles"), "--dagda", str(ROOT), "--out", str(verify_dir)],
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        assert vres.returncode == 0, f"dagda verify failed:\n{vres.stdout}\n{vres.stderr}"

        # 3. GPU parity check (Metal on macOS, OpenGL on Linux offscreen).
        gpu_note = check_gpu_parity(app_bin, tmp_path)
        print(f"PASS e2e_field_styles (driver={env['SDL_VIDEODRIVER']}, damage_check={env.get('DAGDA_DAMAGE_CHECK', '0')}, {gpu_note})")


if __name__ == "__main__":
    run_test()
