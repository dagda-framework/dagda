#!/usr/bin/env python3
"""End-to-end driver & pixel acceptance test for #133 element rotation.

Verifies on SDL dummy and offscreen:
  1. Rotated Rectangle and Image pixels land inside the rotated outline (outside
     unrotated bounds) and clear the unrotated wings.
  2. Driver hit-test hits a point inside the rotated shape outside its unrotated bounds.
  3. Downstream rotated editable field un-rotates on focus via App.on_text_selection,
     edits text cleanly, and restores its rotation on blur.
  4. Combined 200% zoom + 90-degree rotation hit-test agreement.
"""

import json
import os
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(os.environ["DAGDA_REPO"]).resolve() if os.environ.get("DAGDA_REPO") else Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")


def read_png_rgba(path):
    data = Path(path).read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    pos = 8
    w = h = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length, ctype = struct.unpack(">I4s", data[pos : pos + 8])
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bit_depth, color_type = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    assert bit_depth == 8 and color_type in (2, 6), (bit_depth, color_type)
    bpp = 4 if color_type == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(w * h * bpp)
    prev = bytearray(stride)
    for y in range(h):
        ftype = raw[y * (stride + 1)]
        row = bytearray(raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)])
        if ftype == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        out[y * stride : (y + 1) * stride] = row
        prev = row
    return w, h, bpp, out


def pixel_rgb(w, bpp, buf, x, y):
    idx = (y * w + x) * bpp
    return buf[idx], buf[idx + 1], buf[idx + 2]


class Window:
    def __init__(self, binary, client):
        self.client = client
        self.tmpdir = Path(tempfile.mkdtemp(prefix="dagda-rot-sock-"))
        self.socket = self.tmpdir / "rot.sock"
        self.proc = None
        self.fd = None
        self.buf = bytearray()
        args = [str(binary), "--size", "640x400", "--control-stdin", "--socket", str(self.socket)]
        try:
            self.proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            self.fd = self.proc.stdout.fileno()
            self._wait_ready()
        except BaseException:
            self.close()
            raise

    def _read_line(self, timeout=5.0):
        deadline = time.monotonic() + timeout
        while True:
            nl = self.buf.find(b"\n")
            if nl >= 0:
                raw = bytes(self.buf[:nl])
                del self.buf[: nl + 1]
                return raw.decode("utf-8", errors="replace").rstrip("\r")
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("timeout")
            r, _, _ = select.select([self.fd], [], [], rem)
            if r:
                chunk = os.read(self.fd, 4096)
                if not chunk:
                    raise EOFError("exited")
                self.buf.extend(chunk)

    def _wait_ready(self):
        deadline = time.monotonic() + 10.0
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("READY timeout")
            line = self._read_line(timeout=rem)
            if line == "READY":
                return
            if line.startswith("CONTROL_ERR"):
                raise RuntimeError(line)

    def send(self, cmd):
        self.proc.stdin.write((cmd + "\n").encode("utf-8"))
        self.proc.stdin.flush()

    def settle(self):
        self.send("window-info")
        while True:
            line = self._read_line(timeout=5.0)
            if line.startswith("CONTROL_ERR"):
                raise RuntimeError(line)
            if line.startswith("CONTROL_") and "window-info" in line:
                return

    def screenshot(self, path):
        self.send(f"screenshot {path}")
        while True:
            line = self._read_line(timeout=5.0)
            if line.startswith("CONTROL_ERR"):
                raise RuntimeError(line)
            if line.startswith("CONTROL_OK screenshot="):
                return

    def client_json(self, *args):
        out = subprocess.check_output([str(self.client), str(self.socket), *args], text=True, timeout=10)
        return json.loads(out)

    def find(self, role):
        for el in self.client_json("inspect").get("elements", []):
            if el.get("role") == role:
                return el
        return None

    def hit_test(self, x, y):
        return self.client_json("hit-test", f"{x:.2f}", f"{y:.2f}")

    def close(self):
        if self.proc is not None:
            if self.proc.poll() is None:
                try:
                    self.proc.terminate()
                    self.proc.wait(timeout=3)
                except Exception:
                    self.proc.kill()
                    self.proc.wait(timeout=3)
            if self.proc.stdin:
                self.proc.stdin.close()
            if self.proc.stdout:
                self.proc.stdout.close()
        shutil.rmtree(self.tmpdir, ignore_errors=True)


