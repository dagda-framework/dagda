#!/usr/bin/env python3
"""Process acceptance for #179 (examples/focus-scopes): focus scopes, tab order,
a keyboard-operable toolbar and a modal dialog, driven with real injected keys
and clicks (--control-stdin) and read back through the driver's focus op
({"op":"focus"} via dagda-client raw) and the app's status line.

  tab       Tab visits the title field, the toolbar as one stop, then Export,
            and wraps; Shift+Tab goes back. The driver path is innermost first.
  toolbar   Inside the toolbar Left/Right move and wrap, Home/End go to the
            ends, Space toggles, and the app's on_key never sees them; Tab
            leaves and Shift+Tab returns to the remembered member.
  modal     Enter on Export opens the dialog: focus moves to its name field;
            Tab and Shift+Tab stay inside; presses outside do nothing; OK
            closes it and focus returns to Export.
  ime       With a preedit in the dialog's field, presses on empty canvas and
            on the dialog's heading keep the field and the preedit; Escape
            in the field ends the composition (the field keeps Escape); from
            OK, Escape closes the dialog and focus returns to Export.
  status    App.on_focus_change kept the status line's path in step.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/focus-scopes/tests/e2e_focus_scopes.py
    SDL_VIDEODRIVER=offscreen python3 examples/focus-scopes/tests/e2e_focus_scopes.py
"""

import json
import os
import re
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
CASES = ["tab", "toolbar", "modal", "ime", "status"]


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


class App:
    """The fixture process: control-stdin plus a driver socket. A daemon pump
    thread reads stdout (select() on a pipe is unavailable on Windows)."""

    def __init__(self, binary, client, tmp, env):
        self.client = client
        self.socket = Path(tmp) / "focus.sock"
        env = dict(env, DAGDA_EDIT_TRACE="-")
        self.err = open(Path(tmp) / "stderr.txt", "wb")
        self.proc = subprocess.Popen([str(binary), "--control-stdin", "--socket", str(self.socket)],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, env=env)
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l == "READY")
        deadline = time.monotonic() + TIMEOUT
        while not self.socket.exists():
            assert time.monotonic() < deadline, "no driver socket"
            time.sleep(0.05)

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
        """Sends one control line and waits until the host has handled it and
        the frames it caused are built (window-info is answered after)."""
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def key(self, name):
        self.send(f"key {name}")

    def driver(self, *args):
        out = subprocess.run([str(self.client), str(self.socket), *args], capture_output=True,
                             timeout=TIMEOUT, encoding="utf-8")
        assert out.returncode == 0, (args, out.stdout, out.stderr)
        return json.loads(out.stdout)

    def focus(self):
        reply = self.driver("raw", '{"op":"focus"}')
        assert reply["ok"], reply
        return [e["role"] for e in reply["path"]], reply

    def element(self, role):
        for el in self.driver("inspect")["elements"]:
            if el.get("role") == role:
                return el
        return None

    def status(self):
        # key=value pairs; a value (the exported name) may contain spaces.
        text = self.element("doc.status")["text"] + " " + self.element("doc.focus")["text"]
        return dict(re.findall(r"(\w+)=(.*?)(?= \w+=|$)", text))

    def click_role(self, role):
        b = self.element(role)["bounds"]
        self.send(f"click {int(b['x'] + b['width'] / 2)} {int(b['y'] + b['height'] / 2)}")

    def composing(self, want=None):
        """(composing, focused, field) from the latest DAGDA_EDIT_TRACE line.
        The trace is written when a frame presents, which can follow the
        window-info reply, so with want it waits (bounded) for that state."""
        deadline = time.monotonic() + TIMEOUT
        while True:
            with self.cond:
                edits = [l for l in self.lines if l.startswith("EDIT ")]
            kv = dict(t.split("=", 1) for t in edits[-1].split()[1:]) if edits else {}
            got = (kv.get("composing") == "true", kv.get("focused") == "true", int(kv.get("field", -1)))
            if want is None or got == want or time.monotonic() > deadline:
                return got
            time.sleep(0.05)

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


def expect_path(app, roles, modal=None):
    path, reply = app.focus()
    assert path == roles, (path, roles, reply)
    assert reply["modal"] == modal, reply
    return reply


