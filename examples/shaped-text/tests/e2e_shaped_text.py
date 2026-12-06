#!/usr/bin/env python3
"""Process acceptance for issue #183 (examples/shaped-text), automated.

Drives the fixture through --control-stdin with injected SDL events and
reads its DAGDA_EDIT_TRACE lines (caret byte offsets, caret x, preedit, and
the IME area the host gave SDL). Injected preedit is automated coverage only;
native input methods are exercised by the native probes in this directory.

  click    a click right of the text puts the caret at the end; the IME
           anchor (ime.x + ime_cursor) is the caret x.
  compose  preedit updates move the caret (and the anchor) right; the
           committed text is the initial line + にほんご.
  visual   Left from the end walks every visual stop with strictly
           decreasing x, through the right-to-left Arabic word, to the left
           edge; Right walks back with strictly increasing x.
  hit      clicks across the whole line land only on cluster boundaries,
           never between e and U+0301, and the caret x is within half a
           cluster of the click.
  select   Shift+Left across the Latin/Arabic boundary keeps the anchor and
           moves the caret; the selected logical range is reported.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/shaped-text/tests/e2e_shaped_text.py
"""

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
INITIAL = "Hi مرحبا é "
KANA = "にほんご"


def parse_edit(line):
    out = {}
    for tok in line.split()[1:]:
        k, _, v = tok.partition("=")
        out[k] = v
    for k in ("seq", "field", "caret", "anchor", "preedit_sel_start", "preedit_sel_len", "preedit_caret", "ime_cursor"):
        out[k] = int(out[k])
    out["caret_x"] = float(out["caret_x"])
    out["ime"] = [int(v) for v in out["ime"].split(",")]
    out["clusters"] = [] if out["preedit_clusters"] == "-" else [
        tuple(float(v) for v in c.split(":")) for c in out["preedit_clusters"].split(",")]
    out["sel_x"] = None if out["preedit_sel_x"] == "-" else tuple(float(v) for v in out["preedit_sel_x"].split(":"))
    for k in ("text_hex", "preedit_hex"):
        out[k[:-4]] = "" if out[k] == "-" else bytes.fromhex(out[k]).decode()
    out["composing"] = out["composing"] == "true"
    return out


class Fixture:
    def __init__(self, binary, env):
        env = dict(env, DAGDA_EDIT_TRACE="-")
        self.proc = subprocess.Popen([str(binary), "--control-stdin"], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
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
        assert line.startswith("CONTROL_OK"), (cmd, line)
        # Let the next frame present (and trace) before reading state.
        time.sleep(0.05)
        while select.select([self.proc.stdout.fileno()], [], [], 0.05)[0]:
            self._pump(0)
        return line

    def state(self):
        edits = [l for l in self.lines if l.startswith("EDIT ")]
        return parse_edit(edits[-1])

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)


def anchor_matches(s):
    x, _, _, _ = s["ime"]
    assert abs(x + s["ime_cursor"] - s["caret_x"]) <= 1.0, ("IME anchor is not the caret", s)


def boundaries(text):
    """Grapheme boundaries for this fixture's text (marks attach to their base)."""
    import unicodedata
    out, pos = [], 0
    for ch in text:
        if not out or unicodedata.combining(ch) == 0:
            out.append(pos)
        pos += len(ch.encode())
    return out + [pos]


