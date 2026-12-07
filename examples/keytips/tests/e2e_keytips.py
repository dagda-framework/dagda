#!/usr/bin/env python3
"""End-to-end acceptance test for issue #245 (menu mnemonics, Alt-tap, KeyTips).

Exercises examples/keytips through a real separate dagda-client process and
--control-stdin on Linux (dummy + offscreen), macOS (dummy), and Windows (dummy):
  1. Verifies driver inspect strips marker '&' (unescaping '&&' -> '&') while
     exposing 'access_key' semantics on menu titles and items.
  2. Exercises platform menu-bar focus + KeyTips via real keyboard input:
     - Linux/Windows: Alt tap -> hints visible -> H narrows -> Backspace steps
       back -> H, B activates Bold; Alt+F -> A activates Save As.
     - macOS: Option (Alt) tap does NOT activate hints; Ctrl+F2 activates hints
       -> H, B activates Bold.
  3. Exercises driver 'hints' discovery and 'hint-type' multi-key sequence
     ('B', 'F2' -> Named_Action 'format.underline').
  4. Verifies editable-field precedence: focusing doc.title blocks both Alt-tap
     and driver hint-type --open ('Hints_Blocked'), and typing edits doc.title.
"""

import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
MACOS = sys.platform == "darwin"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 15.0


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


def build_bin(pkg, out_path):
    cmd = [*odin_command(), "build", pkg, "-collection:dagda=.", f"-out:{out_path}"]
    p = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, encoding="utf-8", timeout=120)
    assert p.returncode == 0, f"build {pkg} failed:\n{p.stdout}\n{p.stderr}"


class KeyTipsApp:
    def __init__(self, binary, client, tmp, env):
        self.client = client
        self.tmp = Path(tmp)
        self.sock = self.tmp / "keytips.sock"
        self.err = open(self.tmp / "stderr.txt", "wb")
        self.proc = subprocess.Popen(
            [str(binary), "--socket", str(self.sock), "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.send("window-info")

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
                    raise TimeoutError(f"timed out; lines={self.lines[-5:]}")
                if self.eof:
                    raise EOFError(f"app exited; lines={self.lines[-5:]}")
                self.cond.wait(rem)

    def send(self, cmd):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        if cmd != "window-info":
            with self.cond:
                start2 = len(self.lines)
            self.proc.stdin.write(b"window-info\n")
            self.proc.stdin.flush()
            self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start2)

    def call_raw(self, *args):
        p = subprocess.run(
            [str(self.client), str(self.sock), *args],
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=TIMEOUT,
        )
        assert p.returncode in (0, 1) and p.stdout.strip(), (args, p.returncode, p.stdout, p.stderr)
        return json.loads(p.stdout)

    def call(self, *args):
        resp = self.call_raw(*args)
        assert resp.get("ok") is True, (args, resp)
        return resp

    def element_text(self, role):
        resp = self.call("inspect", role)
        els = resp.get("elements", [])
        assert len(els) == 1, (role, resp)
        return els[0]["text"]

    def close(self):
        try:
            if self.proc.poll() is None:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=TIMEOUT)
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
                self.proc.wait(timeout=TIMEOUT)
            self.err.close()


