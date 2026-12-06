#!/usr/bin/env python3
"""Process acceptance for App.on_text_selection (examples/selection-observer).

Drives the example through --control-stdin (real SDL event dispatch) and reads
it back through dagda-client. The observer prints a SELECTION line and returns
true, so the toolbar status label repaints; inspect reads that label.

  drag       Drag backward from the end of "Sales grew 20%" to the start of
             "grew": field 0 reports anchor 14, caret 6, with no commit.
  toolbar    Bold keeps text focus: its command sees 14/6 and no new
             notification follows.
  refresh    Two unchanged rebuilds through the driver: no notification.
  keyboard   Shift+Left/Right and plain Right/Left move only the selection.
  preedit    IME text is reported separately; committing it moves the caret.
  blur       Done blurs: one inactive notification.
  removal    Removing the focused field: one inactive notification, nothing on
             later rebuilds or when the field returns.
  pipelined  Remove and inspect in one socket write: the inspect already sees
             the cleared selection and the repainted toolbar.
  switch     Clicking the other field reports field 1 directly.

Every SELECTION line differs from the one before it.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/selection-observer/tests/e2e_selection_observer.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/selection-observer/tests/e2e_selection_observer.py
"""

import json
import os
import select
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
TIMEOUT = 5.0
FIELD_Y = 80
REFRESH, REMOVE = 5, 6


class Window:
    def __init__(self, binary, client, env, tmp):
        self.client = client
        self.sock = Path(tmp) / "sel.sock"
        self.proc = subprocess.Popen(
            [str(binary), "--size", "640x480", "--control-stdin", "--socket", str(self.sock)],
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

    def send(self, cmd):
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

    def batch(self, *requests):
        """Send several driver requests in ONE socket write and return the
        decoded replies, in order."""
        payload = "".join(json.dumps(r) + "\n" for r in requests).encode()
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(TIMEOUT)
            conn.connect(str(self.sock))
            conn.sendall(payload)
            data = b""
            while data.count(b"\n") < len(requests):
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
        replies = [json.loads(line) for line in data.decode().splitlines()]
        assert len(replies) == len(requests), replies
        return replies

    def status(self):
        """Round trip through the driver (a barrier for injected input) and
        return the toolbar label, repainted by the observer."""
        els = {e["role"]: e for e in self.client_call("inspect")["elements"]}
        # The observer printed before the rebuild that inspect just saw, so
        # its lines are already in the pipe.
        while select.select([self.proc.stdout.fileno()], [], [], 0)[0]:
            self._pump(0)
        return els["toolbar.status"]["text"], els

    def selections(self):
        return [l for l in self.lines if l.startswith("SELECTION ")]

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)


def sel(active, ident, anchor, caret, composing=False, ps=0, pe=0):
    return f"SELECTION {str(active).lower()} {ident} {anchor} {caret} {str(composing).lower()} {ps} {pe}"


