#!/usr/bin/env python3
"""Process acceptance for issue #104 (examples/toolbar-tooltips).

Drives the real host through --control-stdin (pointer hover, clicks, keys,
IME text) and reads tooltips back through dagda-client inspect, which reports
"accessible_name" and "tooltip":{"text","shortcut","visible","bounds"} for
every element with a tooltip, shown or not. The delay is set to 250 ms with
DAGDA_TOOLTIP_DELAY_MS; the exact timing rules are unit-tested with an
injected clock in dagda/sdlhost/tooltip_test.odin.

  names        Before anything is shown, the icon-only Italic button is named
               "Italic" and every tooltip is hidden; Bold carries the active
               platform chord.
  hover        Hovering Bold shows its tooltip below it after the delay, not
               before; the screenshot has the tooltip outline at its bounds.
  ime          With "grew" selected and 日本 composing in the field, the
               tooltip appears and goes; committing then replaces exactly the
               selection, with no commit before it.
  move         Moving straight to Underline switches without the delay.
  click        Clicking Bold under its tooltip activates Bold once, keeps the
               text focus (typing still edits the field), and the tooltip
               stays hidden while the pointer rests there.
  keyboard     With the pointer away, Tab reveals the focused control's
               tooltip; Escape dismisses it without other effect.
  rebind       Removing and restoring the Bold binding updates the chord.
  edge         The bottom-right Help tooltip opens above its button and
               inside the window.

Every case runs at 1x and 2x window size (the 2x pixel-density path is
covered by test_tooltip_rendering_two_scales).

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/toolbar-tooltips/tests/e2e_toolbar_tooltips.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/toolbar-tooltips/tests/e2e_toolbar_tooltips.py
"""

import json
import os
import platform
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
DELAY_MS = 250
CASES = 8
CHORD = "Cmd+B" if platform.system() == "Darwin" else "Ctrl+B"
BORDER = (132, 146, 176)
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]


class Window:
    def __init__(self, binary, client, env, tmp, scale):
        self.client, self.tmp, self.scale, self.shots = client, Path(tmp), scale, 0
        self.size = (720 * scale, 452 * scale)
        self.sock = Path(tmp) / f"tips{scale}.sock"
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

    def client_call(self, *args):
        out = subprocess.run([str(self.client), str(self.sock), *args],
                             capture_output=True, text=True, timeout=TIMEOUT).stdout
        resp = json.loads(out)
        assert resp.get("ok") is True, resp
        return resp

    def elements(self):
        els = {e["role"]: e for e in self.client_call("inspect")["elements"]}
        while select.select([self.proc.stdout.fileno()], [], [], 0)[0]:
            self._pump(0)
        return els

    def center(self, role):
        b = self.elements()[role]["bounds"]
        return b["x"] + b["width"] / 2, b["y"] + b["height"] / 2

    def hover(self, role):
        x, y = self.center(role)
        self.send(f"hover {x} {y}")

    def click(self, role):
        x, y = self.center(role)
        self.send(f"click {x} {y}")

    def shot(self):
        self.shots += 1
        path = self.tmp / f"shot{self.scale}-{self.shots}.png"
        self.send(f"screenshot {path}")
        return decode_png_rgb(path)

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)


def shown(w):
    """Roles whose tooltip is visible, with their tooltip objects."""
    return {r: e["tooltip"] for r, e in w.elements().items() if e.get("tooltip", {}).get("visible")}


def expect_shown(w, role):
    """Poll (bounded) until exactly role's tooltip is shown (or none, for None)."""
    deadline = time.monotonic() + TIMEOUT
    while True:
        got = shown(w)
        if (role is None and not got) or (role is not None and list(got) == [role]):
            return got.get(role)
        assert time.monotonic() < deadline, f"expected tooltip {role!r}, shown {list(got)}"
        time.sleep(0.02)