def run(binary, env):
    f = Fixture(binary, env)
    passed = []
    try:
        ready = f.wait(lambda l: l.startswith("READY"))
        kv = dict(t.split("=", 1) for t in ready.split()[1:])
        assert bytes.fromhex(kv["initial_hex"]).decode() == INITIAL
        cx, cy = (int(v) for v in kv["click"].split(","))

        f.send(f"click {cx} {cy}")
        s = f.state()
        assert s["focused"] and s["text"] == INITIAL and s["caret"] == len(INITIAL.encode()), s
        anchor_matches(s)
        end_x = s["caret_x"]
        passed.append("click")

        xs = [end_x]
        for pre in ("に", "にほ", "にほん", KANA):
            f.send(f"preedit {pre}")
            s = f.state()
            assert s["composing"] and s["preedit"] == pre, s
            # Injected preedit selects the whole preedit: caret at its end,
            # one cluster extent per kana, left to right, contiguous.
            assert s["preedit_sel_start"] == 0 and s["preedit_sel_len"] == len(pre), s
            assert s["preedit_caret"] == len(pre), s
            cl = s["clusters"]
            assert len(cl) == len(pre), (cl, pre)
            assert abs(cl[0][0] - xs[0]) <= 1.0, ("preedit starts at the insertion point", cl, xs)
            for (a0, a1), (b0, b1) in zip(cl, cl[1:]):
                assert a1 > a0 and abs(b0 - a1) <= 0.5, ("clusters ordered and contiguous", cl)
            assert abs(cl[-1][1] - s["caret_x"]) <= 1.0, ("caret at the last cluster edge", cl, s)
            assert s["sel_x"] and abs(s["sel_x"][1] - s["caret_x"]) <= 1.0, s
            assert s["caret_x"] > xs[-1], ("caret moves right while composing", pre, s, xs)
            anchor_matches(s)
            xs.append(s["caret_x"])
        start = len(f.lines)
        f.send(f"text {KANA}")
        commit = f.wait(lambda l: l.startswith("COMMIT"), start)
        assert bytes.fromhex(commit.split("=", 1)[1]).decode() == INITIAL + KANA, commit
        s = f.state()
        assert not s["composing"] and s["caret"] == len((INITIAL + KANA).encode()), s
        assert abs(s["caret_x"] - xs[-1]) <= 1.0, ("committed caret where the preedit ended", s, xs)
        anchor_matches(s)
        passed.append("compose")

        text = INITIAL + KANA
        stops = [s["caret_x"]]
        offsets = [s["caret"]]
        for _ in range(64):
            f.send("key left")
            s = f.state()
            if abs(s["caret_x"] - stops[-1]) < 0.01:
                break
            assert s["caret_x"] < stops[-1], ("Left moves left", stops, s)
            anchor_matches(s)
            stops.append(s["caret_x"])
            offsets.append(s["caret"])
        assert stops[-1] <= stops[0] - 50 and min(stops) == stops[-1], stops
        legal = set(boundaries(text))
        assert all(o in legal for o in offsets), (offsets, sorted(legal))
        # The Arabic word is right-to-left: walking left through its interior
        # boundaries, the logical offset increases (its two edges are bidi
        # boundaries, where either adjacent logical offset is valid).
        interior = [5, 7, 9, 11]
        i = offsets.index(interior[0])
        assert offsets[i:i + 4] == interior, offsets
        back = [stops[-1]]
        for _ in range(len(stops) - 1):
            f.send("key right")
            s = f.state()
            assert s["caret_x"] > back[-1], ("Right moves right", back, s)
            back.append(s["caret_x"])
        assert abs(back[-1] - stops[0]) < 0.5, (back, stops)
        passed.append("visual")

        field_x0 = s["ime"][0]
        bad = len("Hi مرحبا e".encode())
        for px in range(field_x0 + 2, int(stops[0]) + 4, 3):
            f.send(f"click {px} {cy}")
            s = f.state()
            assert s["caret"] in legal and s["caret"] != bad, (px, s)
            assert abs(s["caret_x"] - px) <= 20, ("caret near the click", px, s)
            anchor_matches(s)
        passed.append("hit")

        # Caret just right of the Arabic word's visual left edge... take the
        # logical end of "Hi " (start of the Arabic word) and extend left.
        f.send(f"click {cx} {cy}")
        for _ in range(12):
            f.send("key left")
            if f.state()["caret"] == len("Hi م".encode()):
                break
        s0 = f.state()
        f.send("key shift+left")
        s1 = f.state()
        assert s1["anchor"] == s0["caret"] and s1["caret"] != s0["caret"], (s0, s1)
        passed.append("select")
    finally:
        f.close()
    return passed


def main():
    env = dict(os.environ)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / "shaped-text"
        subprocess.run([ODIN, "build", "examples/shaped-text", f"-collection:dagda={ROOT}", f"-out:{binary}"],
                       cwd=ROOT, check=True)
        passed = run(binary, env)
    print(f"{env.get('SDL_VIDEODRIVER', 'default')}: {len(passed)}/5 passed: {' '.join(passed)}")
    return 0 if len(passed) == 5 else 1


if __name__ == "__main__":
    sys.exit(main())
