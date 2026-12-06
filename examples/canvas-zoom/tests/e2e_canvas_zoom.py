#!/usr/bin/env python3
"""End-to-end driver & pointer acceptance test for #132 canvas zoom.

Exercises 50%, 100%, and 200% zoom, panning & chrome isolation, shape hit-test,
editable text + IME area geometry, Ctrl+wheel, and pinch on SDL dummy and offscreen.
"""

import json
import os
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(os.environ["DAGDA_REPO"]).resolve() if os.environ.get("DAGDA_REPO") else Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
PRIMARY = "cmd" if sys.platform == "darwin" else "ctrl"


class Window:
    def __init__(self, binary, client):
        self.client = client
        self.tmpdir = Path(tempfile.mkdtemp(prefix="dagda-cz-sock-"))
        self.socket = self.tmpdir / "cz.sock"
        self.proc = None
        self.fd = None
        self.buf = bytearray()
        args = [str(binary), "--size", "800x500", "--control-stdin", "--socket", str(self.socket)]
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
                raise TimeoutError("timeout waiting for line")
            r, _, _ = select.select([self.fd], [], [], rem)
            if r:
                chunk = os.read(self.fd, 4096)
                if not chunk:
                    raise EOFError("window exited")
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

    def ime_area(self):
        self.send("ime-area")
        while True:
            line = self._read_line(timeout=5.0)
            if line.startswith("CONTROL_ERR"):
                raise RuntimeError(line)
            if line.startswith("CONTROL_OK ime-area "):
                m = re.search(r"x=(-?\d+) y=(-?\d+) w=(\d+) h=(\d+) cursor=(-?\d+)", line)
                assert m, line
                return {k: int(v) for k, v in zip(["x", "y", "w", "h", "cursor"], m.groups())}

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

    def click(self, role):
        b = self.find(role)["bounds"]
        self.send(f"click {int(b['x'] + b['width'] / 2)} {int(b['y'] + b['height'] / 2)}")
        self.settle()

    def status(self):
        el = self.find("chrome.status")
        m = re.fullmatch(r"zoom=([0-9.]+) pan=(-?\d+),(-?\d+) hits=(\d+) zev=(\d+) src=(\S+)", el["text"])
        assert m, el["text"]
        return {
            "zoom": float(m.group(1)),
            "pan_x": int(m.group(2)),
            "pan_y": int(m.group(3)),
            "hits": int(m.group(4)),
            "zev": int(m.group(5)),
            "src": m.group(6),
        }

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
        chrome_ref = w.find("chrome.zoom100")["bounds"]
        hits_expected = 0

        # 1. Verify 50%, 100%, and 200% zoom: shape hit-test, pointer click, text edit, IME area, and chrome isolation.
        for btn_role, scale, marker in [
            ("chrome.zoom50", 0.5, "A"),
            ("chrome.zoom100", 1.0, "B"),
            ("chrome.zoom200", 2.0, "C"),
        ]:
            w.click(btn_role)
            st = w.status()
            assert abs(st["zoom"] - scale) < 0.01, (scale, st)
            # Chrome bounds are completely unaffected by zoom.
            assert w.find("chrome.zoom100")["bounds"] == chrome_ref

            shape = w.find("zoom.shape")
            sb = shape["bounds"]
            assert abs(sb["width"] - 120 * scale) < 0.5, (scale, sb)
            assert abs(sb["height"] - 80 * scale) < 0.5, (scale, sb)

            # Driver hit-test and pointer click hit zoom.shape at its zoomed window centre.
            cx, cy = sb["x"] + sb["width"] / 2, sb["y"] + sb["height"] / 2
            ht = w.hit_test(cx, cy)
            assert ht["ok"] and ht["id"] == shape["id"], (scale, ht)
            w.send(f"click {int(cx)} {int(cy)}")
            w.settle()
            hits_expected += 1
            assert w.status()["hits"] == hits_expected, (scale, w.status())

            # Click near the start vs further right inside zoomed field to verify
            # pointer caret placement and distinct IME candidate X at differing offsets.
            field = w.find("zoom.field")
            fb = field["bounds"]
            assert abs(fb["width"] - 220 * scale) < 0.5, (scale, fb)
            fy = fb["y"] + fb["height"] / 2
            w.send(f"click {int(fb['x'] + 2)} {int(fy)}")
            w.settle()
            w.settle()
            ime_start = w.ime_area()
            assert ime_start["w"] > 0 and ime_start["h"] > 0, (scale, ime_start)
            assert ime_start["y"] >= int(fb["y"]) - 2 and ime_start["y"] <= int(fb["y"] + fb["height"]) + 2, (scale, ime_start, fb)

            # Click past the first few glyphs (no select-all shortcut!) and verify candidate X increases.
            w.send(f"click {int(fb['x'] + fb['width'] * 0.45)} {int(fy)}")
            w.settle()
            w.settle()
            ime_mid = w.ime_area()
            assert ime_mid["x"] + ime_mid["cursor"] > ime_start["x"] + ime_start["cursor"], (scale, ime_start, ime_mid)

            # Type marker directly at the pointer-placed caret (must land inside/after prefix, not at index 0).
            before_text = w.find("zoom.field")["text"]
            w.send(f"text {marker}")
            w.settle()
            after_text = w.find("zoom.field")["text"]
            assert len(after_text) == len(before_text) + 1 and marker in after_text[1:], (scale, before_text, after_text)

        assert all(m in w.find("zoom.field")["text"] for m in ("A", "B", "C")), w.find("zoom.field")
        print("PASS: 50%, 100%, and 200% zoom shape hits, text editing, IME geometry, and chrome isolation")

        # 2. Panning at 200%: zoomed shape extending behind chrome bar cannot be hit inside chrome bar.
        w.click("chrome.pan")
        st = w.status()
        assert st["pan_y"] == 120, st
        ht_chrome = w.hit_test(200, 60)
        assert ht_chrome["ok"] and ht_chrome["id"] is not None and ht_chrome["id"] != w.find("zoom.shape")["id"], ht_chrome
        print("PASS: panning clips zoomed elements behind chrome bar")

        # 3. Ctrl+wheel and Pinch zoom gestures invoke App.on_zoom and update resolved bounds.
        w.click("chrome.zoom100")
        w.send("zoom-wheel 2 400 250")
        w.settle()
        st = w.status()
        assert st["src"] == "wheel" and st["zoom"] > 1.15, st
        w.send("pinch 0.5")
        w.settle()
        st = w.status()
        assert st["src"] == "pinch" and st["zoom"] < 0.7, st
        print("PASS: Ctrl+wheel and pinch gestures drive App.on_zoom")
    finally:
        w.close()


def main():
    tmpdir = Path(tempfile.mkdtemp(prefix="dagda-cz-build-"))
    try:
        binary = tmpdir / "canvas-zoom"
        client = tmpdir / "dagda-client"
        subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"])
        subprocess.check_call([ODIN, "build", str(ROOT / "examples" / "dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client}"])
        run_all(binary, client)
        print("ALL CANVAS-ZOOM SCENARIOS PASSED")
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


if __name__ == "__main__":
    main()
