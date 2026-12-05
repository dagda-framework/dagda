#!/usr/bin/env python3
"""Pixel acceptance for App.label_styles (examples/label-style).

Runs the example under --control-stdin, steps through its variants with the
app's Right key (each rewrites the borrowed style table and rebuilds), and
checks screenshots plus driver inspect after every rebuild:

  - Box None leaves the slide background at the box edges and interior
    corners, where the Box case paints its border and fill.
  - Text color, visible size (glyph height against the default size and
    against a 2x window), and left / center / right and top / middle
    alignment measured from rendered glyph edges.
  - Hard line breaks (one band of glyphs per line) and clipping: an
    overflowing, exactly centered title and a too-tall body paint nothing
    outside their boxes.
  - Omitted styles keep the legacy look (boxed, default color, centered
    single line, left/top multiline) and report no "style" in inspect.
  - Inspect reports exactly the style that was painted.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/label-style/tests/e2e_label_style.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/label-style/tests/e2e_label_style.py
"""

import json
import os
import runpy
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
TIMEOUT = 5.0
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]

SHEET = (26, 31, 42)
BOX_FILL = (31, 36, 47)
BOX_BORDER = (56, 65, 84)
GOLD = (255, 206, 84)
MINT = (120, 230, 190)
TITLE = (180, 40, 600, 110)  # canvas x, y, w, h
BODY = (180, 180, 600, 240)
FOOTER = (180, 450, 600, 60)
PAD = 16  # host label padding at canvas scale 1 (16 points, clamped scale)


def is_gold(p):
    return p[0] > 150 and p[1] > 120 and p[2] < 140 and p[0] - p[2] > 60


def is_mint(p):
    return p[1] > 130 and p[2] > 100 and p[1] - p[0] > 40


def is_white(p):
    return min(p) > 150 and max(p) - min(p) < 40


class Shot:
    def __init__(self, path: Path, scale: float):
        self.w, self.h, self.px = decode_png_rgb(path)
        self.s = scale

    def at(self, x, y):
        """Pixel at canvas point (x, y), sampled at the pixel center."""
        px, py = int(x * self.s), int(y * self.s)
        i = (py * self.w + px) * 3
        return tuple(self.px[i : i + 3])

    def bbox(self, rect, pred):
        """Canvas-unit bbox (x0, y0, x1, y1) of matching pixels inside rect (pixel space scan)."""
        x, y, w, h = (int(v * self.s) for v in rect)
        xs, ys = [], []
        for py in range(max(y, 0), min(y + h, self.h)):
            row = py * self.w
            for px in range(max(x, 0), min(x + w, self.w)):
                i = (row + px) * 3
                if pred(tuple(self.px[i : i + 3])):
                    xs.append(px)
                    ys.append(py)
        if not xs:
            return None
        return (min(xs) / self.s, min(ys) / self.s, (max(xs) + 1) / self.s, (max(ys) + 1) / self.s)

    def bands(self, rect, pred):
        """Row bands (y0, y1) containing matching pixels: one per text line."""
        x, y, w, h = (int(v * self.s) for v in rect)
        rows = []
        for py in range(max(y, 0), min(y + h, self.h)):
            row = py * self.w
            if any(pred(tuple(self.px[(row + px) * 3 : (row + px) * 3 + 3])) for px in range(x, x + w)):
                rows.append(py)
        out = []
        for r in rows:
            if out and r == out[-1][1] + 1:
                out[-1][1] = r
            else:
                out.append([r, r])
        return [(a / self.s, (b + 1) / self.s) for a, b in out]


def near(a, b, tol, what):
    assert abs(a - b) <= tol, f"{what}: {a:.1f} vs {b:.1f} (tol {tol})"


def edges_and_corners(rect, inset=3):
    x, y, w, h = rect
    edges = [(x, y), (x + w - 1, y), (x, y + h - 1), (x + w - 1, y + h - 1), (x + w / 2, y), (x, y + h / 2)]
    corners = [(x + inset, y + inset), (x + w - 1 - inset, y + inset), (x + inset, y + h - 1 - inset), (x + w - 1 - inset, y + h - 1 - inset)]
    return edges, corners


