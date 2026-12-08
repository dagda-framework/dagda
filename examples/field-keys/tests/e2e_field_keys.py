#!/usr/bin/env python3
"""Process acceptance for #289 (examples/field-keys): field-scoped Escape,
Enter and Shift+Enter, multiline paragraph default, menu Escape priority,
and sdlhost.blur_text_focus().

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/field-keys/tests/e2e_field_keys.py
    SDL_VIDEODRIVER=offscreen python3 examples/field-keys/tests/e2e_field_keys.py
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
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 10.0

FIND_INPUT_ID = 11
FIND_CLOSE_ID = 12
SLIDE_BOX_ID = 20
STATUS_ID = 30


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


class App:
    def __init__(self, binary, client, tmp, env):
        self.client = client
        self.socket = Path(tmp) / "field-keys.sock"
        self.err = open(Path(tmp) / "stderr.txt", "wb")
        self.proc = subprocess.Popen(
            [str(binary), "--driven-clock", "--control-stdin", "--socket", str(self.socket)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l == "READY")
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
                remaining = deadline - time.monotonic()
                assert remaining > 0, f"timed out; last lines {self.lines[-5:]}"
                assert not self.eof, "the app exited"
                self.cond.wait(remaining)

    def send(self, cmd):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def driver(self, *args):
        out = subprocess.run(
            [str(self.client), str(self.socket), *args],
            capture_output=True,
            timeout=TIMEOUT,
            encoding="utf-8",
        )
        assert out.returncode == 0, (args, out.stdout, out.stderr)
        return json.loads(out.stdout)

    def element(self, role):
        frame = self.driver("inspect")
        for el in frame.get("elements", []):
            if el.get("role") == role:
                return el
        return None

    def element_text(self, role):
        el = self.element(role)
        return None if el is None else el.get("text", "")

    def click_role(self, role):
        b = self.element(role)["bounds"]
        self.send(f"click {int(b['x'] + b['width'] / 2)} {int(b['y'] + b['height'] / 2)}")

    def focus_roles(self):
        reply = self.driver("raw", '{"op":"focus"}')
        assert reply["ok"], reply
        return [e["role"] for e in reply.get("path", [])]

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


def main():
    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-field-keys-") as tmp:
        binary = Path(tmp) / f"field-keys{EXE}"
        client = Path(tmp) / f"dagda-client{EXE}"
        odin = odin_command()
        subprocess.run(odin + ["build", "examples/field-keys", "-collection:dagda=.", f"-out:{binary}"], cwd=ROOT, check=True)
        subprocess.run(odin + ["build", "examples/dagda-client", "-collection:dagda=.", f"-out:{client}"], cwd=ROOT, check=True)

        app = App(binary, client, tmp, env)
        try:
            # 1. Focus Find input by clicking inside it; Enter / Shift+Enter step matches and keep focus.
            app.click_role("find.input")
            assert app.focus_roles() == ["find.input", "find"], f"expected find focus, got {app.focus_roles()}"
            app.send("key Return")
            assert app.element_text("app.status") == "find:next match=2/3", app.element_text("app.status")
            assert app.focus_roles() == ["find.input", "find"], "Enter must keep focus in Find input"
            app.send("key Shift+Return")
            assert app.element_text("app.status") == "find:prev match=1/3", app.element_text("app.status")
            assert app.focus_roles() == ["find.input", "find"], "Shift+Enter must keep focus in Find input"

            # 2. Open menu while Find is focused: Escape closes menu without closing Find.
            app.send("click 20 12")
            app.send("key Escape")
            assert app.element_text("find.input") == "slide", "Escape closed menu, not Find bar"

            # 3. Escape with no menu open closes the Find bar.
            app.send("key Escape")
            assert app.element_text("app.status") == "find:closed", app.element_text("app.status")
            assert app.element_text("find.input") is None, "Find bar should be closed"

            # 4. Focus multiline slide box: Enter inserts newline; first Escape exits editing via blur_text_focus();
            #    second Escape clears object selection.
            app.click_role("editor.box")
            assert app.focus_roles() == ["editor.box"], f"expected slide box focus, got {app.focus_roles()}"
            app.send("key Return")
            assert app.element_text("editor.box") == "First line\n", repr(app.element_text("editor.box"))
            app.send("key Escape")
            assert app.focus_roles() == [], f"first Escape should blur slide box, got {app.focus_roles()}"
            assert app.element_text("app.status") == "editor:exited selected=true", app.element_text("app.status")
            app.send("key Escape")
            assert app.element_text("app.status") == "selection:cleared selected=false", app.element_text("app.status")
        finally:
            app.close()
    print(f"PASS e2e_field_keys ({env['SDL_VIDEODRIVER']})")


if __name__ == "__main__":
    main()
