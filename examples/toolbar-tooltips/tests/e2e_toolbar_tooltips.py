#!/usr/bin/env python3
"""Process acceptance for issues #104 and #164 (examples/toolbar-tooltips).

Drives the real host with --driven-clock and --control-stdin (pointer hover,
clicks, keys, IME text), advances host time deterministically through
dagda-client clock (+<ms> / settle / now) with zero timing sleeps or polling
loops, and reads tooltips back through dagda-client inspect.

  names        Before anything is shown, the icon-only Italic button is named
               "Italic" and every tooltip is hidden; Bold carries the active
               platform chord.
  hover        Hovering Bold shows its tooltip below it at the exact 500 ms
               delay (still hidden at +499 ms, shown at +1 ms); the screenshot
               has the tooltip outline at its bounds.
  ime          With "grew" selected and 日本 composing in the field, the
               tooltip appears on clock settle and hides on leave; committing
               replaces exactly the selection, with no commit before it.
  move         Moving straight to Underline switches without advancing the clock.
  click        Clicking Bold under its tooltip activates Bold once, keeps the
               text focus (typing still edits the field), and the tooltip
               stays hidden even after advancing +1000 ms.
  keyboard     With the pointer away, Tab + clock settle reveals the focused
               control's tooltip; Escape dismisses it and +1000 ms keeps it
               hidden.
  rebind       Removing and restoring the Bold binding updates the chord.
  edge         The bottom-right Help tooltip opens above its button and
               inside the window on clock +600.

Every case runs at 1x and 2x window size on Linux, macOS and Windows.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/toolbar-tooltips/tests/e2e_toolbar_tooltips.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/toolbar-tooltips/tests/e2e_toolbar_tooltips.py
"""

import json
import os
import platform
import runpy
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 10.0
CASES = 8
CHORD = "Cmd+B" if platform.system() == "Darwin" else "Ctrl+B"
BORDER = (132, 146, 176)
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


class Window:
    def __init__(self, binary, client, env, tmp, scale):
        self.client, self.tmp, self.scale, self.shots = client, Path(tmp), scale, 0
        self.size = (720 * scale, 452 * scale)
        self.sock = Path(tmp) / f"tips{scale}.sock"
        self.err = open(Path(tmp) / f"stderr{scale}.txt", "wb")
        self.proc = subprocess.Popen(
            [str(binary), "--size", f"{self.size[0]}x{self.size[1]}", "--driven-clock", "--control-stdin", "--socket", str(self.sock)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, env=env)
        self.buf, self.lines, self.eof = bytearray(), [], False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        fd = self.proc.stdout.fileno()
        while True:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                chunk = b""
            with self.cond:
                if not chunk:
                    self.eof = True
                    self.cond.notify_all()
                    return
                self.buf.extend(chunk)
                while (nl := self.buf.find(b"\n")) >= 0:
                    self.lines.append(bytes(self.buf[:nl]).decode("utf-8").rstrip("\r"))
                    del self.buf[: nl + 1]
                self.cond.notify_all()

    def wait(self, pred, start=0):
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise TimeoutError(f"no matching line in {self.lines[start:]}")
                if self.eof:
                    raise EOFError(f"window exited; lines={self.lines[-5:]}")
                self.cond.wait(rem)

    def mark(self):
        with self.cond:
            return len(self.lines)

    def lines_since(self, start):
        with self.cond:
            return list(self.lines[start:])

    def send(self, *cmds):
        for cmd in cmds:
            start = self.mark()
            self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
            self.proc.stdin.flush()
            line = self.wait(lambda l: l.startswith("CONTROL_"), start)
            assert line.startswith("CONTROL_OK"), (cmd, line)
            self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def client_call(self, *args):
        p = subprocess.run([str(self.client), str(self.sock), *args],
                           capture_output=True, text=True, encoding="utf-8", timeout=TIMEOUT)
        assert p.returncode == 0, (args, p.stdout, p.stderr)
        resp = json.loads(p.stdout)
        assert resp.get("ok") is True, resp
        return resp

    def clock(self, *args):
        return self.client_call("clock", *args)

    def elements(self):
        return {e["role"]: e for e in self.client_call("inspect")["elements"]}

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
                self.proc.wait(timeout=5)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=5)
        self.err.close()


def shown(w):
    """Roles whose tooltip is visible, with their tooltip objects."""
    return {r: e["tooltip"] for r, e in w.elements().items() if e.get("tooltip", {}).get("visible")}


