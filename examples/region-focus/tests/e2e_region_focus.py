#!/usr/bin/env python3
"""Process acceptance for #284 (examples/region-focus): keyboard focus on
request. F6 / Shift+F6 run a keymap action that calls sdlhost.request_focus
on the next region; real injected keys and text (--control-stdin), read back
through the driver ({"op":"focus"}, {"op":"focus-set"}) and the app's
REQUEST and FOCUS lines.

  cycle     F6 visits the canvas, the notes field, the side list (a vertical
            Toolbar: its first enabled row) and the rail (a Group), then
            wraps; Shift+F6 goes back. Every move reports FOCUS as a Tab move
            would, and a button gets the focus ring state.
  memory    Down inside the list (skipping the disabled row), F6 away and
            back lands on the remembered row; the rail remembers its button.
  modal     With Settings open, F6 is refused (REQUEST ok=false) and focus
            stays on the dialog's Close button; closing returns to Settings.
  ime       With a preedit in the notes field, F6 moves nothing and the
            composition survives.
  driver    focus-set on the list scope, a row, a disabled row, a passive
            label and an absent ID: the same rules, with reasons.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/region-focus/tests/e2e_region_focus.py
    SDL_VIDEODRIVER=offscreen python3 examples/region-focus/tests/e2e_region_focus.py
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
CASES = ["cycle", "memory", "modal", "ime", "driver"]

CANVAS, NOTES, ROW1, ROW2, ROW3, ROW4, SHARE, SETTINGS = 1, 2, 11, 12, 13, 14, 21, 22
LIST, RAIL, DIALOG, CLOSE, STATUS = 30, 40, 50, 52, 5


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
        self.socket = Path(tmp) / "region.sock"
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

    def driver(self, *args, refusal=False):
        out = subprocess.run([str(self.client), str(self.socket), *args], capture_output=True,
                             timeout=TIMEOUT, encoding="utf-8")
        # dagda-client exits non-zero for an {"ok":false} reply.
        assert out.returncode == 0 or refusal, (args, out.stdout, out.stderr)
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


def f6(app, back=False):
    """Presses F6 (or Shift+F6) and returns the REQUEST line it printed."""
    with app.cond:
        start = len(app.lines)
    app.key("shift+f6" if back else "f6")
    return app.wait(lambda l: l.startswith("REQUEST "), start)


def focus_set(app, ident):
    return app.driver("raw", json.dumps({"op": "focus-set", "id": ident}), refusal=True)


def run(app, passed):
    # cycle
    want = [(CANVAS, ["canvas.slide"]), (NOTES, ["notes"]), (LIST, ["list.row1", "list"]),
            (RAIL, ["rail.share", "rail"]), (CANVAS, ["canvas.slide"])]
    for target, roles in want:
        got = f6(app)
        assert got == f"REQUEST target={target} ok=true", (got, app.lines[-6:])
        expect_path(app, roles)
        app.wait(lambda l, r=roles: l == "FOCUS path=" + "<".join(r))
    reply = expect_path(app, ["canvas.slide"])
    assert reply["path"][0]["element_kind"] == "button", reply
    for target, roles in [(RAIL, ["rail.share", "rail"]), (LIST, ["list.row1", "list"]), (NOTES, ["notes"])]:
        assert f6(app, back=True) == f"REQUEST target={target} ok=true"
        expect_path(app, roles)
    assert app.focus()[1]["path"][0]["text_field"] is True
    passed.append("cycle")

    # memory
    f6(app)
    expect_path(app, ["list.row1", "list"])
    app.key("down")
    expect_path(app, ["list.row2", "list"])
    app.key("down")  # row 3 is disabled: skipped
    expect_path(app, ["list.row4", "list"])
    app.key("space")
    assert "picked=14" in app.element("status")["text"], app.element("status")
    f6(app)
    expect_path(app, ["rail.share", "rail"])
    app.key("tab")
    expect_path(app, ["rail.settings", "rail"])
    f6(app)
    f6(app)
    expect_path(app, ["notes"])
    f6(app)
    expect_path(app, ["list.row4", "list"])
    f6(app)
    expect_path(app, ["rail.settings", "rail"])
    passed.append("memory")

    # modal
    app.key("enter")
    expect_path(app, ["dialog.close", "dialog"], modal=DIALOG)
    assert f6(app) == f"REQUEST target={CANVAS} ok=false"
    assert f6(app, back=True).endswith("ok=false")
    expect_path(app, ["dialog.close", "dialog"], modal=DIALOG)
    app.key("enter")
    expect_path(app, ["rail.settings", "rail"])
    passed.append("modal")

    # ime
    f6(app)
    f6(app)
    expect_path(app, ["notes"])
    app.send("preedit かな")
    assert app.composing((True, True, NOTES)) == (True, True, NOTES), app.composing()
    with app.cond:
        start = len(app.lines)
    app.key("f6")
    requests = [l for l in app.lines[start:] if l.startswith("REQUEST ")]
    assert requests in ([], [f"REQUEST target={LIST} ok=false"]), requests
    assert app.composing((True, True, NOTES)) == (True, True, NOTES), app.composing()
    expect_path(app, ["notes"])
    app.key("escape")
    assert app.composing((False, True, NOTES)) == (False, True, NOTES), app.composing()
    passed.append("ime")

    # driver
    reply = focus_set(app, LIST)
    assert reply == {"ok": True, "id": LIST, "focused": ROW4, "changed": True}, reply
    expect_path(app, ["list.row4", "list"])
    app.wait(lambda l: l == "FOCUS path=list.row4<list")
    reply = focus_set(app, ROW1)
    assert reply["ok"] and reply["focused"] == ROW1, reply
    for ident, reason in [(ROW3, "disabled"), (STATUS, "not_focusable"), (999, "not_found")]:
        reply = focus_set(app, ident)
        assert reply == {"ok": False, "error": "Focus_Refused", "reason": reason}, (ident, reply)
    expect_path(app, ["list.row1", "list"])
    focus_set(app, SETTINGS)
    app.key("enter")
    reply = focus_set(app, NOTES)
    assert reply["reason"] == "modal", reply
    expect_path(app, ["dialog.close", "dialog"], modal=DIALOG)
    passed.append("driver")


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "default")
    env = dict(os.environ)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    passed = []
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / f"region-focus{EXE}"
        client = Path(tmp) / f"dagda-client{EXE}"
        for pkg, out in (("region-focus", binary), ("dagda-client", client)):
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