class Window:
    def __init__(self, binary, client, size, env, tmp):
        self.client, self.tmp = client, tmp
        self.sock = Path(tempfile.mkdtemp(prefix="dagda-label-sock-")) / "s.sock"
        self.proc = subprocess.Popen([str(binary), "--size", size, "--control-stdin", "--socket", str(self.sock)],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.buf, self.lines, self.n = bytearray(), [], 0

    def _pump(self, wait):
        ready, _, _ = select.select([self.proc.stdout.fileno()], [], [], max(0.0, wait))
        if ready:
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                raise EOFError(f"window exited: {self.proc.stderr.read().decode(errors='replace')}")
            self.buf.extend(chunk)
            while (nl := self.buf.find(b"\n")) >= 0:
                self.lines.append(self.buf[:nl].decode())
                del self.buf[: nl + 1]

    def wait(self, pred, start=0):
        deadline = time.monotonic() + TIMEOUT
        while True:
            for line in self.lines[start:]:
                if pred(line):
                    return line
            if time.monotonic() > deadline:
                raise TimeoutError(f"no matching line in {self.lines[start:]}")
            self._pump(deadline - time.monotonic())

    def send(self, cmd):
        start = len(self.lines)
        self.proc.stdin.write((cmd + "\n").encode())
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), line
        return start

    def inspect(self):
        out = subprocess.run([str(self.client), str(self.sock), "inspect"], capture_output=True, text=True, timeout=TIMEOUT).stdout
        resp = json.loads(out)
        assert resp.get("ok") is True, resp
        return {e["role"]: e for e in resp["elements"]}

    def variant(self, n, name):
        start = self.send("key right")
        self.wait(lambda l: l == f"VARIANT {n} {name}", start)

    def shot(self, scale):
        self.inspect()  # one round trip: the rebuild has run and been presented
        self.n += 1
        path = self.tmp / f"shot{self.n}.png"
        self.send(f"screenshot {path}")
        return Shot(path, scale)

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)
        shutil.rmtree(self.sock.parent, ignore_errors=True)