def run(binary, client, env, tmp):
    w = Window(binary, client, env, tmp)
    passed = []
    try:
        w.wait(lambda l: l == "READY")
        assert w.status()[0] == "No selection"
        assert w.selections() == []

        # drag: press past the end of the text, then move left while held,
        # searching for the x where the caret lands on byte 6.
        w.send(f"move 590 {FIELD_Y}")
        w.send(f"down 590 {FIELD_Y}")
        assert w.status()[0] == "Caret 14", w.status()[0]
        lo, hi = 40.0, 590.0
        for _ in range(40):
            mid = (lo + hi) / 2
            w.send(f"move {mid:.2f} {FIELD_Y}")
            label = w.status()[0]
            caret = int(label.split("-")[1]) if label.startswith("Selected") else 14
            if caret == 6:
                break
            if caret > 6:
                hi = mid
            else:
                lo = mid
        w.send(f"up {mid:.2f} {FIELD_Y}")
        assert w.status()[0] == "Selected 14-6"
        assert w.selections()[0] == sel(True, 0, 14, 14)
        assert w.selections()[-1] == sel(True, 0, 14, 6), w.selections()[-1]
        assert not any(l.startswith("COMMIT") for l in w.lines)
        passed.append("drag")

        # toolbar: focus-preserving click; the command sees the selection.
        n = len(w.selections())
        start = len(w.lines)
        w.send("click 100 438")
        w.wait(lambda l: l.startswith("BOLD"), start)
        assert w.status()[0] == "Selected 14-6"
        assert [l for l in w.lines[start:] if l.startswith("BOLD")] == ["BOLD 0 14 6"]
        assert len(w.selections()) == n
        passed.append("toolbar")

        # refresh: unchanged rebuilds report nothing.
        for _ in range(2):
            w.client_call("invoke", str(REFRESH), "activate")
        assert w.status()[0] == "Selected 14-6"
        assert len(w.selections()) == n
        passed.append("refresh")

        # keyboard: selection-only changes, no commit.
        for key, want in (("shift+left", (14, 5)), ("shift+right", (14, 6)),
                          ("right", (14, 14)), ("left", (13, 13)), ("shift+home", (13, 0))):
            w.send(f"key {key}")
            w.status()
            assert w.selections()[-1] == sel(True, 0, *want), (key, w.selections()[-1])
        assert not any(l.startswith("COMMIT") for l in w.lines)
        w.send("key end")
        w.status()
        assert w.selections()[-1] == sel(True, 0, 14, 14)
        passed.append("keyboard")

        # preedit: reported apart from the committed caret, in preedit bytes.
        w.send("preedit かな")
        w.status()
        # The control channel marks the whole preedit: runes 0-2, bytes 0-6.
        assert w.selections()[-1] == sel(True, 0, 14, 14, True, 0, 6), w.selections()[-1]
        n = len(w.selections())
        w.send("text かな")
        w.wait(lambda l: l.startswith("COMMIT 0 "))
        w.status()
        assert w.selections()[-1] == sel(True, 0, 20, 20), w.selections()[-1]
        assert len(w.selections()) == n + 1
        passed.append("preedit")

        # blur: one inactive notification.
        n = len(w.selections())
        w.send("click 100 280")
        assert w.status()[0] == "No selection"
        assert w.selections()[n:] == [sel(False, 0, 0, 0)], w.selections()[n:]
        passed.append("blur")

        # removal: focus the headline, then remove it from the frame.
        w.send(f"click 590 {FIELD_Y}")
        assert w.status()[0] == "Caret 20"
        n = len(w.selections())
        w.client_call("invoke", str(REMOVE), "activate")
        assert w.status()[0] == "No selection"
        w.client_call("invoke", str(REFRESH), "activate")
        w.client_call("invoke", str(REMOVE), "activate")  # the field returns, unfocused
        text, els = w.status()
        assert text == "No selection" and "headline" in els
        assert w.selections()[n:] == [sel(False, 0, 0, 0)], w.selections()[n:]
        passed.append("removal")

        # pipelined: Remove and inspect in one socket write. The observer and
        # the toolbar rebuild it asks for run before the inspect is answered.
        w.send(f"click 590 {FIELD_Y}")
        w.send("key shift+left")
        assert w.status()[0] == "Selected 20-17", w.status()[0]
        n = len(w.selections())
        invoked, inspected = w.batch({"op": "invoke", "id": REMOVE, "action": "activate"}, {"op": "inspect"})
        assert invoked.get("ok") is True, invoked
        roles = {e["role"]: e for e in inspected["elements"]}
        assert "headline" not in roles, roles.keys()
        assert roles["toolbar.status"]["text"] == "No selection", roles["toolbar.status"]["text"]
        assert w.status()[0] == "No selection"
        assert w.selections()[n:] == [sel(False, 0, 0, 0)], w.selections()[n:]
        w.client_call("invoke", str(REMOVE), "activate")  # bring the headline back
        passed.append("pipelined")

        # switch: headline, then straight to the notes field (ID 1).
        w.send(f"click 590 {FIELD_Y}")
        assert w.status()[0] == "Caret 20"
        n = len(w.selections())
        w.send("click 590 190")
        assert w.status()[0] == "Caret 5"
        assert w.selections()[n:] == [sel(True, 1, 5, 5)], w.selections()[n:]
        passed.append("switch")

        seen = w.selections()
        assert all(a != b for a, b in zip(seen, seen[1:])), seen
    finally:
        w.close()
    return passed


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-selection-") as tmp:
        binary, client = Path(tmp) / "selection-observer", Path(tmp) / "client"
        for pkg, out in (("examples/selection-observer", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        passed = run(binary, client, env, tmp)
    for name in passed:
        print(f"PASS {env['SDL_VIDEODRIVER']} {name}")
    print(f"{len(passed)}/9 selection observer cases passed on {env['SDL_VIDEODRIVER']}")
    return 0 if len(passed) == 9 else 1


if __name__ == "__main__":
    sys.exit(main())
