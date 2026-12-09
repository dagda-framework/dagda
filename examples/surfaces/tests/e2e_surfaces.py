#!/usr/bin/env python3
"""End-to-end acceptance test for surfaces (#312).

Covers the gallery at 1x and 2x on the software renderer, the driver tree
for resting, disabled and toggled states, live hover and pressed pixels
and the pressed offset, and software/GPU pixel parity when a GPU renderer
is available.
"""

import json
import os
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
    assert (w, h) == (480 * scale, 320 * scale), (w, h, scale)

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
    assert els["ellipse.flat"]["surface"]["state"] == "normal"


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
                [str(app_bin), "--size", f"{480 * scale}x{320 * scale}", "--snap", str(png), "--tree", str(tree)],
                env=env, check=True, timeout=30, stdout=subprocess.DEVNULL,
            )
            w, h, buf = read_png_rgb(png)
            check_gallery(buf, w, h, scale)
            check_tree(json.loads(tree.read_text()))
            sw[scale] = (w, h, buf)

        gpu_note = "offscreen/opengl unavailable on this host"
        gl_png = tmp / "gl_1x.png"
        gl_env = dict(os.environ, SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy")
        gl_run = subprocess.run(
            [str(app_bin), "--size", "480x320", "--snap", str(gl_png)],
            env=gl_env, capture_output=True, text=True, timeout=30,
        )
        if gl_run.returncode == 0 and gl_png.exists():
            gw, gh, gbuf = read_png_rgb(gl_png)
            w1, h1, b1 = sw[1]
            assert (gw, gh) == (w1, h1)
            # The bevelled rectangle has no text and a hard edge, so the
            # whole shape matches. Button samples avoid glyph pixels.
            for y in range(16, 80):
                for x in range(16, 112):
                    assert pixel(gbuf, gw, x, y) == pixel(b1, w1, x, y), (x, y)
            samples = [
                (180, 48), (310, 16), (310, 95),
                (20, 110), (20, 157), (170, 110), (178, 118),
                (332, 118), (24, 184), (170, 180), (328, 180),
            ]
            for x, y in samples:
                assert pixel(gbuf, gw, x, y) == pixel(b1, w1, x, y), (x, y, pixel(gbuf, gw, x, y), pixel(b1, w1, x, y))
            gpu_note = "exact offscreen/opengl parity"

        live_states(app_bin, client_bin, tmp)
        print(f"e2e_surfaces: OK (1x/2x software + driver tree + hover/pressed; {gpu_note})")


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

        send(["move 240 134"])
        hover = inspect_map()["btn.raised"]["surface"]
        assert hover["state"] == "hover", hover
        assert hover["color"] == {"r": 224, "g": 72, "b": 60, "a": 255}, hover
        assert hover["bevel"]["kind"] == "raised", hover
        hw, hh, hbuf = read_png_rgb(screenshot("hover"))
        assert pixel(hbuf, hw, 178, 118) == RAISED_HOVER, pixel(hbuf, hw, 178, 118)
        assert pixel(hbuf, hw, 171, 111) == RAISED_LIGHT, pixel(hbuf, hw, 171, 111)

        send(["down 240 134"])
        pressed = inspect_map()["btn.raised"]["surface"]
        assert pressed["state"] == "pressed", pressed
        assert pressed["color"] == {"r": 170, "g": 40, "b": 32, "a": 255}, pressed
        assert pressed["bevel"]["kind"] == "inset", pressed
        assert "pressed_offset" not in pressed
        pw, ph, pbuf = read_png_rgb(screenshot("pressed"))
        assert pixel(pbuf, pw, 178, 118) == RAISED_PRESSED, pixel(pbuf, pw, 178, 118)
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