def check_variants(w: Window, report):
    els = w.inspect()
    assert els["slide.title"]["style"] == {"box": "none", "color": {"r": 255, "g": 206, "b": 84, "a": 255}, "font_size": 56, "align": "center", "valign": "middle"}, els["slide.title"]
    assert els["slide.body"]["style"] == {"box": "none", "color": {"r": 120, "g": 230, "b": 190, "a": 255}, "font_size": 30, "align": "left", "valign": "top"}, els["slide.body"]
    assert els["slide.footer"]["style"] == {"align": "right"}, els["slide.footer"]

    s0 = w.shot(1)
    # Box None: background at edges and interior corners of title and body.
    for rect in (TITLE, BODY):
        edges, corners = edges_and_corners(rect)
        for p in edges + corners:
            assert s0.at(*p) == SHEET, f"None box at {p}: {s0.at(*p)}"
    # Title: gold, centered, middle, 56 pt.
    tb = s0.bbox(TITLE, is_gold)
    assert tb, "no gold title pixels"
    near(tb[0] - TITLE[0], TITLE[0] + TITLE[2] - tb[2], 4, "title center (left vs right margin)")
    near((tb[1] + tb[3]) / 2, TITLE[1] + TITLE[3] / 2, 10, "title vertical middle")
    title_h56 = tb[3] - tb[1]
    assert 0.6 * 56 <= title_h56 <= 1.1 * 56, f"56 pt title glyph height {title_h56}"
    assert s0.bbox(TITLE, is_white) is None, "title painted in the default color"
    # Body: mint, three hard lines, left/top.
    bands = s0.bands(BODY, is_mint)
    assert len(bands) == 3, f"expected 3 body lines, got {bands}"
    near(bands[1][0] - bands[0][0], 41, 2, "body line pitch (ceil(30*1.35))")
    bb = s0.bbox(BODY, is_mint)
    near(bb[0], BODY[0] + PAD, 3, "body left edge")
    assert BODY[1] + 12 <= bb[1] <= BODY[1] + 12 + 0.4 * 30, f"body top-aligned glyph top {bb[1]}"
    # Footer: only align set; box and default color stay.
    fe, fc = edges_and_corners(FOOTER)
    assert s0.at(*fe[0]) == BOX_BORDER and s0.at(*fc[0]) == BOX_FILL, (s0.at(*fe[0]), s0.at(*fc[0]))
    fb = s0.bbox(FOOTER, is_white)
    near(fb[2], FOOTER[0] + FOOTER[2] - PAD, 3, "footer right edge")
    report.append(f"presented: title {tb[2]-tb[0]:.0f}x{title_h56:.0f} centered, body 3 lines left at {bb[0]:.0f}, footer right at {fb[2]:.0f}")

    w.variant(1, "boxed")
    assert w.inspect()["slide.title"]["style"]["box"] == "box"
    s1 = w.shot(1)
    edges, corners = edges_and_corners(TITLE)
    for p in edges:
        assert s1.at(*p) == BOX_BORDER, f"Box edge {p}: {s1.at(*p)}"
    for p in corners:
        assert s1.at(*p) == BOX_FILL, f"Box corner {p}: {s1.at(*p)}"
    assert s1.bbox(TITLE, is_gold) == tb, "boxed title text moved"
    report.append("boxed vs none: border/fill vs background at 6 edge and 4 corner points")

    w.variant(2, "right-middle")
    st = w.inspect()
    assert st["slide.title"]["style"]["align"] == "right" and st["slide.title"]["style"]["valign"] == "top"
    assert st["slide.body"]["style"]["align"] == "right" and st["slide.body"]["style"]["valign"] == "middle"
    s2 = w.shot(1)
    tb2 = s2.bbox(TITLE, is_gold)
    near(tb2[2], TITLE[0] + TITLE[2] - PAD, 4, "title right edge")
    assert TITLE[1] + 12 <= tb2[1] <= TITLE[1] + 12 + 0.4 * 56, f"title top-aligned glyph top {tb2[1]}"
    for y0, y1 in s2.bands(BODY, is_mint):
        lb = s2.bbox((BODY[0], y0, BODY[2], y1 - y0), is_mint)
        near(lb[2], BODY[0] + BODY[2] - PAD, 3, f"body line right edge at y={y0}")
    bb2 = s2.bbox(BODY, is_mint)
    near((bb2[1] + bb2[3]) / 2, BODY[1] + BODY[3] / 2, 12, "body vertical middle")
    report.append(f"right/top title ends at {tb2[2]:.0f}; right/middle body centred at y={(bb2[1]+bb2[3])/2:.0f}")

    w.variant(3, "unstyled")
    st = w.inspect()
    for role in ("slide.title", "slide.body", "slide.footer"):
        assert "style" not in st[role], st[role]
    s3 = w.shot(1)
    for rect in (TITLE, BODY):
        e, c = edges_and_corners(rect)
        assert s3.at(*e[0]) == BOX_BORDER and s3.at(*c[0]) == BOX_FILL
    tb3 = s3.bbox(TITLE, is_white)
    near(tb3[0] - TITLE[0], TITLE[0] + TITLE[2] - tb3[2], 4, "default single-line centered")
    title_h24 = tb3[3] - tb3[1]
    near(title_h56 / title_h24, 56 / 24, 0.35, "56 pt vs default 24 pt glyph height ratio")
    bb3 = s3.bbox(BODY, is_white)
    near(bb3[0], BODY[0] + PAD, 3, "default multiline left")
    assert len(s3.bands(BODY, is_white)) == 3
    report.append(f"unstyled: legacy box/colour/alignment, no inspect style; glyph height 56pt/24pt = {title_h56/title_h24:.2f}")

    w.variant(4, "overflow")
    assert w.inspect()["slide.body"]["style"]["font_size"] == 40
    s4 = w.shot(1)
    # Exactly centered overflowing title: glyphs reach both clipped sides,
    # nothing outside the box (2-point interior clip).
    tb4 = s4.bbox(TITLE, is_gold)
    assert tb4[0] <= TITLE[0] + 4 and tb4[2] >= TITLE[0] + TITLE[2] - 4, f"overflowing centered title not clipped at both sides: {tb4}"
    for rect in ((0, TITLE[1], TITLE[0], TITLE[3]), (TITLE[0] + TITLE[2], TITLE[1], 960 - TITLE[0] - TITLE[2], TITLE[3])):
        assert s4.bbox(rect, lambda p: p != SHEET) is None, f"title paint outside its box in {rect}"
    below = (BODY[0], BODY[1] + BODY[3], BODY[2], FOOTER[1] - BODY[1] - BODY[3])
    assert s4.bbox(below, lambda p: p != SHEET) is None, "body paint below its box"
    bands4 = s4.bands(BODY, is_mint)
    assert len(bands4) >= 4 and bands4[-1][1] >= BODY[1] + BODY[3] - 4, f"tall body not cut at its bottom: {bands4}"
    report.append(f"overflow: title clipped at both sides {tb4[0]:.0f}..{tb4[2]:.0f}, body {len(bands4)} lines cut at {bands4[-1][1]:.0f}")

    w.variant(5, "color-only")
    assert w.inspect()["slide.title"]["style"] == {"color": {"r": 255, "g": 206, "b": 84, "a": 255}}
    s5 = w.shot(1)
    e, c = edges_and_corners(TITLE)
    assert s5.at(*e[0]) == BOX_BORDER and s5.at(*c[0]) == BOX_FILL, "color-only title lost its default box"
    tb5 = s5.bbox(TITLE, is_gold)
    near(tb5[3] - tb5[1], title_h24, 2, "color-only keeps the default size")
    near(tb5[0], tb3[0], 1, "color-only keeps the default centering")
    report.append("color-only: default box, size and centering kept")

    w.variant(6, "center-body")
    assert w.inspect()["slide.body"]["style"]["align"] == "center"
    s6 = w.shot(1)
    for y0, y1 in s6.bands(BODY, is_mint):
        lb = s6.bbox((BODY[0], y0, BODY[2], y1 - y0), is_mint)
        near(lb[0] - BODY[0], BODY[0] + BODY[2] - lb[2], 4, f"centered body line at y={y0}")
    report.append("center-body: each hard line centered")
    return title_h56