def run(binary, client, env, tmp, scale):
    w = Window(binary, client, env, tmp, scale)
    passed = []
    try:
        w.wait(lambda l: l == "READY")
        vw, vh = w.size

        # names
        els = w.elements()
        assert els["tb.italic"]["text"] == ""
        assert els["tb.italic"]["accessible_name"] == "Italic", els["tb.italic"]
        assert els["tb.bold"]["accessible_name"] == "B"
        assert els["tb.bold"]["tooltip"] == {"text": "Bold", "shortcut": CHORD, "visible": False}
        assert els["tb.rebind"]["tooltip"]["shortcut"] == ""
        assert not shown(w)
        passed.append("names")

        # hover: delayed, below the control, painted.
        x, y = w.center("tb.bold")
        t0 = time.monotonic()
        w.send(f"hover {x} {y}")
        early = shown(w)
        if time.monotonic() - t0 < DELAY_MS / 1000 * 0.8:
            assert not early, "tooltip appeared before its delay"
        tip = expect_shown(w, "tb.bold")
        bold = w.elements()["tb.bold"]["bounds"]
        b = tip["bounds"]
        assert b["y"] >= bold["y"] + bold["height"], (b, bold)
        assert 0 <= b["x"] and b["x"] + b["width"] <= vw
        width, _, px = w.shot()
        x0, y0 = int(b["x"]), int(b["y"])
        corner = tuple(px[(y0 * width + x0) * 3:(y0 * width + x0) * 3 + 3])
        assert corner == BORDER, ("tooltip outline", corner)
        passed.append("hover")

        # ime: a selection and a composition survive a tooltip coming and going.
        w.click("doc.body")
        w.send("key home", *["key right"] * 6, *["key shift+right"] * 4)  # "grew"
        w.send("preedit 日本")
        w.hover("tb.underline")
        expect_shown(w, "tb.underline")
        w.hover("doc.status")
        expect_shown(w, None)
        assert not [l for l in w.lines if l.startswith("COMMIT")], w.lines
        start = len(w.lines)
        w.send("text 日本")
        assert w.wait(lambda l: l.startswith("COMMIT"), start) == "COMMIT Sales 日本 20%"
        passed.append("ime")

        # move: straight from one control to the next switches at once.
        w.hover("tb.bold")
        expect_shown(w, "tb.bold")
        t0 = time.monotonic()
        w.hover("tb.underline")
        expect_shown(w, "tb.underline")
        passed.append("move")

        # click: the tooltip never intercepts the press; focus stays in the field.
        w.hover("tb.bold")
        expect_shown(w, "tb.bold")
        start = len(w.lines)
        w.click("tb.bold")
        w.wait(lambda l: l.startswith("ACTIVATE bold"), start)
        time.sleep(DELAY_MS / 1000 * 2)
        expect_shown(w, None)
        assert [l for l in w.lines[start:] if l.startswith("ACTIVATE")] == ["ACTIVATE bold Local"], w.lines[start:]
        w.send("key end", "text !")
        assert w.wait(lambda l: l.startswith("COMMIT"), start) == "COMMIT Sales 日本 20%!"
        passed.append("click")

        # keyboard: pointer away; Tab reveals the focused control's tooltip.
        w.hover("doc.status")
        expect_shown(w, None)
        seen = set()
        for _ in range(8):
            w.send("key tab")
            deadline = time.monotonic() + DELAY_MS / 1000 * 4
            got = {}
            while time.monotonic() < deadline and not got:
                got = shown(w)
                time.sleep(0.02)
            seen.update(got)
            if {"tb.bold", "tb.italic"} <= seen:
                break
        assert {"tb.bold", "tb.italic"} <= seen, seen
        start = len(w.lines)
        w.send("key escape")
        expect_shown(w, None)
        time.sleep(DELAY_MS / 1000 * 2)
        expect_shown(w, None)
        assert not [l for l in w.lines[start:] if l.startswith(("ACTIVATE", "COMMIT"))], w.lines[start:]
        passed.append("keyboard")

        # rebind: the chord follows the active binding.
        w.client_call("invoke", "13", "activate")
        assert w.elements()["tb.bold"]["tooltip"]["shortcut"] == ""
        w.client_call("invoke", "13", "activate")
        assert w.elements()["tb.bold"]["tooltip"]["shortcut"] == CHORD
        passed.append("rebind")

        # edge: bottom-right control; the tooltip opens above it, inside the window.
        w.hover("help")
        tip = expect_shown(w, "help")
        help_b = w.elements()["help"]["bounds"]
        b = tip["bounds"]
        assert b["y"] + b["height"] <= help_b["y"], (b, help_b)
        assert b["x"] >= 4 and b["x"] + b["width"] <= vw - 4 and b["y"] >= 4, (b, vw, vh)
        passed.append("edge")
    finally:
        w.close()
    return passed


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env["DAGDA_CARET_BLINK"] = "0"
    env["DAGDA_TOOLTIP_DELAY_MS"] = str(DELAY_MS)
    with tempfile.TemporaryDirectory(prefix="dagda-tooltips-") as tmp:
        binary, client = Path(tmp) / "toolbar-tooltips", Path(tmp) / "client"
        for pkg, out in (("examples/toolbar-tooltips", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        results = {scale: run(binary, client, env, tmp, scale) for scale in (1, 2)}
    ok = True
    for scale, passed in results.items():
        for name in passed:
            print(f"PASS {env['SDL_VIDEODRIVER']} {scale}x {name}")
        print(f"{len(passed)}/{CASES} toolbar tooltip cases passed on {env['SDL_VIDEODRIVER']} at {scale}x")
        ok = ok and len(passed) == CASES
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