def run_all(binary, client):
    w = Window(binary, client)
    try:
        # 1. Inspect reports rotation on rotated elements and omits it on unrotated chrome.
        rect = w.find("rot.rect")
        img = w.find("rot.img")
        field = w.find("rot.field")
        btn = w.find("chrome.zoom200")
        assert rect["rotation"] == 90, rect
        assert img["rotation"] == 90, img
        assert field["rotation"] == 30, field
        assert "rotation" not in btn, btn

        # 2. Pixel check of rotated Rectangle and rotated Image via screenshot.
        shot = w.tmpdir / "rot.png"
        w.screenshot(shot)
        pw, ph, bpp, buf = read_png_rgba(shot)
        sx, sy = pw / 640.0, ph / 400.0
        # Inside 90-deg rotated rect (140, 170) - outside unrotated y=[205..235]: red!
        r, g, b = pixel_rgb(pw, bpp, buf, int(140 * sx), int(170 * sy))
        assert r > 180 and g < 80, f"expected red inside rotated rect, got {(r, g, b)}"
        # Outside 90-deg rotated rect (85, 220) - inside unrotated x=[70..210]: background!
        r2, g2, b2 = pixel_rgb(pw, bpp, buf, int(85 * sx), int(220 * sy))
        assert r2 < 80, f"expected background outside rotated rect, got {(r2, g2, b2)}"
        # Inside 90-deg rotated image (300, 170) - outside unrotated y=[205..235]: green!
        ri, gi, bi = pixel_rgb(pw, bpp, buf, int(300 * sx), int(170 * sy))
        assert gi > 180 and ri < 80, f"expected green inside rotated image, got {(ri, gi, bi)}"
        print("PASS: rotated Rectangle and Image pixel checks")

        # 3. Hit-test hits point inside rotated rect outside unrotated bounds, and misses rotated-away wing.
        ht_in = w.hit_test(140, 170)
        assert ht_in["ok"] and ht_in["id"] == rect["id"], ht_in
        ht_out = w.hit_test(85, 220)
        assert ht_out["ok"] and ht_out["id"] is None, ht_out
        print("PASS: rotated outline hit-testing")

        # 4. Downstream rotated editable field: click focuses and un-rotates (rotation omitted),
        #    typing edits text, blur restores rotation=30.
        fb = field["bounds"]
        w.send(f"click {int(fb['x'] + fb['width'] / 2)} {int(fb['y'] + fb['height'] / 2)}")
        w.settle()
        w.settle()
        assert "rotation" not in w.find("rot.field"), w.find("rot.field")
        w.send("text !")
        w.settle()
        w.settle()
        assert "!" in w.find("rot.field")["text"], w.find("rot.field")
        # Blur by clicking empty space (20, 380) -> rotation=30 restored.
        w.send("click 20 380")
        w.settle()
        w.settle()
        assert w.find("rot.field")["rotation"] == 30, w.find("rot.field")
        print("PASS: downstream un-rotate-while-editing workflow")

        # 5. Combined 200% zoom + 90-degree rotation hit-test.
        bb = btn["bounds"]
        w.send(f"click {int(bb['x'] + bb['width'] / 2)} {int(bb['y'] + bb['height'] / 2)}")
        w.settle()
        w.settle()
        img_z = w.find("rot.img")
        izb = img_z["bounds"]
        # Image centre at 200% zoom: test a point along the rotated vertical arm outside unrotated izb!
        cx = izb["x"] + izb["width"] / 2
        cy = izb["y"] + izb["height"] / 2
        probe_y = cy - izb["width"] * 0.35  # 90-deg rotated half-height = width/2
        assert probe_y < izb["y"], (probe_y, izb)
        ht_z = w.hit_test(cx, probe_y)
        assert ht_z["ok"] and ht_z["id"] == img_z["id"], (cx, probe_y, izb, ht_z)
        print("PASS: combined 200% zoom + 90-degree rotation hit-test")
    finally:
        w.close()


def main():
    tmpdir = Path(tempfile.mkdtemp(prefix="dagda-rot-build-"))
    try:
        binary = tmpdir / "element-rotation"
        client = tmpdir / "dagda-client"
        subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"])
        subprocess.check_call([ODIN, "build", str(ROOT / "examples" / "dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client}"])
        run_all(binary, client)
        print("ALL ELEMENT-ROTATION SCENARIOS PASSED")
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


if __name__ == "__main__":
    main()
