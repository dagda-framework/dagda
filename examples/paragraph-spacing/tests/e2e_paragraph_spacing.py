#!/usr/bin/env python3
"""Justify, line spacing and paragraph spacing (#323) in examples/paragraph-spacing.

From --snap (no window), on the label's text lines:
  justify    The justified paragraph's wrapped lines end at the same x, at
             the text area's right edge; its last line ends well short.
  spacing    The double-spaced paragraph's line pitch is twice the single
             pitch; 16pt after the title and 10pt before the double-spaced
             paragraph add exactly that much.
  field      The editable field's first (wrapped) line is justified too.

Through the driver socket and --control-stdin (a real window):
  selection  Selecting the widened space after "Edit" highlights the whole
             gap between the two words, with no holes.
  hit-test   Clicks in the gap's left and right quarters put the caret
             before and after the space.
  ime        Composing at the end of "Edit" keeps the first line justified
             to the same right edge; Escape cancels without a commit.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/paragraph-spacing/tests/e2e_paragraph_spacing.py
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
FIELD_TEXT = "Edit this justified paragraph: its spaces widen, and the caret and the selection follow them."
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]


def is_ink(p):
    return p[0] > 140 and p[1] > 140 and p[2] > 140


class Png:
    def __init__(self, path):
        self.w, self.h, self.px = decode_png_rgb(path)

    def at(self, x, y):
        i = (y * self.w + x) * 3
        return tuple(self.px[i:i + 3])

    def lines(self, b):
        """Text lines inside bounds b: (top, bottom, left, right) of each ink band."""
        x0, x1 = int(b["x"]) + 4, int(b["x"] + b["width"]) - 3
        out, cur = [], None
        for y in range(int(b["y"]) + 3, int(b["y"] + b["height"]) - 2):
            xs = [x for x in range(x0, x1) if is_ink(self.at(x, y))]
            if xs:
                if cur is None:
                    cur = [y, y + 1, min(xs), max(xs) + 1]
                else:
                    cur[1], cur[2], cur[3] = y + 1, min(cur[2], min(xs)), max(cur[3], max(xs) + 1)
            elif cur is not None:
                out.append(tuple(cur))
                cur = None
        if cur is not None:
            out.append(tuple(cur))
        return out

    def ink_runs(self, x0, x1, y0, y1):
        runs, start = [], None
        for x in range(x0, x1):
            ink = any(is_ink(self.at(x, y)) for y in range(y0, y1))
            if ink and start is None:
                start = x
            elif not ink and start is not None:
                runs.append((start, x))
                start = None
        if start is not None:
            runs.append((start, x1))
        return runs


def near(a, b, tol):
    return abs(a - b) <= tol


def check_snapshot(binary, tmp, env):
    png, tree = tmp / "snap.png", tmp / "snap.json"
    subprocess.run([str(binary), "--snap", str(png), "--tree", str(tree)], env=env, check=True,
                   stdout=subprocess.DEVNULL)
    els = {e["role"]: e for e in json.loads(tree.read_text())["elements"]}
    shot = Png(png)
    lines = shot.lines(els["para.label"]["bounds"])
    assert len(lines) == 6, lines
    title, p1, p2 = lines[0], lines[1:4], lines[4:6]
    # Justify: the wrapped lines share the right edge, the text area's (16pt
    # padding, less the last glyph's side bearing), and the last does not.
    lb = els["para.label"]["bounds"]
    text_right = lb["x"] + lb["width"] - 16
    assert near(p1[0][3], p1[1][3], 1), p1
    assert text_right - 4 <= p1[0][3] <= text_right, (p1[0], text_right)
    assert p1[2][3] < p1[0][3] - 50, p1
    assert p1[0][3] > p2[0][3], "a justified line reaches past a left-aligned one"
    pitch1 = p1[1][0] - p1[0][0]
    assert near(p1[2][0] - p1[1][0], pitch1, 1), p1
    pitch2 = p2[1][0] - p2[0][0]
    assert near(pitch2, 2 * pitch1, 2), (pitch1, pitch2)
    after_title = p1[0][0] - title[0]
    assert near(after_title, pitch1 + 16, 2), (after_title, pitch1)
    before_p2 = p2[0][0] - p1[2][0]
    assert near(before_p2, 2 * pitch1 + 10, 2), (before_p2, pitch1)
    print(f"PASS label: justified right edge {p1[0][3]}, pitch {pitch1}/{pitch2}, +16 after title, +10 before")
    field = shot.lines(els["para.field"]["bounds"])
    assert len(field) == 2, field
    fb = els["para.field"]["bounds"]
    assert fb["x"] + fb["width"] - 16 - 4 <= field[0][3] <= fb["x"] + fb["width"] - 16, field
    assert field[0][3] - field[1][3] > 30, field
    print(f"PASS field: first line justified to {field[0][3]}")
    return els, field


class Window:
    def __init__(self, binary, client, env, tmp):
        self.client, self.tmp, self.shots = client, tmp, 0
        self.sock = tmp / "para.sock"
        self.proc = subprocess.Popen([str(binary), "--control-stdin", "--socket", str(self.sock)],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.buf, self.lines = bytearray(), []

    def _pump(self, wait):
        ready, _, _ = select.select([self.proc.stdout.fileno()], [], [], max(0.0, wait))
        if ready:
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                raise EOFError(self.proc.stderr.read().decode(errors="replace"))
            self.buf.extend(chunk)
            while (nl := self.buf.find(b"\n")) >= 0:
                self.lines.append(self.buf[:nl].decode())
                del self.buf[:nl + 1]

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
            assert line.startswith("CONTROL_OK"), line

    def call(self, *args):
        out = subprocess.run([str(self.client), str(self.sock), *args], capture_output=True, text=True,
                             timeout=TIMEOUT).stdout
        resp = json.loads(out)
        assert resp.get("ok") is True, resp
        return resp

    def caret(self):
        sel = self.call("raw", '{"op":"text-selection"}')
        return (sel.get("selection") or sel).get("caret")

    def field_text(self):
        els = {e["role"]: e for e in self.call("inspect")["elements"]}
        return els["para.field"]["text"]

    def shot(self):
        self.call("inspect")  # a driver round trip: earlier input is handled
        self.shots += 1
        path = self.tmp / f"live{self.shots}.png"
        self.send(f"screenshot {path}")
        return Png(path)

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)


def wait_for(pred, what):
    deadline = time.monotonic() + TIMEOUT
    while True:
        got = pred()
        if got:
            return got
        assert time.monotonic() < deadline, what
        time.sleep(0.02)


def check_live(binary, client, env, tmp, els, field):
    fb = els["para.field"]["bounds"]
    top, bottom, _, right = field[0]
    w = Window(binary, client, env, tmp)
    try:
        w.wait(lambda l: l == "READY")
        for _ in range(100):
            if w.sock.exists():
                break
            time.sleep(0.05)
        end = len(FIELD_TEXT)
        w.call("raw", f'{{"op":"text-select","id":2,"anchor":{end},"caret":{end}}}')
        wait_for(lambda: w.caret() == end, "caret at the end")
        plain = w.shot()
        words = plain.ink_runs(int(fb["x"]) + 4, right, top, bottom)
        # "Edit" may draw as several runs; the gap after it is the first wide one.
        gaps = [(words[i][1], words[i + 1][0]) for i in range(len(words) - 1) if words[i + 1][0] - words[i][1] >= 8]
        edit_end, this_start = gaps[0]
        w.call("raw", '{"op":"text-select","id":2,"anchor":4,"caret":5}')
        wait_for(lambda: w.caret() == 5, "selection 4-5")
        sel = w.shot()
        y = top - 1
        diff = [x for x in range(int(fb["x"]) + 3, right) if sel.at(x, y) != plain.at(x, y)]
        assert diff, "no selection highlight"
        sx0, sx1 = min(diff), max(diff) + 1
        assert not [x for x in range(sx0, sx1) if sel.at(x, y) == plain.at(x, y)], "the highlight has holes"
        assert near(sx0, edit_end, 3) and near(sx1, this_start, 3), ((sx0, sx1), (edit_end, this_start))
        print(f"PASS selection covers the widened space {sx0}..{sx1} ({sx1 - sx0}px)")

        mid_y = (top + bottom) // 2
        for x, want in ((sx0 + (sx1 - sx0) // 4, 4), (sx1 - (sx1 - sx0) // 4, 5)):
            w.send(f"click {x} {mid_y}")
            wait_for(lambda: w.caret() == want, f"caret {want} after a click at {x}")
            print(f"PASS click x={x} -> caret {want}")

        # Compose at the end of "Edit" (caret 4): the line stays justified.
        w.send(f"click {sx0 + 1} {mid_y}")
        wait_for(lambda: w.caret() == 4, "caret 4")
        w.send("preedit xy")
        pre = w.shot()
        pre_lines = pre.lines(fb)
        assert near(pre_lines[0][3], right, 1), (pre_lines[0], right)
        w.send("key escape")
        assert w.field_text() == FIELD_TEXT
        assert not any(l.startswith("COMMIT") for l in w.lines), w.lines
        print(f"PASS ime: composing keeps the right edge at {pre_lines[0][3]}; Escape cancels")
    finally:
        w.close()


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-para-") as td:
        tmp = Path(td)
        binary, client = tmp / "paragraph-spacing", tmp / "dagda-client"
        for src, out in (("examples/paragraph-spacing", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", src, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        els, field = check_snapshot(binary, tmp, env)
        check_live(binary, client, env, tmp, els, field)
    print("PASS paragraph-spacing")
    return 0


if __name__ == "__main__":
    sys.exit(main())
