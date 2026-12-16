#!/usr/bin/env python3
"""Process acceptance for issue #129 (examples/toolbar-dropdowns).

Drives the real host through --control-stdin (pointer clicks, keys, IME text)
and reads dropdowns back through dagda-client inspect, which reports
"dropdown":{"kind","expanded","enabled","selected"} on each control and
"option":{"dropdown","selected"} on each option (row bounds only while open).

  inspect   Closed controls report their kind, value, selection and no driver
            action; options are listed with zero bounds, 96 is disabled.
  pointer   A press opens Size below it (painted, highlight on 12); a press on
            18 chooses it once (origin Local) and closes; text focus, caret and
            selection in the document stay put.
  keyboard  Tab focuses Size; Space opens; Down skips nothing it should not;
            Enter chooses; Alt+Down opens again; Escape cancels with no choice;
            focus is back on Size (Enter reopens it).
  outside   An open list closes on a press elsewhere without activating Bold.
  editable  In Zoom: typed "130" is accepted as 130%, "abc" refused, Escape
            reverts, Alt+Down opens the presets and Enter chooses one.
  ime       While composing in Zoom, Alt+Down and Enter go to the IME; the
            commit lands once.
  disabled  Lock disables Size: inspect says enabled false, a press does not
            open it, and the driver cannot choose its options.
  driver    invoke on an option chooses it with origin Driver and does not open
            or close the person's list.
  optical   With Adwaita Sans, the capital and digits centre on the trigger faces.

Every case runs at 1x and 2x window size.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/toolbar-dropdowns/tests/e2e_toolbar_dropdowns.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/toolbar-dropdowns/tests/e2e_toolbar_dropdowns.py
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
HIGHLIGHT = (58, 118, 212)
SIZE_OPT, ZOOM_OPT = 100, 200
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]


class Window:
    def __init__(self, binary, client, env, tmp, scale):
        self.client, self.tmp, self.scale, self.shots = client, Path(tmp), scale, 0
        self.size = (720 * scale, 452 * scale)
        self.sock = Path(tmp) / f"dd{scale}.sock"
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

    def dropdown(self, role):
        return self.by_role(role)["dropdown"]

    def shot(self):
        self.shots += 1
        path = self.tmp / f"dd{self.scale}-{self.shots}.png"
        self.send(f"screenshot {path}")
        return decode_png_rgb(path)

    def since(self, start, prefix=("CHOOSE", "TEXT", "REVERT", "ACTIVATE", "COMMIT")):
        self.drain()
        return [l for l in self.lines[start:] if l.startswith(prefix)]

    def expect(self, start, want, prefix=("CHOOSE", "TEXT", "REVERT", "ACTIVATE", "COMMIT")):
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


def optical_case(binary, client, env, tmp, scale):
    font = str(ROOT / "tests/fonts/adwaita/AdwaitaSans-Subset.ttf")
    w = Window(binary, client, dict(env, DAGDA_FONT=font), tmp, scale)
    try:
        w.wait(lambda l: l == "READY")
        # A capital on the ordinary button and digits beside the dropdown
        # chevron share the geometric centre of their respective faces.
        width, _, pixels = w.shot()
        for role in ("tb.bold", "tb.size"):
            box = w.by_role(role)["bounds"]
            x, y, bw, bh = (int(box[k]) for k in ("x", "y", "width", "height"))
            right = x + (bw // 2 if role == "tb.size" else bw - 2)
            rows = [j for j in range(y + 2, y + bh - 2)
                    if any(pixels[(j * width + i) * 3] > 150 for i in range(x + 2, right))]
            assert rows and abs((rows[0] + rows[-1] + 1) / 2 - (y + bh / 2)) <= 0.5, (role, rows, box)
    finally:
        w.close()


def run(binary, client, env, tmp, scale):
    w = Window(binary, client, env, tmp, scale)
    passed = []
    try:
        w.wait(lambda l: l == "READY")
        SIZE, ZOOM = w.by_role("tb.size")["id"], w.by_role("tb.zoom")["id"]

        # inspect
        size = w.by_role("tb.size")
        assert size["text"] == "12" and size["actions"] == [], size
        assert size["dropdown"] == {"kind": "list", "expanded": False, "enabled": True, "selected": SIZE_OPT + 4}, size
        zoom = w.by_role("tb.zoom")
        assert zoom["dropdown"] == {"kind": "editable", "expanded": False, "enabled": True, "selected": ZOOM_OPT + 2}, zoom
        els = w.elements()
        assert els[SIZE_OPT + 4]["option"] == {"dropdown": SIZE, "selected": True}
        assert els[SIZE_OPT + 4]["bounds"]["width"] == 0
        assert els[SIZE_OPT + 11]["kind"] == "label" and els[SIZE_OPT + 11]["actions"] == []
        passed.append("inspect")

        # pointer: open, painted below the control, choose 18; doc keeps focus.
        w.click(w.by_role("doc.body")["id"], 0.02)
        w.send("key home", "key shift+right", "key shift+right")
        start = len(w.lines)
        w.click(SIZE)
        assert w.dropdown("tb.size")["expanded"] is True
        els = w.elements()
        row12 = els[SIZE_OPT + 4]["bounds"]
        assert row12["y"] >= els[SIZE]["bounds"]["y"] + els[SIZE]["bounds"]["height"], row12
        width, _, px = w.shot()
        x, y = int(row12["x"] + row12["width"] - 6), int(row12["y"] + 4)
        assert tuple(px[(y * width + x) * 3:(y * width + x) * 3 + 3]) == HIGHLIGHT
        w.click(SIZE_OPT + 6)
        w.expect(start, [f"CHOOSE size {SIZE_OPT + 6} Local"])
        d = w.dropdown("tb.size")
        assert d["expanded"] is False and d["selected"] == SIZE_OPT + 6
        assert w.by_role("tb.size")["text"] == "18"
        w.send("text X")  # replaces the two selected characters
        assert w.wait(lambda l: l.startswith("COMMIT doc"), start) == "COMMIT doc Xles grew 20%"
        passed.append("pointer")

        # keyboard: Tab to Size, Space, Down, Enter; then Escape cancels.
        w.click(w.by_role("doc.status")["id"])  # blur the document
        start = len(w.lines)
        w.send("key tab", "key space")
        assert w.dropdown("tb.size")["expanded"] is True
        w.send("key down", "key enter")
        w.expect(start, [f"CHOOSE size {SIZE_OPT + 7} Local"])
        assert w.dropdown("tb.size")["expanded"] is False
        w.send("key alt+down")
        assert w.dropdown("tb.size")["expanded"] is True
        w.send("key down", "key escape")
        d = w.dropdown("tb.size")
        assert d["expanded"] is False and d["selected"] == SIZE_OPT + 7
        w.send("key enter")  # focus is still on Size: Enter reopens it
        assert w.dropdown("tb.size")["expanded"] is True
        w.send("key escape")
        w.expect(start, [f"CHOOSE size {SIZE_OPT + 7} Local"])
        passed.append("keyboard")

        # outside: a press elsewhere closes without activating what is there.
        start = len(w.lines)
        w.click(SIZE)
        assert w.dropdown("tb.size")["expanded"] is True
        w.click(w.by_role("tb.bold")["id"])
        assert w.dropdown("tb.size")["expanded"] is False
        w.expect(start, [])
        passed.append("outside")

        # editable: typed values validated by the app, Escape reverts.
        start = len(w.lines)
        w.click(ZOOM, 0.2)
        w.send("key primary+a", "text 130", "key enter")
        w.wait(lambda l: l.startswith("TEXT"), start)
        assert w.by_role("tb.zoom")["text"] == "130%"
        assert w.dropdown("tb.zoom")["selected"] is None
        w.send("key primary+a", "text abc", "key enter")
        w.wait(lambda l: l == "TEXT zoom abc refused", start)
        assert w.by_role("tb.zoom")["text"] == "abc"
        w.send("key escape")
        w.wait(lambda l: l == "REVERT zoom", start)
        assert w.by_role("tb.zoom")["text"] == "130%"
        w.send("key alt+down")
        assert w.dropdown("tb.zoom")["expanded"] is True
        w.send("key home", "key down", "key enter")
        w.wait(lambda l: l.startswith("CHOOSE zoom"), start)
        assert w.by_role("tb.zoom")["text"] == "75%"
        assert w.dropdown("tb.zoom") == {"kind": "editable", "expanded": False, "enabled": True, "selected": ZOOM_OPT + 1}
        w.expect(start, ["TEXT zoom 130 accepted", "TEXT zoom abc refused", "REVERT zoom", f"CHOOSE zoom {ZOOM_OPT + 1} Local"], ("CHOOSE", "TEXT", "REVERT", "ACTIVATE"))
        passed.append("editable")

        # ime: a composition keeps Alt+Down and Enter.
        start = len(w.lines)
        w.send("key primary+a", "preedit 日本", "key alt+down", "key enter")
        assert w.dropdown("tb.zoom")["expanded"] is False
        w.expect(start, [])
        w.send("text 200")
        w.wait(lambda l: l.startswith("COMMIT zoom"), start)
        w.send("key enter")
        w.wait(lambda l: l == "TEXT zoom 200 accepted", start)
        assert w.by_role("tb.zoom")["text"] == "200%"
        passed.append("ime")

        # disabled: Lock disables Size; nothing opens or chooses.
        start = len(w.lines)
        w.click(w.by_role("tb.lock")["id"])
        w.wait(lambda l: l == "ACTIVATE lock Local", start)
        assert w.dropdown("tb.size")["enabled"] is False
        w.click(SIZE)
        assert w.dropdown("tb.size")["expanded"] is False
        resp = w.client_call("invoke", str(SIZE_OPT), "activate")
        assert resp == {"ok": False, "error": "Unsupported_Action"}, resp
        w.click(w.by_role("tb.lock")["id"])
        assert w.dropdown("tb.size")["enabled"] is True
        w.expect(start, ["ACTIVATE lock Local", "ACTIVATE lock Local"])
        passed.append("disabled")

        # driver: chooses with origin Driver; the person's open list stays open.
        start = len(w.lines)
        w.click(SIZE)
        resp = w.client_call("invoke", str(SIZE_OPT + 1), "activate")
        assert resp.get("ok") is True, resp
        w.wait(lambda l: l == f"CHOOSE size {SIZE_OPT + 1} Driver", start)
        d = w.dropdown("tb.size")
        assert d["expanded"] is True and d["selected"] == SIZE_OPT + 1, d
        resp = w.client_call("invoke", str(SIZE), "activate")
        assert resp == {"ok": False, "error": "Unsupported_Action"}, resp
        w.send("key escape")
        assert w.dropdown("tb.size")["expanded"] is False
        passed.append("driver")
    finally:
        w.close()
    return passed


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env["DAGDA_CARET_BLINK"] = "0"
    with tempfile.TemporaryDirectory(prefix="dagda-dropdowns-") as tmp:
        binary, client = Path(tmp) / "toolbar-dropdowns", Path(tmp) / "client"
        for pkg, out in (("examples/toolbar-dropdowns", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        results = {}
        for scale in (1, 2):
            try:
                results[scale] = run(binary, client, env, tmp, scale)
                optical_case(binary, client, env, tmp, scale)
                results[scale].append("optical centre")
            except Exception as exc:  # report and keep the other scale
                print(f"FAIL {env['SDL_VIDEODRIVER']} {scale}x: {exc!r}")
                results[scale] = []
    ok = True
    for scale, passed in results.items():
        for name in passed:
            print(f"PASS {env['SDL_VIDEODRIVER']} {scale}x {name}")
        print(f"{len(passed)}/{CASES} toolbar dropdown cases passed on {env['SDL_VIDEODRIVER']} at {scale}x")
        ok = ok and len(passed) == CASES
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
