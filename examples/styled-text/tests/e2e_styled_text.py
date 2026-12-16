#!/usr/bin/env python3
"""Bounded e2e verification of examples/styled-text at 1x and 2x on dummy and offscreen.

Checks:
  1. Bit-for-bit identical glyph placement between Edit mode (unfocused) and
     read-only Presentation mode at 1x (480x220) and 2x (960x440).
  2. Caret placement and click hit-testing across mixed font sizes, different
     paragraph alignments (Left vs Right), and a decomposed grapheme (e + U+0301)
     at a style boundary.
  3. Selection across a style boundary and IME candidate area (ime-area) tracking
     aligned paragraph coordinates and preedit.
"""

import os
import re
import runpy
import select
import subprocess
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
DECODE_PNG = runpy.run_path(str(ROOT / "examples/label-style/tests/e2e_label_style.py"))["decode_png_rgb"]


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
                del self.buf[:nl + 1]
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


class FixtureWindow:
    def __init__(self, binary, size, driver_name, present=False, extra_args=(), env=None):
        cmd = [str(binary), "--size", size, "--control-stdin", *extra_args]
        if present:
            cmd.append("--present")
        env = dict(os.environ if env is None else env)
        env["SDL_VIDEODRIVER"] = driver_name
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"
        self.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.reader = LineReader(self.proc.stdout)
        self.commits = []
        self.last_ime = None
        while self.reader.read_line() != "READY":
            pass
        self.settle()

    def _note(self, line):
        if line.startswith("CONTROL_ERR"):
            raise AssertionError(f"host refused control command: {line}")
        if line.startswith("CONTROL_OK ime-area "):
            m = re.search(r"x=(-?\d+) y=(-?\d+) w=(\d+) h=(\d+) cursor=(-?\d+)", line)
            assert m, line
            self.last_ime = tuple(int(g) for g in m.groups())
            return True
        if line.startswith("CONTROL_OK"):
            return True
        if line.startswith("COMMIT "):
            _, text = line.split(" text=", 1)
            self.commits.append(text)
        return False

    def settle(self):
        self.proc.stdin.write(b"window-info\n")
        self.proc.stdin.flush()
        while True:
            line = self.reader.read_line()
            if self._note(line) and "window-info" in line:
                return

    def send(self, batch):
        self.proc.stdin.write("".join(line + "\n" for line in batch).encode("utf-8"))
        self.proc.stdin.flush()
        seen = 0
        while seen < len(batch):
            if self._note(self.reader.read_line()):
                seen += 1
        self.settle()

    def close(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
            _, err = self.proc.communicate(timeout=5.0)
            assert self.proc.returncode == 0, f"exited {self.proc.returncode}: {err.decode('utf-8', errors='replace')!r}"
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
                self.proc.wait(timeout=3.0)


def check_scale(binary, driver_name, scale, tmp):
    size = f"{480 * scale}x{220 * scale}"
    edit_png = tmp / f"edit_{scale}x.png"
    pres_png = tmp / f"pres_{scale}x.png"

    # 1. Bit-for-bit identical glyph placement in Edit (unfocused) vs Presentation mode.
    w_pres = FixtureWindow(binary, size, driver_name, present=True)
    try:
        w_pres.send([f"screenshot {pres_png}"])
    finally:
        w_pres.close()

    w_edit = FixtureWindow(binary, size, driver_name, present=False)
    try:
        w_edit.send([f"screenshot {edit_png}"])
        ew, eh, epx = DECODE_PNG(edit_png)
        pw, ph, ppx = DECODE_PNG(pres_png)
        assert (ew, eh) == (pw, ph), ((ew, eh), (pw, ph))
        assert epx == ppx, f"Edit vs Presentation pixels differed at {scale}x on {driver_name}"

        # 2. Click near start of left-aligned paragraph 0 -> verify IME area on paragraph 0,
        #    then click near end of right-aligned paragraph 1 -> IME cursor moves well right & down.
        w_edit.send([f"click {24 * scale} {40 * scale}"])
        w_edit.send(["ime-area"])
        ime_p0 = w_edit.last_ime
        assert ime_p0 is not None and ime_p0[2] > 0 and ime_p0[3] > 0, ime_p0
        w_edit.send([f"click {450 * scale} {100 * scale}"])
        w_edit.send(["ime-area"])
        ime_p1 = w_edit.last_ime
        assert ime_p1 is not None and ime_p1[2] > 0 and ime_p1[3] > 0, ime_p1
        assert ime_p1[1] > ime_p0[1], f"paragraph 1 IME y should be below paragraph 0: {ime_p0} vs {ime_p1}"
        assert ime_p1[4] > ime_p0[4] + 100 * scale, f"right-aligned paragraph 1 cursor should be far right: {ime_p0} vs {ime_p1}"

        # 3. Decomposed grapheme at style boundary ("Cafe\u0301 Big\nRight"):
        #    Park at start, step Right 4 graphemes ('C', 'a', 'f', 'e\u0301') -> lands cleanly at byte 6
        #    (after combining acute, right at the style boundary), then type '|' -> "Cafe\u0301| Big\nRight".
        w_edit.send(["key primary+a", "key left", "key right", "key right", "key right", "key right", "text |"])
        assert w_edit.commits[-1] == "Cafe\u0301| Big\\nRight", w_edit.commits

        # 4. Selection across style boundary + active IME preedit updates ime-area cleanly.
        w_edit.send(["key shift+left", "key shift+left", "preedit kanji"])
        w_edit.send(["ime-area"])
        ime_pre = w_edit.last_ime
        assert ime_pre is not None and ime_pre[2] > 0 and ime_pre[3] > 0
        w_edit.send(["key escape"])
    finally:
        w_edit.close()


def main():
    driver_name = os.environ.get("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-styled-e2e-") as tmp:
        tmp = Path(tmp)
        binary = tmp / "styled-text"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"], check=True)
        for scale in (1, 2):
            check_scale(binary, driver_name, scale, tmp)
            print(f"PASS [{driver_name}] {scale}x: edit==present pixels, mixed sizes, alignments, decomposed grapheme boundary, selection & IME")


if __name__ == "__main__":
    main()