def run(app, passed):
    statuses = []

    # tab
    app.key("tab")
    reply = expect_path(app, ["doc.title"])
    assert reply["path"][0]["text_field"] is True, reply
    app.key("tab")
    reply = expect_path(app, ["tool.bold", "doc.toolbar"])
    assert reply["path"][1] == {"id": 20, "role": "doc.toolbar", "scope": True, "kind": "toolbar"}, reply
    statuses.append((app.status()["focus"], "tool.bold<doc.toolbar"))
    app.key("tab")
    expect_path(app, ["doc.export"])
    app.key("tab")
    expect_path(app, ["doc.title"])
    app.key("shift+tab")
    expect_path(app, ["doc.export"])
    app.key("shift+tab")
    expect_path(app, ["tool.bold", "doc.toolbar"])
    passed.append("tab")

    # toolbar
    for name, role in [("right", "tool.italic"), ("right", "tool.underline"), ("right", "tool.bold"),
                       ("end", "tool.underline"), ("home", "tool.bold"), ("left", "tool.underline")]:
        app.key(name)
        expect_path(app, [role, "doc.toolbar"])
    app.key("space")
    assert app.status()["underline"] == "1", app.status()
    app.key("tab")
    expect_path(app, ["doc.export"])
    app.key("shift+tab")
    expect_path(app, ["tool.underline", "doc.toolbar"])
    statuses.append((app.status()["focus"], "tool.underline<doc.toolbar"))
    passed.append("toolbar")

    # modal
    app.key("tab")
    app.key("enter")
    assert app.status()["dialog"] == "1", app.status()
    reply = expect_path(app, ["dialog.name", "dialog.export"], modal=50)
    assert reply["path"][1]["kind"] == "modal", reply
    app.key("end")
    app.send("text  Q4")
    for name, role in [("tab", "dialog.ok"), ("tab", "dialog.cancel"), ("tab", "dialog.name"),
                       ("shift+tab", "dialog.cancel")]:
        app.key(name)
        expect_path(app, [role, "dialog.export"], modal=50)
    before = app.status()
    app.send("click 60 87")   # Bold, outside the dialog
    app.send("click 200 38")  # the title field, outside the dialog
    expect_path(app, ["dialog.cancel", "dialog.export"], modal=50)
    assert app.status() == before, (app.status(), before)
    app.key("shift+tab")
    expect_path(app, ["dialog.ok", "dialog.export"], modal=50)
    app.key("enter")
    st = app.status()
    assert st["dialog"] == "0" and st["exported"] == "Quarterly review Q4", st
    expect_path(app, ["doc.export"])
    statuses.append((app.status()["focus"], "doc.export"))
    passed.append("modal")

    # ime
    app.key("space")
    expect_path(app, ["dialog.name", "dialog.export"], modal=50)
    app.send("preedit かな")
    assert app.composing((True, True, 51)) == (True, True, 51), app.composing()
    app.send("click 600 200")   # empty canvas outside the dialog
    app.click_role("dialog.heading")  # a passive label inside it
    assert app.composing((True, True, 51)) == (True, True, 51), app.composing()
    expect_path(app, ["dialog.name", "dialog.export"], modal=50)
    # The field owns Escape: it ends the composition and keeps focus (routing
    # Escape from a field to its dialog is key-context work, #178).
    app.key("escape")
    assert app.composing((False, True, 51)) == (False, True, 51), app.composing()
    assert app.status()["dialog"] == "1", app.status()
    app.key("tab")
    app.key("escape")  # a focused button: the app's on_key closes the dialog
    assert app.status()["dialog"] == "0", app.status()
    expect_path(app, ["doc.export"])
    passed.append("ime")

    for got, want in statuses:
        assert got == want, (got, want)
    passed.append("status")


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "default")
    env = dict(os.environ)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    passed = []
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / f"focus-scopes{EXE}"
        client = Path(tmp) / f"dagda-client{EXE}"
        for pkg, out in (("focus-scopes", binary), ("dagda-client", client)):
            subprocess.run([*odin_command(), "build", str(ROOT / "examples" / pkg), f"-collection:dagda={ROOT}",
                            f"-out:{out}"], check=True)
        app = App(binary, client, tmp, env)
        try:
            run(app, passed)
        finally:
            app.close()
            missing = [c for c in CASES if c not in passed]
            print(f"{driver}: {len(passed)}/{len(CASES)} passed: {' '.join(passed)}"
                  + (f"; failed at {missing[0]}" if missing else ""))
    return 0 if passed == CASES else 1


if __name__ == "__main__":
    sys.exit(main())