def assert_shown(w, role):
    """Direct assertion (no polling, no sleep) that exactly role's tooltip is shown."""
    got = shown(w)
    if role is None:
        assert not got, f"expected no tooltip, got {list(got)}"
        return None
    assert list(got) == [role], f"expected tooltip {role!r}, shown {list(got)}"
    return got[role]


def run(binary, client, env, tmp, scale):
    w = Window(binary, client, env, tmp, scale)
    passed = []
    try:
        w.wait(lambda l: l == "READY")
        # window-info runs in the event loop after server_start binds the socket.
        w.send("window-info")
        vw, vh = w.size

        # names
        c0 = w.clock("now")
        assert c0["driven"] is True and c0["now_ms"] == 0, c0
        els = w.elements()
        assert els["tb.italic"]["text"] == ""
        assert els["tb.italic"]["accessible_name"] == "Italic", els["tb.italic"]
        assert els["tb.bold"]["accessible_name"] == "B"
        assert els["tb.bold"]["tooltip"] == {"text": "Bold", "shortcut": CHORD, "visible": False}
        assert els["tb.rebind"]["tooltip"]["shortcut"] == ""
        assert_shown(w, None)
        passed.append("names")

        # hover: delayed at exact 500 ms boundary, below the control, painted.
        x, y = w.center("tb.bold")
        w.send(f"hover {x} {y}")
        assert_shown(w, None)
        w.clock("+499")
        assert_shown(w, None)
        w.clock("+1")
        tip = assert_shown(w, "tb.bold")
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
        st = w.clock("settle")
        assert st["settled"] is True, st
        assert_shown(w, "tb.underline")
        w.hover("doc.status")
        assert_shown(w, None)
        assert not [l for l in w.lines_since(0) if l.startswith("COMMIT")], w.lines_since(0)
        start = w.mark()
        w.send("text 日本")
        assert w.wait(lambda l: l.startswith("COMMIT"), start) == "COMMIT Sales 日本 20%"
        passed.append("ime")

        # move: straight from one control to the next switches at once (no clock advance).
        w.hover("tb.bold")
        w.clock("settle")
        assert_shown(w, "tb.bold")
        w.hover("tb.underline")
        assert_shown(w, "tb.underline")
        passed.append("move")

        # click: the tooltip never intercepts the press; focus stays in the field.
        w.hover("tb.bold")
        w.clock("settle")
        assert_shown(w, "tb.bold")
        start = w.mark()
        w.click("tb.bold")
        w.wait(lambda l: l.startswith("ACTIVATE bold"), start)
        w.clock("+1000")
        assert_shown(w, None)
        assert [l for l in w.lines_since(start) if l.startswith("ACTIVATE")] == ["ACTIVATE bold Local"], w.lines_since(start)
        w.send("key end", "text !")
        assert w.wait(lambda l: l.startswith("COMMIT"), start) == "COMMIT Sales 日本 20%!"
        passed.append("click")

        # keyboard: pointer away; Tab + clock settle reveals the focused control's tooltip.
        w.hover("doc.status")
        assert_shown(w, None)
        seen = set()
        for _ in range(8):
            w.send("key tab")
            w.clock("settle")
            seen.update(shown(w))
            if {"tb.bold", "tb.italic"} <= seen:
                break
        assert {"tb.bold", "tb.italic"} <= seen, seen
        start = w.mark()
        w.send("key escape")
        assert_shown(w, None)
        w.clock("+1000")
        assert_shown(w, None)
        assert not [l for l in w.lines_since(start) if l.startswith(("ACTIVATE", "COMMIT"))], w.lines_since(start)
        passed.append("keyboard")

        # rebind: the chord follows the active binding.
        w.client_call("invoke", "13", "activate")
        assert w.elements()["tb.bold"]["tooltip"]["shortcut"] == ""
        w.client_call("invoke", "13", "activate")
        assert w.elements()["tb.bold"]["tooltip"]["shortcut"] == CHORD
        passed.append("rebind")

        # edge: bottom-right control; the tooltip opens above it on clock +600, inside the window.
        w.hover("help")
        assert_shown(w, None)
        w.clock("+600")
        tip = assert_shown(w, "help")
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
    env.pop("DAGDA_TOOLTIP_DELAY_MS", None)
    with tempfile.TemporaryDirectory(prefix="dagda-tooltips-") as tmp:
        binary = Path(tmp) / f"toolbar-tooltips{EXE}"
        client = Path(tmp) / f"client{EXE}"
        for pkg, out in (("examples/toolbar-tooltips", binary), ("examples/dagda-client", client)):
            subprocess.run([*odin_command(), "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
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