def check_scale(w: Window, title_h56_1x, report):
    els = w.inspect()
    t = els["slide.title"]
    assert t["style"]["font_size"] == 56 and t["canvas_bounds"]["width"] == 600, t
    s = w.shot(2)
    tb = s.bbox(TITLE, is_gold)
    near((tb[3] - tb[1]) * 2 / title_h56_1x, 2, 0.15, "2x window doubles the 56 pt title")
    near(tb[0] - TITLE[0], TITLE[0] + TITLE[2] - tb[2], 3, "2x title centered")
    edges, corners = edges_and_corners(TITLE)
    for p in edges + corners:
        assert s.at(*p) == SHEET, f"2x None box at {p}: {s.at(*p)}"
    report.append(f"2x window: title glyph height {(tb[3]-tb[1])*2:.0f}px vs {title_h56_1x:.0f}px")


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-label-") as tmpdir:
        tmp = Path(tmpdir)
        binary, client = tmp / "label-style", tmp / "dagda-client"
        subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"], cwd=ROOT)
        subprocess.check_call([ODIN, "build", "examples/dagda-client", f"-collection:dagda={ROOT}", f"-out:{client}"], cwd=ROOT)
        report = []
        w = Window(binary, client, "960x540", env, tmp)
        try:
            w.wait(lambda l: l == "READY")
            h56 = check_variants(w, report)
        finally:
            w.close()
        w = Window(binary, client, "1920x1080", env, tmp)
        try:
            w.wait(lambda l: l == "READY")
            check_scale(w, h56, report)
        finally:
            w.close()
    print(f"PASS  label-style on {env['SDL_VIDEODRIVER']}")
    for line in report:
        print(f"      {line}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
