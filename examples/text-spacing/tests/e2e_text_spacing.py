#!/usr/bin/env python3
"""Letter spacing and strikethrough (#323) in examples/text-spacing.

From --snap (no window):
  label      "Kerning" draws exactly where the unstyled reference draws it;
             the four letters of WAVE are separate ink runs 8pt apart, and
             "tracking" (-1pt) ends 25pt right of the reference (+32 from
             WAVE, -7 inside the word).
  strike     A bar spans "tracking" between the middle of the x-height and
             the baseline; the reference word has no such row.

Through the driver socket and --control-stdin (a real window):
  selection  Selecting SPACED [5, 11) highlights from its first letter to
             past its last letter's 8pt gap, with no holes between letters.
  hit-test   Clicks on the first letter, in the gap after A and in the gap
             after D put the caret at 5, 8 and 11.
  ime        Composing "xy" at the end of SPACED draws it spaced like the
             run; committing keeps it spaced, and the app's spans follow.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/text-spacing/tests/e2e_text_spacing.py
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
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]


def is_ink(p):
    return p[0] > 140 and p[1] > 140 and p[2] > 140


class Png:
    def __init__(self, path):
        self.w, self.h, self.px = decode_png_rgb(path)

    def at(self, x, y):
        i = (y * self.w + x) * 3
        return tuple(self.px[i:i + 3])

    def ink_box(self, b):
        """Ink bbox (x0, y0, x1, y1) inside element bounds b, past the border."""
        xs, ys = [], []
        for y in range(int(b["y"]) + 3, int(b["y"] + b["height"]) - 2):
            for x in range(int(b["x"]) + 3, int(b["x"] + b["width"]) - 2):
                if is_ink(self.at(x, y)):
                    xs.append(x)
                    ys.append(y)
        return min(xs), min(ys), max(xs) + 1, max(ys) + 1

    def ink_runs(self, x0, x1, y0, y1):
        """Column runs [a, b) of ink between x0 and x1 over rows y0..y1."""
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


def words(runs, gap):
    """Merge column runs separated by less than gap pixels."""
    out = []
    for a, b in runs:
        if out and a - out[-1][1] < gap:
            out[-1] = (out[-1][0], b)
        else:
            out.append((a, b))
    return out


def check_snapshot(binary, tmp, env):
    png, tree = tmp / "snap.png", tmp / "snap.json"
    subprocess.run([str(binary), "--snap", str(png), "--tree", str(tree)], env=env, check=True,
                   stdout=subprocess.DEVNULL)
    els = {e["role"]: e for e in json.loads(tree.read_text())["elements"]}
    shot = Png(png)
    ref_b, lab_b = els["spacing.reference"]["bounds"], els["spacing.label"]["bounds"]
    rx0, ry0, rx1, ry1 = shot.ink_box(ref_b)
    lx0, ly0, lx1, ly1 = shot.ink_box(lab_b)
    ref_runs = shot.ink_runs(int(ref_b["x"]) + 3, int(ref_b["x"] + ref_b["width"]) - 2, ry0, ry1)
    lab_runs = shot.ink_runs(int(lab_b["x"]) + 3, int(lab_b["x"] + lab_b["width"]) - 2, ly0, ly1)
    ref_words = words(ref_runs, 5)
    assert len(ref_words) == 3, ref_words
    # Kerning: unchanged, to the pixel.
    assert lx0 == rx0, (lx0, rx0)
    k_ref = ref_words[0]
    k_lab = [r for r in lab_runs if r[1] <= k_ref[1] + 1]
    assert k_lab and k_lab[-1][1] == k_ref[1], (k_lab, k_ref)
    # WAVE: four separate letters, each gap at least the 8pt spacing.
    wave = [r for r in lab_runs if r[0] > k_ref[1] + 3][:4]
    gaps = [wave[i + 1][0] - wave[i][1] for i in range(3)]
    assert all(g >= 7 for g in gaps), (wave, gaps)
    # The line ends 25pt right: +32 (4 x 8) from WAVE, -7 inside "tracking".
    shift = lx1 - rx1
    assert abs(shift - 25) <= 2, shift
    # Strikethrough: one row spans "tracking" in the lower half of the
    # x-height band (between cap middle and baseline).
    track = (wave[3][1] + 8, lx1)
    # Cap top and baseline from WAVE's ink (capitals, no descenders).
    caps = [y for y in range(ly0, ly1) if any(is_ink(shot.at(x, y)) for x in range(wave[0][0], wave[3][1]))]
    cap_top, base = min(caps), max(caps) + 1
    cap_h = base - cap_top

    def bar_rows(x0, x1, y0, y1):
        rows = []
        for y in range(y0, y1):
            run = best = 0
            for x in range(x0, x1):
                run = run + 1 if is_ink(shot.at(x, y)) else 0
                best = max(best, run)
            if best >= 0.8 * (x1 - x0):
                rows.append(y)
        return rows

    struck = bar_rows(track[0], track[1], ly0, ly1)
    assert struck, "no strikethrough bar across 'tracking'"
    y = struck[0]
    assert cap_top + 0.4 * cap_h <= y <= base - 0.15 * cap_h, (y, cap_top, base)
    ref_track = ref_words[2]
    assert not bar_rows(ref_track[0], ref_track[1], ry0, ry1), "the reference is not struck"
    print(f"PASS label: Kerning unchanged, WAVE gaps {gaps}, line +{shift}px, strike at y={y} (cap {cap_top}..{base})")
    return els, shot.ink_box(els["spacing.field"]["bounds"])


class Window:
    def __init__(self, binary, client, env, tmp):
        self.client, self.tmp, self.shots = client, tmp, 0
        self.sock = tmp / "spacing.sock"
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

    def selection(self):
        return self.call("raw", '{"op":"text-selection"}')

    def field_text(self):
        els = {e["role"]: e for e in self.call("inspect")["elements"]}
        return els["spacing.field"]["text"]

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


def caret_of(sel):
    s = sel.get("selection") or sel
    return s.get("caret")


def check_live(binary, client, env, tmp, els, field_ink):
    fb = els["spacing.field"]["bounds"]
    w = Window(binary, client, env, tmp)
    try:
        w.wait(lambda l: l == "READY")
        for _ in range(100):
            if w.sock.exists():
                break
            time.sleep(0.05)
        # Focused with the caret at the far end: only the selection differs.
        end = len("Edit SPACED and struck words")
        w.call("raw", f'{{"op":"text-select","id":3,"anchor":{end},"caret":{end}}}')
        wait_for(lambda: caret_of(w.selection()) == end, "caret at the end")
        plain = w.shot()
        fx0, fy0, fx1, fy1 = field_ink  # unfocused: no focus ring, no caret
        w.call("raw", '{"op":"text-select","id":3,"anchor":5,"caret":11}')
        wait_for(lambda: caret_of(w.selection()) == 11, "selection 5-11")
        sel = w.shot()
        # Highlight row: just above the cap tops, inside the selection box.
        y = fy0 - 1
        diff = [x for x in range(int(fb["x"]) + 3, fx1) if sel.at(x, y) != plain.at(x, y)]
        assert diff, "no selection highlight"
        sx0, sx1 = min(diff), max(diff) + 1
        holes = [x for x in range(sx0, sx1) if sel.at(x, y) == plain.at(x, y)]
        assert not holes, f"selection has holes at {holes[:5]}"
        letters = plain.ink_runs(sx0, sx1, fy0, fy1)
        assert len(letters) == 6, letters
        assert abs(letters[0][0] - sx0) <= 3, (letters[0], sx0)
        tail = sx1 - letters[-1][1]
        assert 6 <= tail <= 14, f"the selection keeps D's 8pt gap: {tail}"
        print(f"PASS selection {sx0}..{sx1} over six letters, {tail}px past D")

        mid_y = (fy0 + fy1) // 2
        clicks = [
            (letters[0][0] + 1, 5),                           # left half of S
            ((letters[2][1] + letters[3][0]) // 2 + 1, 8),    # the gap after A
            (letters[5][1] + 5, 11),                          # the gap after D
        ]
        for x, want in clicks:
            w.send(f"click {x} {mid_y}")
            got = wait_for(lambda: (c := caret_of(w.selection())) == want and c, f"caret {want} after click at {x}")
            print(f"PASS click x={x} -> caret {got}")

        # IME: compose at the end of SPACED (caret 11, set by the last click).
        w.send("preedit xy")
        pre = w.shot()
        after_d = pre.ink_runs(letters[5][1] + 2, int(fb["x"] + fb["width"]) - 3, fy0 - 2, fy1 + 2)
        assert len(after_d) >= 2, after_d
        xg = after_d[1][0] - after_d[0][1]
        assert xg >= 6, f"the composed x and y are spaced like the run: gap {xg}"
        w.send("text xy")
        wait_for(lambda: w.field_text() == "Edit SPACEDxy and struck words", "commit xy")
        done = w.shot()
        after_d2 = done.ink_runs(letters[5][1] + 2, int(fb["x"] + fb["width"]) - 3, fy0 - 2, fy1 + 2)
        xg2 = after_d2[1][0] - after_d2[0][1]
        assert abs(xg2 - xg) <= 1, f"commit keeps the spacing: {xg} -> {xg2}"
        assert any(l.startswith("COMMIT Edit SPACEDxy") for l in w.lines), w.lines
        print(f"PASS ime: preedit gap {xg}px, committed gap {xg2}px")
    finally:
        w.close()


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-spacing-") as td:
        tmp = Path(td)
        binary, client = tmp / "text-spacing", tmp / "dagda-client"
        for src, out in (("examples/text-spacing", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", src, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        els, field_ink = check_snapshot(binary, tmp, env)
        check_live(binary, client, env, tmp, els, field_ink)
    print("PASS text-spacing")
    return 0


if __name__ == "__main__":
    sys.exit(main())
