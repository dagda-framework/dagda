#!/usr/bin/env python3
"""Process acceptance for issue #102 (examples/styled-edit).

Drives the real host through --control-stdin and reads the app's model back
through dagda-client inspect. "doc.model" renders the app-owned model:
[alignment] per paragraph, *bold*, _italic_, " | " between paragraphs.
"doc.status" shows the observed selection ("sel <anchor>-<caret>", plus " ime"
while composing). "fmt.bold" carries the Off/On/Mixed toggle state.

  mixed        Select "grew 20%" backward (anchor 14, caret 6): Bold is mixed.
  bold-once    One Bold click from the focus-keeping toolbar: one transaction,
               spans cover "grew 20%", selection 14-6 kept, no text commit,
               and the #101 layout paints more glyph ink.
  undo-redo    Undo restores the original spans, redo reapplies, undo again;
               the selection survives because the text does not change, and
               the field's pixels match the pre-Bold screenshot exactly.
  boundary     Typing after the bold run inherits bold; typing before it
               inherits the plain text; undo restores both.
  cross-run    Replacing "w 20" (plain and bold) takes the first character's
               style; undo restores.
  paragraphs   Center (the painted text moves right), then Return splits (the new paragraph copies Center),
               Backspace joins, undo and redo move spans and alignment together.
  ime-style    Compose 日本 at the plain/bold boundary, rebuild with a
               style-only change mid-composition (composition survives),
               accept once: one IME_Commit proposal, one commit before the
               composition ends, inherited plain style, caret at 17.

Every case runs at 1x and 2x.
  ime-cancel   A second composition cancelled with Escape ends without any
               proposal or commit and leaves text and caret unchanged.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/styled-edit/tests/e2e_styled_edit.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/styled-edit/tests/e2e_styled_edit.py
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
ITALIC_SALES = 12
ORIGINAL = "[L] Sales grew *20%*"
CASES = 12
FIELD = (40, 40, 680, 240)  # canvas x0, y0, x1, y1 of the editable field
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]


class Window:
    def __init__(self, binary, client, env, tmp, scale):
        self.client, self.tmp, self.scale, self.shots = client, Path(tmp), scale, 0
        self.sock = Path(tmp) / f"styled{scale}.sock"
        self.proc = subprocess.Popen(
            [str(binary), "--size", f"{720 * scale}x{460 * scale}", "--control-stdin", "--socket", str(self.sock)],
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

    def click(self, x, y):
        self.send(f"click {x * self.scale} {y * self.scale}")

    def field_pixels(self):
        """Screenshot the field: (glyph ink count, leftmost ink x in canvas
        units, raw RGB rows). Ink is near-white text, which the grey
        selection fill and the dark field never reach."""
        self.state()
        self.shots += 1
        path = self.tmp / f"shot{self.scale}-{self.shots}.png"
        self.send(f"screenshot {path}")
        width, _, px = decode_png_rgb(path)
        x0, y0, x1, y1 = (v * self.scale for v in FIELD)
        ink, left, rows = 0, None, []
        for y in range(y0, y1):
            row = px[(y * width + x0) * 3:(y * width + x1) * 3]
            rows.append(bytes(row))
            for i in range(0, len(row), 3):
                if row[i] + row[i + 1] + row[i + 2] > 650:
                    ink += 1
                    x = x0 + i // 3
                    left = x if left is None else min(left, x)
        return ink, None if left is None else left / self.scale, rows

    def client_call(self, *args):
        out = subprocess.run([str(self.client), str(self.sock), *args],
                             capture_output=True, text=True, timeout=TIMEOUT).stdout
        resp = json.loads(out)
        assert resp.get("ok") is True, resp
        return resp

    def state(self):
        """Driver round trip (a barrier for injected input): model, status, Bold toggle.
        Lines the app printed before that rebuild are already in the pipe."""
        els = {e["role"]: e for e in self.client_call("inspect")["elements"]}
        while select.select([self.proc.stdout.fileno()], [], [], 0)[0]:
            self._pump(0)
        return els["doc.model"]["text"], els["doc.status"]["text"], els["fmt.bold"].get("toggle")

    def events(self, start, *prefixes):
        return [l for l in self.lines[start:] if l.startswith(prefixes)]

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)


def expect(w, model=None, status=None, bold=None):
    """Poll inspect until the state matches, bounded by TIMEOUT. Injected
    pointer input can take one more loop turn than a driver round trip;
    exact transaction counts are asserted separately from stdout."""
    deadline = time.monotonic() + TIMEOUT
    while True:
        got = w.state()
        bad = [f"{what}: expected {want!r}, got {have!r}"
               for want, have, what in ((model, got[0], "model"), (status, got[1], "status"), (bold, got[2], "bold"))
               if want is not None and have != want]
        if not bad:
            return got
        assert time.monotonic() < deadline, "; ".join(bad)
        time.sleep(0.02)


def caret_to(w, offset):
    w.send("key home", *["key right"] * offset)


def run(binary, client, env, tmp, scale):
    w = Window(binary, client, env, tmp, scale)
    passed = []
    try:
        w.wait(lambda l: l == "READY")
        expect(w, ORIGINAL, "sel none", "off")

        # mixed: click past the end of the first line, then select backward.
        w.click(670, 60)
        expect(w, ORIGINAL, "sel 14-14", "on")  # collapsed after bold: typing would be bold
        w.send(*["key shift+left"] * 8)
        expect(w, ORIGINAL, "sel 14-6", "mixed")
        plain_ink, plain_left, plain_rows = w.field_pixels()
        assert plain_ink > 0
        passed.append("mixed")

        # bold-once: one toolbar click, one transaction, selection kept.
        start = len(w.lines)
        w.click(100, 418)
        expect(w, "[L] Sales *grew 20%*", "sel 14-6", "on")
        assert w.events(start, "BOLD", "COMMIT", "PROPOSE") == ["BOLD 14 6 [L] Sales *grew 20%*"], w.lines[start:]
        bold_ink, _, _ = w.field_pixels()
        assert bold_ink > plain_ink * 1.05, ("bold adds ink", plain_ink, bold_ink)
        passed.append("bold-once")

        # undo-redo: style-only history keeps the directional selection.
        start = len(w.lines)
        w.send("key ctrl+z")
        expect(w, ORIGINAL, "sel 14-6", "mixed")
        w.send("key ctrl+shift+z")
        expect(w, "[L] Sales *grew 20%*", "sel 14-6", "on")
        w.send("key ctrl+z")
        expect(w, ORIGINAL, "sel 14-6", "mixed")
        _, _, undo_rows = w.field_pixels()
        assert undo_rows == plain_rows, "undo restores the field's pixels exactly"
        assert w.events(start, "UNDO", "REDO", "COMMIT") == [
            f"UNDO {ORIGINAL}", "REDO [L] Sales *grew 20%*", f"UNDO {ORIGINAL}"], w.lines[start:]
        passed.append("undo-redo")

        # boundary: after the bold run, then before it.
        w.send("key right")  # collapse to the selection's right edge (14)
        expect(w, ORIGINAL, "sel 14-14", "on")
        w.send("text !")
        expect(w, "[L] Sales grew *20%!*", "sel 15-15")
        caret_to(w, 11)
        expect(w, None, "sel 11-11", "off")
        w.send("text +")
        expect(w, "[L] Sales grew +*20%!*", "sel 12-12")
        w.send("key ctrl+z", "key ctrl+z")
        expect(w, ORIGINAL)
        passed.append("boundary")

        # cross-run: replace "w 20" (bytes 9-13).
        caret_to(w, 9)
        w.send(*["key shift+right"] * 4)
        expect(w, ORIGINAL, "sel 9-13", "mixed")
        start = len(w.lines)
        w.send("text X")
        expect(w, "[L] Sales greX*%*", "sel 10-10")
        assert w.events(start, "PROPOSE") == ["PROPOSE Typing 9 13 X"], w.lines[start:]
        w.send("key ctrl+z")
        expect(w, ORIGINAL)
        passed.append("cross-run")

        # paragraphs: Center, split, join, undo/redo.
        caret_to(w, 11)
        w.click(240, 418)
        expect(w, "[C] Sales grew *20%*", "sel 11-11")
        _, center_left, _ = w.field_pixels()
        assert center_left > plain_left + 100, ("centered", plain_left, center_left)
        start = len(w.lines)
        w.send("key enter")
        expect(w, "[C] Sales grew  | [C] *20%*", "sel 12-12", "on")
        w.send("key backspace")
        expect(w, "[C] Sales grew *20%*", "sel 11-11")
        assert [l.split()[1] for l in w.events(start, "PROPOSE")] == ["Return", "Backspace"], w.lines[start:]
        w.send("key ctrl+z")
        expect(w, "[C] Sales grew  | [C] *20%*")
        w.send("key ctrl+shift+z")
        expect(w, "[C] Sales grew *20%*")
        w.send("key ctrl+z", "key ctrl+z", "key ctrl+z")
        expect(w, ORIGINAL)
        passed.append("paragraphs")

        # ime-style: compose at the boundary, style-only rebuild, accept once.
        caret_to(w, 11)
        expect(w, ORIGINAL, "sel 11-11", "off")
        start = len(w.lines)
        w.send("preedit 日本")
        expect(w, ORIGINAL, "sel 11-11 ime")
        w.client_call("invoke", str(ITALIC_SALES), "activate")
        expect(w, "[L] _Sales_ grew *20%*", "sel 11-11 ime")
        w.send("text 日本")
        w.wait(lambda l: l == "COMPOSITION end", start)
        expect(w, "[L] _Sales_ grew 日本*20%*", "sel 17-17")
        assert w.events(start, "PROPOSE", "COMMIT", "COMPOSITION", "STYLE") == [
            "COMPOSITION start",
            "STYLE [L] _Sales_ grew *20%*",
            "PROPOSE IME_Commit 11 11 日本",
            "COMMIT [L] _Sales_ grew 日本*20%*",
            "COMPOSITION end",
        ], w.lines[start:]
        passed.append("ime-style")

        # ime-cancel: Escape ends a second composition with no commit.
        start = len(w.lines)
        w.send("preedit 日本")
        expect(w, None, "sel 17-17 ime")
        w.send("key escape")
        expect(w, "[L] _Sales_ grew 日本*20%*", "sel 17-17")
        assert w.events(start, "PROPOSE", "COMMIT", "COMPOSITION") == [
            "COMPOSITION start", "COMPOSITION end"], w.lines[start:]
        passed.append("ime-cancel")

        # end-backspace (review 1): the observed caret is one rebuild behind
        # a shrinking model. Backspace at the end, then undo to a shorter text.
        w.send("key ctrl+z", "key ctrl+z")
        expect(w, ORIGINAL)
        w.click(670, 60)
        expect(w, ORIGINAL, "sel 14-14", "on")
        w.send("key backspace")
        expect(w, "[L] Sales grew *20*", "sel 13-13", "on")
        w.send("text !!")
        expect(w, "[L] Sales grew *20!!*", "sel 15-15")
        w.send("key ctrl+z")
        expect(w, "[L] Sales grew *20*", None, "on")
        w.send("key ctrl+z")
        expect(w, ORIGINAL, None, "on")
        assert w.proc.poll() is None
        passed.append("end-backspace")

        # word-range (review 2): Italic Sales on "日本" covers whole characters.
        w.send("key home", "key shift+end")
        expect(w, ORIGINAL, "sel 0-14")
        w.send("text 日本")
        expect(w, "[L] 日本", "sel 6-6")
        w.client_call("invoke", str(ITALIC_SALES), "activate")
        expect(w, "[L] _日本_", "sel 6-6")  # inspect JSON decodes as UTF-8
        w.send("key ctrl+z", "key ctrl+z")
        expect(w, ORIGINAL)
        passed.append("word-range")

        # merged-cluster (review 3): a combining mark typed with Bold on after a
        # plain S joins it; the cluster keeps its base style, and the toolbar agrees.
        caret_to(w, 1)
        expect(w, ORIGINAL, "sel 1-1", "off")
        w.click(100, 418)
        expect(w, ORIGINAL, "sel 1-1", "on")
        w.send("text ́")
        expect(w, "[L] Śales grew *20%*", "sel 3-3", "off")
        w.send("key ctrl+z")
        expect(w, ORIGINAL)
        w.send("key ctrl+shift+z")
        expect(w, "[L] Śales grew *20%*")
        w.send("key ctrl+z")
        expect(w, ORIGINAL)
        passed.append("merged-cluster")

        # typing-moved (review 4): leaving and returning drops the typing style;
        # a stationary composition keeps it.
        caret_to(w, 1)
        w.click(100, 418)
        expect(w, ORIGINAL, "sel 1-1", "on")
        w.send("key left", "key right")
        expect(w, ORIGINAL, "sel 1-1", "off")
        w.send("text X")
        expect(w, "[L] SXales grew *20%*", "sel 2-2", "off")
        w.click(100, 418)
        expect(w, None, "sel 2-2", "on")
        w.send("preedit 日本")
        expect(w, None, "sel 2-2 ime", "on")
        w.send("text 日本")
        expect(w, "[L] SX*日本*ales grew *20%*", "sel 8-8", "on")
        passed.append("typing-moved")
    finally:
        w.close()
    return passed


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env["DAGDA_CARET_BLINK"] = "0"  # a steady caret keeps screenshots comparable
    with tempfile.TemporaryDirectory(prefix="dagda-styled-edit-") as tmp:
        binary, client = Path(tmp) / "styled-edit", Path(tmp) / "client"
        for pkg, out in (("examples/styled-edit", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        results = {scale: run(binary, client, env, tmp, scale) for scale in (1, 2)}
    ok = True
    for scale, passed in results.items():
        for name in passed:
            print(f"PASS {env['SDL_VIDEODRIVER']} {scale}x {name}")
        print(f"{len(passed)}/{CASES} styled edit cases passed on {env['SDL_VIDEODRIVER']} at {scale}x")
        ok = ok and len(passed) == CASES
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
