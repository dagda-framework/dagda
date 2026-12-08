#!/usr/bin/env python3
"""Process acceptance for #290 (examples/find-bar): set a field's selection
from app code and restore it after a non-modal find bar. Real injected keys
and clicks (--control-stdin) through the app's keymap, read back with the
driver ({"op":"text-selection"}, {"op":"text-select"}) and the app's
SELECTION and FIND lines.

  find      A backward selection near the end of the document scrolls it.
            Primary+F saves it and focuses the search field; F3 selects the
            first and second "plan" forward (the document scrolls to the
            match), Shift+F3 the first again backward; Primary+F closes the
            bar and restores the backward selection and the exact scroll.
  revision  Replace (Primary+H) shortens the text: the restore clamps the
            saved anchor to the new end and keeps the caret.
  done      The Done button closes the bar and restores the same way.
  ime       With a preedit in the search field, F3 selects nothing, the
            driver's text-select is refused (composing) and the preedit
            survives.
  driver    text-select sets a backward selection on the document, clamped
            outward to grapheme boundaries; refusals for a non-editable ID.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/find-bar/tests/e2e_find_bar.py
    SDL_VIDEODRIVER=offscreen python3 examples/find-bar/tests/e2e_find_bar.py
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
CASES = ["find", "revision", "done", "ime", "driver"]
DOC, FIND, DONE = 10, 20, 21

TEXT = "Café 👨\u200d👩\u200d👧 quarterly plan" + "".join(f"\nLine {i} of the plan review" for i in range(2, 41))
DOC_BYTES = TEXT.encode("utf-8")


def plan_matches(data):
    out, i = [], 0
    while (i := data.lower().find(b"plan", i)) >= 0:
        out.append(i)
        i += 4
    return out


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
        self.socket = Path(tmp) / "find.sock"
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


def selection(app):
    reply = app.driver("raw", '{"op":"text-selection"}')
    assert reply["ok"], reply
    return reply


def expect_sel(app, ident, anchor, caret):
    s = selection(app)
    assert s.get("active") and (s["id"], s["anchor"], s["caret"]) == (ident, anchor, caret), (s, ident, anchor, caret)
    return s


def last_line(app, prefix, start=0):
    return app.wait(lambda l: l.startswith(prefix), start)


def mark(app):
    with app.cond:
        return len(app.lines)


def run(app, passed):
    end = len(DOC_BYTES)
    plans = plan_matches(DOC_BYTES)

    # find
    app.click_role("doc.body")
    app.key("primary+end")
    for _ in range(4):
        app.key("shift+left")
    saved = expect_sel(app, DOC, end, end - 4)
    assert saved["scroll"][1] > 0, saved
    m = mark(app)
    app.key("primary+f")
    assert "saved=true focus=true" in last_line(app, "FIND open=1", m)
    expect_sel(app, FIND, 4, 4)
    app.key("f3")
    s = expect_sel(app, DOC, plans[0], plans[0] + 4)
    assert s["scroll"][1] == 0, s
    app.key("f3")
    expect_sel(app, DOC, plans[1], plans[1] + 4)
    app.key("shift+f3")
    expect_sel(app, DOC, plans[0] + 4, plans[0])
    m = mark(app)
    app.key("primary+f")
    assert "restored=true" in last_line(app, "FIND open=0", m)
    s = expect_sel(app, DOC, end, end - 4)
    assert s["scroll"] == saved["scroll"], (s, saved)
    app.wait(lambda l: l == f"SELECTION id={DOC} anchor={end} caret={end - 4}", m)
    passed.append("find")

    # revision
    app.key("primary+f")
    app.key("f3")
    m = mark(app)
    app.key("primary+h")
    last_line(app, "FIND replaced=1 version=2", m)
    app.key("primary+f")
    expect_sel(app, DOC, end - 1, end - 4)
    passed.append("revision")

    # done
    app.key("primary+f")
    app.key("f3")
    app.click_role("find.done")
    expect_sel(app, DOC, end - 1, end - 4)
    passed.append("done")

    # ime
    app.key("primary+f")
    expect_sel(app, FIND, 4, 4)
    app.send("preedit かな")
    assert app.composing((True, True, FIND)) == (True, True, FIND), app.composing()
    app.key("f3")
    reply = app.driver("raw", json.dumps({"op": "text-select", "id": DOC, "anchor": 0, "caret": 2}), refusal=True)
    assert reply == {"ok": False, "error": "Selection_Refused", "reason": "composing"}, reply
    assert app.composing((True, True, FIND)) == (True, True, FIND), app.composing()
    s = selection(app)
    assert s["id"] == FIND and s["composing"] is True, s
    app.key("escape")
    assert app.composing((False, True, FIND)) == (False, True, FIND), app.composing()
    app.key("primary+f")
    expect_sel(app, DOC, end - 1, end - 4)
    passed.append("ime")

    # driver: byte 4 is inside é (3..5) and byte 10 inside the family emoji (6..24).
    reply = app.driver("raw", json.dumps({"op": "text-select", "id": DOC, "anchor": 10, "caret": 4}))
    assert (reply["id"], reply["anchor"], reply["caret"]) == (DOC, 24, 3), reply
    expect_sel(app, DOC, 24, 3)
    reply = app.driver("raw", json.dumps({"op": "text-select", "id": DONE, "anchor": 0, "caret": 1}), refusal=True)
    assert reply["reason"] == "not_editable", reply
    expect_sel(app, DOC, 24, 3)
    passed.append("driver")


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "default")
    env = dict(os.environ)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    passed = []
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / f"find-bar{EXE}"
        client = Path(tmp) / f"dagda-client{EXE}"
        for pkg, out in (("find-bar", binary), ("dagda-client", client)):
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
