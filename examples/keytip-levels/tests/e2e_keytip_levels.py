#!/usr/bin/env python3
"""End-to-end acceptance test for issue #322 (KeyTip levels).

Drives examples/keytip-levels through a separate dagda-client process and
--control-stdin (Alt on Linux and Windows, Ctrl+F2 on macOS):
  1. A level-0 tip with `opens` runs its target and then shows only that
     level's tips, with no second Alt. Menu mnemonics stay at level 0.
  2. Escape steps back one level at a time, then leaves. A click leaves at once.
  3. `hint-type` completes a two-level and a three-level sequence in one call,
     and checks each level against the frame it lands on.
  4. App.on_key_tip_level (#325): the Shapes list the app draws for its level
     closes when Escape steps back from it, when a click or another Alt leaves
     KeyTip mode from it, and when `hint-type --step back|cancel` does, with
     the reply read from the rebuilt frame.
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
        self.sock = self.tmp / "levels.sock"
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

    with tempfile.TemporaryDirectory(prefix="dagda-keytip-levels-") as td:
        tmp = Path(td)
        app_bin = tmp / f"keytip-levels{EXE}"
        client_bin = tmp / f"dagda-client{EXE}"
        build_bin("examples/keytip-levels", app_bin)
        build_bin("examples/dagda-client", client_bin)

        app = KeyTipsApp(app_bin, client_bin, tmp, env)
        open_hints = "key ctrl+f2" if MACOS else "key alt"

        def roles(h):
            return {x["role"] for x in h["hints"] if x["kind"] == "keytip"}

        def in_frame(role):
            resp = app.call_raw("inspect", role)
            return resp.get("ok") is True and len(resp.get("elements", [])) == 1

        try:
            # 1. Level 0: the tabs and the menu bar. Insert's commands are not
            #    in the frame yet.
            assert not in_frame("insert.picture")
            app.send(open_hints)
            h0 = app.call("hints")
            assert h0["active"] is True and h0["level"] == 0, h0
            assert roles(h0) == {"tab.home", "tab.insert"}, h0
            assert any(x["kind"] == "menu" for x in h0["hints"]), h0
            insert_tip = next(x for x in h0["hints"] if x.get("role") == "tab.insert")
            assert insert_tip["opens"] == 2, insert_tip

            # N opens the Insert tab and stays in KeyTip mode at its level.
            app.send("key n")
            assert app.element_text("app.status") == "tab insert"
            h1 = app.call("hints")
            assert h1["active"] is True and h1["level"] == 2 and h1["prefix"] == "", h1
            assert roles(h1) == {"insert.picture", "insert.shapes"}, h1
            assert not any(x["kind"] == "menu" for x in h1["hints"]), h1
            assert all(x["visible"] for x in h1["hints"]), h1

            # F is the File menu's mnemonic at level 0 only.
            app.send("key f")
            h1b = app.call("hints")
            assert h1b["active"] is True and h1b["menu_open"] is False and h1b["level"] == 2, h1b

            # S narrows, H opens the collapsed group's list and its level.
            app.send("key s")
            assert app.call("hints")["prefix"] == "S"
            app.send("key h")
            assert app.element_text("app.status") == "shapes open"
            h2 = app.call("hints")
            assert h2["active"] is True and h2["level"] == 3, h2
            assert roles(h2) == {"shapes.rectangle", "shapes.ellipse"}, h2

            assert in_frame("shapes.rectangle")

            # 2. Escape steps back one level at a time, then leaves. Stepping
            #    back from the list's level tells the app, which closes it.
            app.send("key escape")
            h3 = app.call("hints")
            assert h3["active"] is True and h3["level"] == 2, h3
            assert roles(h3) == {"insert.picture", "insert.shapes"}, h3
            assert not in_frame("shapes.rectangle")
            assert app.element_text("app.status") == "shapes closed by escape"
            app.send("key escape")
            h4 = app.call("hints")
            assert h4["active"] is True and h4["level"] == 0, h4
            assert roles(h4) == {"tab.home", "tab.insert"}, h4
            app.send("key escape")
            assert app.call("hints")["active"] is False

            # A command at a level runs and leaves KeyTip mode.
            app.send(open_hints)
            app.send("key h")
            app.send("key i")
            assert app.element_text("app.status") == "italic"
            assert app.call("hints")["active"] is False

            # A click leaves at once from an opened level.
            app.send(open_hints)
            app.send("key n")
            assert app.call("hints")["level"] == 2
            app.send("click 400 260")
            h5 = app.call("hints")
            assert h5["active"] is False and h5["level"] == 0, h5

            # 4. Leaving KeyTip mode from the list's level closes the list
            #    too: by a click, and by another Alt.
            app.send(open_hints)
            app.send("key n")
            app.send("key s")
            app.send("key h")
            assert app.call("hints")["level"] == 3 and in_frame("shapes.ellipse")
            app.send("click 400 260")
            assert app.call("hints")["active"] is False
            assert not in_frame("shapes.ellipse")
            assert app.element_text("app.status") == "shapes closed by leaving"

            app.send(open_hints)
            app.send("key n")
            app.send("key s")
            app.send("key h")
            assert app.call("hints")["level"] == 3 and in_frame("shapes.ellipse")
            app.send(open_hints)
            assert app.call("hints")["active"] is False
            assert not in_frame("shapes.ellipse")
            assert app.element_text("app.status") == "shapes closed by leaving"

            # The driver's step back and cancel run the same callback, and the
            # next command already sees the list gone.
            rb = app.call("hint-type", "--open", "NSH")
            assert rb["active"] is True and rb["level"] == 3, rb
            assert in_frame("shapes.rectangle")
            rb2 = app.call("hint-type", "--step", "back")
            assert rb2["active"] is True and rb2["level"] == 2, rb2
            assert not in_frame("shapes.rectangle")
            assert app.element_text("app.status") == "shapes closed by escape"
            rb3 = app.call("hint-type", "SH")
            assert rb3["level"] == 3 and in_frame("shapes.rectangle"), rb3
            rb4 = app.call("hint-type", "--step", "cancel")
            assert rb4["active"] is False, rb4
            assert not in_frame("shapes.rectangle")
            assert app.element_text("app.status") == "shapes closed by leaving"

            # 3. The driver types across levels in one call. Home is shown, so
            #    Picture only exists in the frame N lands on.
            app.call("invoke", "10", "activate")
            assert not in_frame("insert.picture")
            r1 = app.call("hint-type", "--open", "NP")
            assert r1["invoked"] is True and r1["active"] is False and r1["id"] == 30, r1
            assert app.element_text("app.status") == "picture"

            app.call("invoke", "10", "activate")
            r2 = app.call("hint-type", "--open", "NSHR")
            assert r2["invoked"] is True and r2["id"] == 40, r2
            assert app.element_text("app.status") == "rectangle"

            # One level per call works too, and back steps out of a level.
            r3 = app.call("hint-type", "--open", "H")
            assert r3["active"] is True and r3["level"] == 1 and r3["invoked"] is True, r3
            r4 = app.call("hint-type", "--step", "back")
            assert r4["active"] is True and r4["level"] == 0, r4
            r5 = app.call("hint-type", "HB")
            assert r5["invoked"] is True and r5["active"] is False, r5
            assert app.element_text("app.status") == "bold"

            # A key that is no tip at the level it lands on is refused there:
            # B is a Home command, not an Insert one.
            r6 = app.call_raw("hint-type", "--open", "NB")
            assert r6.get("ok") is False and r6.get("error") == "Hint_Not_Found", r6
            assert "at level 2" in r6.get("detail", ""), r6
            assert app.element_text("app.status") == "tab insert"
            h6 = app.call("hints")
            assert h6["active"] is True and h6["level"] == 2, h6
            app.call("hint-type", "--step", "cancel")

            # A first level that matches nothing changes nothing.
            app.call("invoke", "10", "activate")
            r7 = app.call_raw("hint-type", "--open", "ZP")
            assert r7.get("ok") is False and r7.get("error") == "Hint_Not_Found", r7
            assert app.element_text("app.status") == "tab home"
            assert app.call("hints")["active"] is False
        finally:
            app.close()

    print(f"e2e_keytip_levels PASSED (backend={backend})")


if __name__ == "__main__":
    main()
