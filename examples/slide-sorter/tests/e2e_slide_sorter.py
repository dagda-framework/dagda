#!/usr/bin/env python3
"""Process acceptance for issue #188 (examples/slide-sorter).

The canvas builder reads sdlhost.current_viewport() and fits 16:9 previews in
as many 240-point columns as the window allows, at 1:1 canvas points.

  first   The first frame already sees the starting window size: a 560-point
          window logs LAYOUT 2 and inspect reports two columns of 256x144.
  pointer A click in row 1, column 1 selects that slide (slide 4 of two
          columns; SELECT 4 Local), and the driver's hit-test there agrees.
  resize  resize 1180x600 logs LAYOUT 4; inspect reports four 275-point
          columns; the same window point now hits and selects slide 6; the
          selection frame follows the selected slide. (The wide-first pass
          runs the same steps in the other direction.)
  driver  invoke activate on slide 8 selects it with origin Driver; its
          reported bounds are the four-column ones.
  back    resizing back to 560 restores two columns, and a click lands on
          the slide inspect reports there.

Runs at 1x and at a second start size (wide first, then narrow).

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/slide-sorter/tests/e2e_slide_sorter.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/slide-sorter/tests/e2e_slide_sorter.py
"""

import json
import os
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
TIMEOUT = 5.0
GAP, MIN_TILE = 16.0, 240.0


def columns(width):
    return max(1, min(6, int((width - GAP) / (MIN_TILE + GAP))))


def expected(width, slide):
    cols = columns(width)
    tile = (width - GAP * (cols + 1)) / cols
    i = slide - 1
    return {"x": GAP + (i % cols) * (tile + GAP), "y": GAP + (i // cols) * (tile * 9 / 16 + GAP),
            "width": tile, "height": tile * 9 / 16}


class Window:
    def __init__(self, binary, client, env, tmp, size):
        self.client = client
        self.sock = Path(tmp) / f"ss{size[0]}.sock"
        self.proc = subprocess.Popen(
            [str(binary), "--size", f"{size[0]}x{size[1]}", "--control-stdin", "--socket", str(self.sock)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.buf, self.lines = bytearray(), []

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

    def send(self, cmd):
        start = len(self.lines)
        self.proc.stdin.write((cmd + "\n").encode())
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)

    def call(self, request):
        out = subprocess.run([str(self.client), str(self.sock), *request],
                             capture_output=True, text=True, timeout=TIMEOUT).stdout
        self.drain()
        return json.loads(out)

    def slides(self):
        resp = self.call(["inspect"])
        assert resp.get("ok") is True, resp
        return {e["id"]: e for e in resp["elements"]}

    def layout(self, start):
        return self.wait(lambda l: l.startswith("LAYOUT"), start)

    def events(self, start, prefix="SELECT"):
        self.drain()
        return [l for l in self.lines[start:] if l.startswith(prefix)]

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)


def check_layout(w, width, height):
    els = w.slides()
    for n in range(1, 9):
        assert els[n]["bounds"] == expected(width, n), (width, n, els[n]["bounds"], expected(width, n))
        assert els[n]["canvas_bounds"] == expected(width, n), (n, els[n]["canvas_bounds"])
    return els


def click_select(w, x, y, want):
    start = len(w.lines)
    w.send(f"click {x} {y}")
    w.wait(lambda l: l.startswith("SELECT"), start)
    got = w.events(start)
    assert got == [f"SELECT {want} Local"], got
    hit = w.call(["hit-test", str(x), str(y)])
    assert hit == {"ok": True, "id": want}, hit
    sel = w.slides()[100]["bounds"]
    b = w.slides()[want]["bounds"]
    assert (sel["x"], sel["y"]) == (b["x"] - 4, b["y"] - 4), (sel, b)


def run(binary, client, env, tmp, narrow_first):
    narrow, wide = (560, 720), (1180, 600)
    first, second = (narrow, wide) if narrow_first else (wide, narrow)
    w = Window(binary, client, env, tmp, first)
    passed = []
    try:
        w.wait(lambda l: l == "READY")
        layouts = [l for l in w.lines if l.startswith("LAYOUT")]
        assert layouts == [f"LAYOUT {columns(first[0])} {first[0]}x{first[1]}"], layouts
        check_layout(w, *first)
        passed.append("first")

        # pointer: a point inside row 1, column 1 of the first layout (slide 4
        # in two columns, slide 6 in four).
        origin = 4 if narrow_first else 6
        b = expected(first[0], origin)
        x, y = b["x"] + 20, b["y"] + 20
        click_select(w, x, y, origin)
        passed.append("pointer")

        # resize: the builder re-lays out; the same point hits another slide.
        start = len(w.lines)
        w.send(f"resize {second[0]}x{second[1]}")
        assert w.layout(start) == f"LAYOUT {columns(second[0])} {second[0]}x{second[1]}"
        check_layout(w, *second)
        cols = columns(second[0])
        tile = (second[0] - GAP * (cols + 1)) / cols
        want = int((y - GAP) // (tile * 9 / 16 + GAP)) * cols + int((x - GAP) // (tile + GAP)) + 1
        assert want == (6 if narrow_first else 4), want
        click_select(w, x, y, want)
        passed.append("resize")

        # driver: invoke on slide 8 with the current layout's bounds.
        start = len(w.lines)
        resp = w.call(["invoke", "8", "activate"])
        assert resp.get("ok") is True, resp
        w.wait(lambda l: l.startswith("SELECT"), start)
        assert w.events(start) == ["SELECT 8 Driver"], w.events(start)
        els = w.slides()
        assert els[8]["bounds"] == expected(second[0], 8)
        assert els[100]["bounds"]["x"] == expected(second[0], 8)["x"] - 4
        passed.append("driver")

        # back: resize to the first size again; a click on slide 2's centre.
        start = len(w.lines)
        w.send(f"resize {first[0]}x{first[1]}")
        assert w.layout(start) == f"LAYOUT {columns(first[0])} {first[0]}x{first[1]}"
        check_layout(w, *first)
        b = expected(first[0], 2)
        click_select(w, b["x"] + b["width"] / 2, b["y"] + b["height"] / 2, 2)
        passed.append("back")
    finally:
        w.close()
    return passed


def main():
    env = dict(os.environ)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    driver = env.get("SDL_VIDEODRIVER", "")
    with tempfile.TemporaryDirectory() as tmp:
        binary, client = Path(tmp) / "slide-sorter", Path(tmp) / "client"
        for pkg, out in (("examples/slide-sorter", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        for narrow_first in (True, False):
            label = "narrow-first" if narrow_first else "wide-first"
            passed = run(binary, client, env, tmp, narrow_first)
            print(f"{driver or 'default'} {label}: {len(passed)}/5 passed: {' '.join(passed)}")
            if len(passed) != 5:
                return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
