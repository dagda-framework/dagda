#!/usr/bin/env python3
"""Process acceptance for issue #130 (examples/toolbar-colors).

Drives the real host through --control-stdin (pointer clicks, keys, typed
text, IME preedit) and reads pickers back through dagda-client inspect, which
reports "color_picker":{"kind","expanded","enabled","alpha","value"[,"view",
"draft"]} on each control and "swatch":{"picker","color","selected"} on each
swatch (bounds only while its palette shows).

  inspect   Closed pickers report kind, value (#RRGGBBAA or null) and
            enabledness; swatches are listed with names and zero bounds.
  swatch    A press opens Fill below it; hovering a swatch previews it on the
            shape (pixels); a press on it commits once (origin Local) and the
            shape keeps it; the document keeps focus, caret and selection.
  hex       From the keyboard: More colours, typed hex with alpha previews and
            Enter commits it (custom); a channel key changes the draft.
  cancel    Browsing previews a swatch and Escape cancels: CANCEL is reported
            and the shape and value are back to the original.
  outside   A press outside cancels without activating what is there.
  ime       While composing in the document, the open picker leaves Enter and
            arrows to the IME; the commit lands once in the document.
  disabled  Lock disables Fill: enabled false, a press does not open it, and
            the driver cannot commit its swatches.
  driver    invoke on a swatch commits with origin Driver and does not open or
            close the person's picker.
  remote    While the person previews a swatch, a driver presses Lock: the
            rebuild disables Fill and closes it, and the app gets exactly one
            CANCEL, so the shape shows the committed fill again; the committed
            colour and the undo history (commits only) are unchanged, and Undo
            restores the fill before the last commit.

Every case runs at 1x and 2x window size.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/toolbar-colors/tests/e2e_toolbar_colors.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/toolbar-colors/tests/e2e_toolbar_colors.py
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
CASES = 9
FILL_SW, TEXT_SW = 100, 200
ACCENT1 = (68, 114, 196)
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]


class Window:
    def __init__(self, binary, client, env, tmp, scale):
        self.client, self.tmp, self.scale, self.shots = client, Path(tmp), scale, 0
        self.size = (720 * scale, 452 * scale)
        self.sock = Path(tmp) / f"cp{scale}.sock"
        self.proc = subprocess.Popen(
            [str(binary), "--size", f"{self.size[0]}x{self.size[1]}", "--control-stdin", "--socket", str(self.sock)],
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

    def send(self, *cmds):
        for cmd in cmds:
            start = len(self.lines)
            self.proc.stdin.write((cmd + "\n").encode())
            self.proc.stdin.flush()
            line = self.wait(lambda l: l.startswith("CONTROL_"), start)
            assert line.startswith("CONTROL_OK"), (cmd, line)

    def client_call(self, *args):
        out = subprocess.run([str(self.client), str(self.sock), *args],
                             capture_output=True, text=True, timeout=TIMEOUT).stdout
        resp = json.loads(out)
        self.drain()
        return resp

    def elements(self):
        resp = self.client_call("inspect")
        assert resp.get("ok") is True, resp
        return {e["id"]: e for e in resp["elements"]}

    def by_role(self, role):
        return [e for e in self.elements().values() if e["role"] == role][0]

    def centre(self, el_id, dx=0.5):
        b = self.elements()[el_id]["bounds"]
        assert b["width"] > 0, (el_id, b)
        return b["x"] + b["width"] * dx, b["y"] + b["height"] / 2

    def click(self, el_id, dx=0.5):
        x, y = self.centre(el_id, dx)
        self.send(f"click {x} {y}")

    def picker(self, role):
        return self.by_role(role)["color_picker"]

    def pixel(self, el_id):
        b = self.elements()[el_id]["bounds"]
        width, _, px = self.shot()
        x, y = int(b["x"] + b["width"] / 2), int(b["y"] + b["height"] / 2)
        return tuple(px[(y * width + x) * 3:(y * width + x) * 3 + 3])

    def shot(self):
        self.shots += 1
        path = self.tmp / f"cp{self.scale}-{self.shots}.png"
        self.send(f"screenshot {path}")
        return decode_png_rgb(path)

    def since(self, start, prefix=("PREVIEW", "COMMIT", "CANCEL", "ACTIVATE")):
        self.drain()
        return [l for l in self.lines[start:] if l.startswith(prefix)]

    def expect(self, start, want, prefix=("PREVIEW", "COMMIT", "CANCEL", "ACTIVATE")):
        """Wait (bounded) for at least len(want) callback lines, then compare
        exactly after a short settle, so a late extra line still fails."""
        deadline = time.monotonic() + TIMEOUT
        while len(self.since(start, prefix)) < len(want) and time.monotonic() < deadline:
            self._pump(0.02)
        time.sleep(0.05)
        got = self.since(start, prefix)
        assert got == want, (want, got)

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)


def run(binary, client, env, tmp, scale):
    w = Window(binary, client, env, tmp, scale)
    passed = []
    try:
        w.wait(lambda l: l == "READY")
        FILL, TEXT = w.by_role("tb.fill")["id"], w.by_role("tb.text")["id"]
        SHAPE, DOC = w.by_role("doc.shape")["id"], w.by_role("doc.body")["id"]

        # inspect
        assert w.picker("tb.fill") == {"kind": "full", "expanded": False, "enabled": True, "alpha": True, "value": "#4472C4FF"}
        assert w.picker("tb.text") == {"kind": "palette", "expanded": False, "enabled": True, "alpha": False, "value": None}
        els = w.elements()
        sw = els[FILL_SW + 2]
        assert sw["text"] == "Accent 1" and sw["bounds"]["width"] == 0, sw
        assert sw["swatch"] == {"picker": FILL, "color": "#4472C4FF", "selected": True}, sw
        assert sw["actions"] == ["activate"]
        assert els[TEXT_SW + 1]["swatch"] == {"picker": TEXT, "color": "#C00000FF", "selected": False}
        assert w.pixel(SHAPE) == ACCENT1
        passed.append("inspect")

        # swatch: pointer open, hover previews, press commits; doc keeps focus.
        w.click(DOC, 0.02)
        w.send("key home", "key shift+right", "key shift+right")
        start = len(w.lines)
        w.click(FILL)
        assert w.picker("tb.fill")["expanded"] is True
        els = w.elements()
        assert els[FILL_SW]["bounds"]["y"] >= els[FILL]["bounds"]["y"] + els[FILL]["bounds"]["height"]
        x, y = w.centre(FILL_SW + 9)
        w.send(f"hover {x} {y}")
        w.expect(start, ["PREVIEW fill #FF0000FF"])
        assert w.pixel(SHAPE) == (255, 0, 0)
        w.click(FILL_SW + 13)
        w.expect(start, ["PREVIEW fill #FF0000FF", f"COMMIT fill #00B050FF {FILL_SW + 13} Local"])
        p = w.picker("tb.fill")
        assert p["expanded"] is False and p["value"] == "#00B050FF", p
        assert w.pixel(SHAPE) == (0, 176, 80)
        w.send("text X")  # replaces the two selected characters
        assert w.wait(lambda l: l.startswith("COMMIT doc"), start) == "COMMIT doc Xles grew 20%"
        passed.append("swatch")

        # hex: keyboard open, More colours, type hex with alpha, Enter commits.
        w.click(w.by_role("doc.status")["id"])  # blur the document
        start = len(w.lines)
        w.send("key tab", "key enter")
        assert w.picker("tb.fill")["expanded"] is True
        w.send("key end", "key down", "key enter")
        p = w.picker("tb.fill")
        assert p["view"] == "custom" and p["draft"] == "#00B050FF", p
        w.send(*["key backspace"] * 8)
        w.send("text 3366cc80")
        w.expect(start, ["PREVIEW fill #7030A0FF", "PREVIEW fill none", "PREVIEW fill #00B050FF", "PREVIEW fill #3366CC80"])
        assert w.picker("tb.fill")["draft"] == "#3366CC80"
        w.send("key tab", "key right")  # R + 1
        assert w.picker("tb.fill")["draft"] == "#3466CC80"
        w.send("key tab", "key tab", "key tab", "key tab")  # G B A OK
        w.send("key enter")
        w.expect(start, ["PREVIEW fill #7030A0FF", "PREVIEW fill none", "PREVIEW fill #00B050FF", "PREVIEW fill #3366CC80",
                         "PREVIEW fill #3466CC80", "COMMIT fill #3466CC80 custom Local"])
        p = w.picker("tb.fill")
        assert p == {"kind": "full", "expanded": False, "enabled": True, "alpha": True, "value": "#3466CC80"}, p
        passed.append("hex")

        # cancel: browse (preview) then Escape restores the original. The value
        # is custom, so the highlight starts on the first swatch, unpreviewed.
        start = len(w.lines)
        before = w.pixel(SHAPE)
        w.send("key enter", "key home", "key right")
        w.expect(start, ["PREVIEW fill #000000FF"])
        assert w.pixel(SHAPE) == (0, 0, 0)
        w.send("key escape")
        w.expect(start, ["PREVIEW fill #000000FF", "CANCEL fill"])
        assert w.picker("tb.fill") == {"kind": "full", "expanded": False, "enabled": True, "alpha": True, "value": "#3466CC80"}
        assert w.pixel(SHAPE) == before
        w.send("key enter")  # focus is back on Fill: Enter reopens
        assert w.picker("tb.fill")["expanded"] is True
        w.send("key escape")
        w.expect(start, ["PREVIEW fill #000000FF", "CANCEL fill", "CANCEL fill"])
        passed.append("cancel")

        # outside: a press elsewhere cancels and does not activate Lock.
        start = len(w.lines)
        w.click(TEXT)
        assert w.picker("tb.text")["expanded"] is True
        w.click(w.by_role("tb.lock")["id"])
        assert w.picker("tb.text")["expanded"] is False
        w.expect(start, ["CANCEL text"])
        passed.append("outside")

        # ime: composing in the document keeps Enter and arrows.
        w.click(DOC, 0.9)
        start = len(w.lines)
        w.click(FILL)
        assert w.picker("tb.fill")["expanded"] is True
        w.send("preedit 日本", "key down", "key enter")
        assert w.picker("tb.fill")["expanded"] is True
        w.expect(start, [])
        w.send("text 日本")
        w.wait(lambda l: l.startswith("COMMIT doc"), start)
        w.send("key escape")
        assert w.picker("tb.fill")["expanded"] is False
        w.expect(start, [f"COMMIT doc Xles grew 20%日本", "CANCEL fill"])
        passed.append("ime")

        # disabled: Lock disables Fill.
        w.click(w.by_role("doc.status")["id"])
        start = len(w.lines)
        w.click(w.by_role("tb.lock")["id"])
        w.wait(lambda l: l == "ACTIVATE lock Local", start)
        assert w.picker("tb.fill")["enabled"] is False
        w.click(FILL)
        assert w.picker("tb.fill")["expanded"] is False
        resp = w.client_call("invoke", str(FILL_SW), "activate")
        assert resp == {"ok": False, "error": "Unsupported_Action"}, resp
        w.click(w.by_role("tb.lock")["id"])
        assert w.picker("tb.fill")["enabled"] is True
        w.expect(start, ["ACTIVATE lock Local", "ACTIVATE lock Local"])
        passed.append("disabled")

        # driver: commits with origin Driver; the open picker stays open.
        start = len(w.lines)
        w.click(FILL)
        resp = w.client_call("invoke", str(FILL_SW + 14), "activate")
        assert resp.get("ok") is True, resp
        w.wait(lambda l: l == f"COMMIT fill #0070C0FF {FILL_SW + 14} Driver", start)
        p = w.picker("tb.fill")
        assert p["expanded"] is True and p["value"] == "#0070C0FF", p
        w.send("key escape")
        assert w.picker("tb.fill")["expanded"] is False
        w.expect(start, [f"COMMIT fill #0070C0FF {FILL_SW + 14} Driver", "CANCEL fill"])
        passed.append("driver")

        # remote: a driver rebuild closes the picker mid-preview.
        status = w.by_role("doc.status")
        assert "fill=#0070C0FF" in status["text"] and "undo=3" in status["text"], status
        start = len(w.lines)
        w.click(FILL)
        x, y = w.centre(FILL_SW + 9)
        w.send(f"hover {x} {y}")
        w.expect(start, ["PREVIEW fill #FF0000FF"])
        assert w.pixel(SHAPE) == (255, 0, 0)
        resp = w.client_call("invoke", str(w.by_role("tb.lock")["id"]), "activate")
        assert resp.get("ok") is True, resp
        w.expect(start, ["PREVIEW fill #FF0000FF", "ACTIVATE lock Driver", "CANCEL fill"])
        p = w.picker("tb.fill")
        assert p["expanded"] is False and p["enabled"] is False and p["value"] == "#0070C0FF", p
        assert w.pixel(SHAPE) == (0, 112, 192)
        status = w.by_role("doc.status")["text"]
        assert "shown=#0070C0FF" in status and "undo=3" in status, status
        w.click(w.by_role("tb.undo")["id"])
        w.wait(lambda l: l == "ACTIVATE undo Local", start)
        assert w.picker("tb.fill")["value"] == "#3466CC80"
        w.expect(start, ["PREVIEW fill #FF0000FF", "ACTIVATE lock Driver", "CANCEL fill", "ACTIVATE undo Local"])
        passed.append("remote")
    finally:
        w.close()
    return passed


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env["DAGDA_CARET_BLINK"] = "0"
    with tempfile.TemporaryDirectory(prefix="dagda-colors-") as tmp:
        binary, client = Path(tmp) / "toolbar-colors", Path(tmp) / "client"
        for pkg, out in (("examples/toolbar-colors", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        results = {}
        for scale in (1, 2):
            try:
                results[scale] = run(binary, client, env, tmp, scale)
            except Exception as exc:  # report and keep the other scale
                print(f"FAIL {env['SDL_VIDEODRIVER']} {scale}x: {exc!r}")
                results[scale] = []
    ok = True
    for scale, passed in results.items():
        for name in passed:
            print(f"PASS {env['SDL_VIDEODRIVER']} {scale}x {name}")
        print(f"{len(passed)}/{CASES} toolbar colour cases passed on {env['SDL_VIDEODRIVER']} at {scale}x")
        ok = ok and len(passed) == CASES
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
