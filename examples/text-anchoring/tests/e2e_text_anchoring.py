#!/usr/bin/env python3
"""Vertical anchoring of rich text (#323) in examples/text-anchoring.

From --snap (no window):
  labels   The Top, Middle and Bottom labels draw the same text, shifted:
           Top sits on the top padding, Bottom on the bottom padding (the
           same gap, mirrored), Middle halfway between.
  fields   The same for the Top, Middle and Bottom editable fields
           (Field_Style.valign).
  driver   inspect reports each field's "field_style":{"valign":...} and
           each label's "style":{"valign":...}.

Through the driver socket and --control-stdin (a real window), on the
bottom-anchored field:
  click      Clicks at the drawn text's left and right edges put the caret
             at 0 and at the end.
  selection  Selecting all of it highlights the rows the text is drawn on.
  ime        A preedit on the last line keeps the text on the bottom padding.
  growth     A new line grows the field's text upward: the new last line
             sits where the old one was and the first line moves up.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/text-anchoring/tests/e2e_text_anchoring.py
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
FIELD_TEXT = "Edit me"
ANCHORS = ("top", "middle", "bottom")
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


class Window:
    def __init__(self, binary, client, env, tmp):
        self.client, self.tmp, self.shots = client, tmp, 0
        self.sock = tmp / "anchor.sock"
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

    def text(self, role):
        els = {e["role"]: e for e in self.call("inspect")["elements"]}
        return els[role]["text"]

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


def ink_rows(shot, b):
    lines = shot.lines(b)
    assert lines, b
    return lines[0][0], lines[-1][1], [(l[0], l[1]) for l in lines]


def check_group(shot, els, kind):
    rows = {}
    for a in ANCHORS:
        b = els[f"anchor.{kind}.{a}"]["bounds"]
        top, bottom, lines = ink_rows(shot, b)
        rows[a] = (b, top, bottom, lines)
    bt, tt, _, tl = rows["top"]
    bb, _, bot, bl = rows["bottom"]
    bm, mt, mb, ml = rows["middle"]
    # The same text, shifted as a block.
    shift = bl[0][0] - tl[0][0]
    assert [(t + shift, e + shift) for t, e in tl] == bl, (tl, bl)
    assert shift > 40, shift
    gap_top = tt - bt["y"]
    gap_bottom = bb["y"] + bb["height"] - bot
    # The line box (1.35 em) has more room below the ink than above it, so
    # the ink gaps differ by that leading; the block itself mirrors.
    assert gap_top < 25 and gap_bottom < 25, (gap_top, gap_bottom)
    mid_shift = ml[0][0] - tl[0][0]
    if kind == "field":
        # A field centres its block between the paddings.
        assert abs(mid_shift - shift / 2) <= 1, (mid_shift, shift)
    else:
        # A label's .Middle (unchanged by #323) centres its glyph block in
        # the box.
        centre = bm["y"] + bm["height"] / 2
        assert abs((mt + mb) / 2 - centre) <= 4, (mt, mb, centre)
    print(f"PASS {kind}s: top gap {gap_top:.0f}, bottom gap {gap_bottom:.0f}, middle {mid_shift}/{shift}")
    return rows


def check_snapshot(binary, tmp, env):
    png, tree = tmp / "snap.png", tmp / "snap.json"
    subprocess.run([str(binary), "--snap", str(png), "--tree", str(tree)], env=env, check=True,
                   stdout=subprocess.DEVNULL)
    els = {e["role"]: e for e in json.loads(tree.read_text())["elements"]}
    shot = Png(png)
    check_group(shot, els, "label")
    rows = check_group(shot, els, "field")
    return els, rows


def check_driver(w):
    els = {e["role"]: e for e in w.call("inspect")["elements"]}
    for a in ANCHORS:
        assert els[f"anchor.field.{a}"]["field_style"]["valign"] == a, els[f"anchor.field.{a}"]
        assert els[f"anchor.label.{a}"]["style"]["valign"] == a, els[f"anchor.label.{a}"]
    print("PASS inspect reports field_style.valign and style.valign")


def check_live(binary, client, env, tmp, els, rows):
    b, top, bottom, _ = rows["bottom"]
    w = Window(binary, client, env, tmp)
    try:
        w.wait(lambda l: l == "READY")
        for _ in range(100):
            if w.sock.exists():
                break
            time.sleep(0.05)
        check_driver(w)
        field_id = els["anchor.field.bottom"]["id"]
        x0 = int(b["x"]) + 4
        x1 = int(b["x"] + b["width"]) - 3
        plain = w.shot()
        ink = [x for x in range(x0, x1) if any(is_ink(plain.at(x, y)) for y in range(top, bottom))]
        left, right = min(ink), max(ink) + 1
        mid_y = (top + bottom) // 2
        for x, want in ((left + 1, 0), (right + 6, len(FIELD_TEXT))):
            w.send(f"click {x} {mid_y}")
            wait_for(lambda: w.caret() == want, f"caret {want} after a click at {x}")
            print(f"PASS click x={x} y={mid_y} -> caret {want}")

        end = len(FIELD_TEXT)
        w.call("raw", f'{{"op":"text-select","id":{field_id},"anchor":{end},"caret":{end}}}')
        wait_for(lambda: w.caret() == end, "caret at the end")
        base = w.shot()
        w.call("raw", f'{{"op":"text-select","id":{field_id},"anchor":0,"caret":{end}}}')
        wait_for(lambda: w.caret() == end and w.call("raw", '{"op":"text-selection"}') is not None, "select all")
        sel = w.shot()
        x = left - 1
        hl = [y for y in range(int(b["y"]) + 3, int(b["y"] + b["height"]) - 3) if sel.at(x, y) != base.at(x, y)]
        assert hl, "no selection highlight"
        assert min(hl) <= top and max(hl) + 1 >= bottom and max(hl) < bottom + 12, (min(hl), max(hl), top, bottom)
        print(f"PASS selection rows {min(hl)}..{max(hl) + 1} cover the text rows {top}..{bottom}")

        w.call("raw", f'{{"op":"text-select","id":{field_id},"anchor":{end},"caret":{end}}}')
        wait_for(lambda: w.caret() == end, "caret at the end")
        w.send("preedit xy")
        pre = w.shot()
        # The committed text has not moved, and the preedit (with its
        # underline and the caret) is drawn after it on the same line.
        moved = [(x, y) for x in range(left, right - 3) for y in range(top - 2, bottom + 2) if pre.at(x, y) != base.at(x, y)]
        assert not moved, moved[:5]
        pre_ink = [y for x in range(right + 4, x1) for y in range(top - 2, bottom + 6) if is_ink(pre.at(x, y))]
        assert pre_ink, "no preedit after the text"
        above = [y for x in range(x0, x1) for y in range(int(b["y"]) + 3, top - 10) if is_ink(pre.at(x, y))]
        assert not above, "the composition did not move the text block"
        w.send("key escape")
        print("PASS ime: the preedit stays on the bottom line")

        w.call("raw", f'{{"op":"text-select","id":{field_id},"anchor":{end},"caret":{end}}}')
        wait_for(lambda: w.caret() == end, "caret at the end")
        w.send("key enter", "text more")
        wait_for(lambda: w.caret() == end + 5, "caret after the new line")
        assert w.text("anchor.field.bottom") == FIELD_TEXT + "\nmore"
        shot = w.shot()
        grown = shot.lines(b)
        assert len(grown) == 2, grown
        # The new last line's glyphs (left of the caret) end where the old
        # line's did.
        caret_x = max(x for x in range(x0, x1) if is_ink(shot.at(x, grown[1][1] - 1)))
        glyph_rows = [y for y in range(grown[1][0], grown[1][1])
                      if any(is_ink(shot.at(x, y)) for x in range(x0, caret_x - 2))]
        assert abs(max(glyph_rows) + 1 - bottom) <= 1, (glyph_rows, bottom)
        assert grown[0][0] < top - 15, (grown, top)
        print(f"PASS growth: the new line ends at {max(glyph_rows) + 1} (was {bottom}); the first moved up to {grown[0][0]}")
    finally:
        w.close()


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-anchor-") as td:
        tmp = Path(td)
        binary, client = tmp / "text-anchoring", tmp / "dagda-client"
        for src, out in (("examples/text-anchoring", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", src, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        els, rows = check_snapshot(binary, tmp, env)
        check_live(binary, client, env, tmp, els, rows)
    print("PASS text-anchoring")
    return 0


if __name__ == "__main__":
    sys.exit(main())