def main():
    backend = os.environ.get("SDL_VIDEODRIVER", "dummy")
    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", backend)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    if backend == "offscreen":
        env.setdefault("SDL_RENDER_DRIVER", "software")

    with tempfile.TemporaryDirectory(prefix="dagda-keytips-") as td:
        tmp = Path(td)
        app_bin = tmp / f"keytips{EXE}"
        client_bin = tmp / f"dagda-client{EXE}"
        build_bin("examples/keytips", app_bin)
        build_bin("examples/dagda-client", client_bin)

        app = KeyTipsApp(app_bin, client_bin, tmp, env)
        try:
            # 1. Driver inspect: clean display labels (no marker '&') + access_key.
            insp = app.call("inspect")
            els = insp["elements"]
            titles = {e["text"]: e for e in els if e["role"] == "menu.title"}
            assert "File" in titles and "&File" not in titles, titles
            assert titles["File"].get("access_key") == "f", titles["File"]
            by_role = {e["role"]: e for e in els if e["role"] != "menu.title"}
            assert by_role["file.save_as"]["text"] == "Save As", by_role["file.save_as"]
            assert by_role["file.save_as"].get("access_key") == "a", by_role["file.save_as"]
            assert by_role["edit.cut_paste"]["text"] == "Cut & Paste", by_role["edit.cut_paste"]
            assert by_role["edit.cut_paste"].get("access_key") == "p", by_role["edit.cut_paste"]

            # 2. Platform keyboard activation: Alt tap (Linux/Windows) or Ctrl+F2 (macOS).
            if MACOS:
                app.send("key alt")
                h0 = app.call("hints")
                assert h0["active"] is False, f"Option tap must not open hints on macOS: {h0}"
                app.send("key ctrl+f2")
            else:
                app.send("key alt")

            h1 = app.call("hints")
            assert h1["active"] is True, h1
            keys_set = {x["keys"] for x in h1["hints"]}
            assert "HB" in keys_set and "BF2" in keys_set and "F" in keys_set, h1

            # Narrow with 'H', verify 'B'/'I', step back with Backspace, then 'H','B' -> Bold.
            app.send("key h")
            h2 = app.call("hints")
            assert h2["active"] is True and h2["prefix"] == "H", h2
            rem_set = {x["remaining"] for x in h2["hints"]}
            assert rem_set == {"B", "I"}, h2

            app.send("key backspace")
            h3 = app.call("hints")
            assert h3["active"] is True and h3["prefix"] == "", h3

            app.send("key h")
            app.send("key b")
            assert app.element_text("app.status") == "bold"
            assert app.call("hints")["active"] is False

            # On Linux/Windows, Alt+F -> A activates Save As.
            if not MACOS:
                app.send("key alt+f")
                h_menu = app.call("hints")
                assert h_menu["menu_open"] is True, h_menu
                assert any(x["kind"] == "item" and x["keys"] == "A" for x in h_menu["hints"]), h_menu
                app.send("key a")
                assert app.element_text("app.status") == "save_as"

            # 3. Driver hint-type discovery + multi-key Named_Action activation (BF2).
            app.call("hint-type", "--open")
            r_b = app.call("hint-type", "B")
            assert r_b["active"] is True and r_b["prefix"] == "B" and r_b["invoked"] is False, r_b
            h_bf = app.call("hints")
            assert any(x["keys"] == "BF2" and x["remaining"] == "F2" for x in h_bf["hints"]), h_bf
            r_f2 = app.call("hint-type", "F2")
            assert r_f2["invoked"] is True and r_f2.get("action") == "format.underline", r_f2
            assert app.element_text("app.status") == "format.underline"

            # 4. Editable field precedence: focusing doc.title blocks hints and keeps typing.
            field_bounds = by_role["doc.title"]["bounds"]
            cx = int(field_bounds["x"] + field_bounds["width"] * 0.5)
            cy = int(field_bounds["y"] + field_bounds["height"] * 0.5)
            app.send(f"click {cx} {cy}")
            if MACOS:
                app.send("key ctrl+f2")
            else:
                app.send("key alt")
            assert app.call("hints")["active"] is False, "hints must not activate over focused editable field"
            r_blk = app.call_raw("hint-type", "--open")
            assert r_blk.get("ok") is False and r_blk.get("error") == "Hints_Blocked", r_blk
            app.send("text !")
            assert app.element_text("doc.title").endswith("!"), app.element_text("doc.title")
        finally:
            app.close()

    print(f"e2e_keytips PASSED (backend={backend})")


if __name__ == "__main__":
    main()
