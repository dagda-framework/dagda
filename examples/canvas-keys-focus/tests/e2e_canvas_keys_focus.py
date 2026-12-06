#!/usr/bin/env python3
"""End-to-end acceptance tests for issues #111 and #112.

Verifies on headless SDL backends (dummy and offscreen):
  1. Up and Down (plain, Shift, repeat) reach App.on_key when no field is focused.
  2. Delete reaches App.on_key once on a selected graphic.
  3. Single-line and multiline editable fields own Up, Down, and Delete (multiline
     moves the caret between lines; Delete edits text; on_key never fires).
  4. Open menus and active IME compositions retain precedence over Up, Down, Delete.
  5. Clicking into an editable field clears a selected box's outline in the very
     next frame via App.on_text_selection while preserving caret and IME preedit,
     with no extra rebuilds when focus does not change; clicking empty space
     reports focus loss.
"""

import json
import os
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(os.environ["DAGDA_REPO"]).resolve() if os.environ.get("DAGDA_REPO") else Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
PRIMARY_MOD = "cmd" if sys.platform == "darwin" else "ctrl"


class Window:
    def __init__(self, binary, client):
        self.client = client
        self.tmpdir = Path(tempfile.mkdtemp(prefix="dagda-ckf-sock-"))
        self.socket = self.tmpdir / "ckf.sock"
        self.proc = None
        self.fd = None
        self.buf = bytearray()
        args = [str(binary), "--size", "640x360", "--control-stdin", "--socket", str(self.socket)]
        try:
            self.proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            self.fd = self.proc.stdout.fileno()
            self._wait_ready()
        except BaseException:
            self.close()
            raise

    def _read_line(self, timeout=5.0):
        deadline = time.monotonic() + timeout
        while True:
            nl = self.buf.find(b"\n")
            if nl >= 0:
                raw = bytes(self.buf[:nl])
                del self.buf[: nl + 1]
                return raw.decode("utf-8", errors="replace").rstrip("\r")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"no complete line within {timeout}s; partial {bytes(self.buf)!r}")
            r, _, _ = select.select([self.fd], [], [], remaining)
            if r:
                chunk = os.read(self.fd, 4096)
                if not chunk:
                    raise EOFError("the window exited")
                self.buf.extend(chunk)

    def _wait_ready(self):
        deadline = time.monotonic() + 10.0
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("timed out waiting for READY")
            line = self._read_line(timeout=remaining)
            if line == "READY":
                return
            if line.startswith("CONTROL_ERR"):
                raise RuntimeError(f"host refused control command: {line}")

    def send(self, cmd):
        self.proc.stdin.write((cmd + "\n").encode("utf-8"))
        self.proc.stdin.flush()

    def settle(self):
        self.send("window-info")
        while True:
            line = self._read_line(timeout=5.0)
            if line.startswith("CONTROL_ERR"):
                raise RuntimeError(f"host refused control command: {line}")
            if line.startswith("CONTROL_") and "window-info" in line:
                return

    def inspect(self):
        out = subprocess.check_output([str(self.client), str(self.socket), "inspect"], text=True, timeout=10)
        return json.loads(out)

    def invoke(self, role, action="activate"):
        el = self.find(role)
        assert el is not None, f"role {role!r} not found"
        out = subprocess.check_output(
            [str(self.client), str(self.socket), "invoke", str(el["id"]), action],
            text=True,
            timeout=10,
        )
        reply = json.loads(out)
        assert reply.get("ok"), reply
        return reply

    def find(self, role):
        for el in self.inspect().get("elements", []):
            if el.get("role") == role:
                return el
        return None

    def click(self, role):
        el = self.find(role)
        assert el is not None, f"role {role!r} not found"
        b = el["bounds"]
        self.send(f"click {int(b['x'] + b['width'] / 2)} {int(b['y'] + b['height'] / 2)}")
        self.settle()

    def status(self):
        el = self.find("app.status")
        assert el is not None
        m = re.fullmatch(
            r"y=(-?\d+) sel=(\d+) del=(\d+) keys=(\d+) builds=(\d+) focus=(\d+):(\d+) last=(\S+)",
            el["text"],
        )
        assert m, f"unexpected status: {el['text']!r}"
        return {
            "y": int(m.group(1)),
            "sel": int(m.group(2)),
            "del": int(m.group(3)),
            "keys": int(m.group(4)),
            "builds": int(m.group(5)),
            "focus_active": int(m.group(6)),
            "focus_id": int(m.group(7)),
            "last": m.group(8),
        }

    def close(self):
        if self.proc is not None:
            if self.proc.poll() is None:
                try:
                    self.proc.terminate()
                    self.proc.wait(timeout=3)
                except Exception:
                    self.proc.kill()
                    self.proc.wait(timeout=3)
            if self.proc.stdin is not None:
                self.proc.stdin.close()
            if self.proc.stdout is not None:
                self.proc.stdout.close()
        shutil.rmtree(self.tmpdir, ignore_errors=True)


def run_all(binary, client):
    # Scenario 1: Up/Down with modifiers & repeat + Delete on selected box.
    w = Window(binary, client)
    try:
        for cmd, want_y, want_last in [
            ("key up", -1, "up"),
            ("key shift+up", -11, "shift_up"),
            ("key down", -10, "down"),
            ("key shift+down", 0, "shift_down"),
            ("key up+repeat", -1, "up_rep"),
            ("key down+repeat", 0, "down_rep"),
        ]:
            w.send(cmd)
            w.settle()
            st = w.status()
            assert st["y"] == want_y and st["last"] == want_last, (cmd, st)

        # Select box A -> outline appears; Delete fires once and removes outline.
        w.click("box.a")
        assert w.find("box.outline") is not None
        keys_before = w.status()["keys"]
        w.send("key delete")
        w.settle()
        st = w.status()
        assert st["del"] == 1 and st["sel"] == 0 and st["keys"] == keys_before + 1, st
        assert w.find("box.outline") is None
        print("PASS: Up/Down (plain, Shift, repeat) and Delete on selected box")
    finally:
        w.close()

    # Scenario 2: Single-line and multiline field, menu, and IME precedence.
    w = Window(binary, client)
    try:
        # Open menu retains precedence over Up, Down, Delete.
        w.send("key f10")
        w.settle()
        for k in ("up", "down", "delete"):
            w.send(f"key {k}")
            w.settle()
        assert w.status()["keys"] == 0, w.status()
        w.send("key escape")
        w.settle()

        # Single-line field owns Up, Down, Delete; Delete edits text.
        w.click("field.single")
        for cmd in (f"key {PRIMARY_MOD}+a", "key left", "key right", "key up", "key down", "key shift+up", "key delete"):
            w.send(cmd)
            w.settle()
        assert w.find("field.single")["text"] == "acd", w.find("field.single")
        assert w.status()["keys"] == 0, w.status()

        # Active IME preedit retains precedence over Up, Down, Delete.
        w.send("preedit 하")
        w.settle()
        for k in ("up", "down", "delete"):
            w.send(f"key {k}")
            w.settle()
        assert w.status()["keys"] == 0, w.status()
        w.send("text 한")
        w.settle()
        assert w.find("field.single")["text"] == "a한cd", w.find("field.single")

        # Multiline field moves caret between lines on Down/Up and edits on Delete, never calling on_key.
        w.click("field.multi")
        for cmd in (f"key {PRIMARY_MOD}+a", "key left", "key right", "key right", "key down", "text X", "key up", "text Y", "key delete"):
            w.send(cmd)
            w.settle()
        multi_text = w.find("field.multi")["text"]
        assert "X" in multi_text.split("\n")[1], f"Down did not reach line 2: {multi_text!r}"
        assert "Y" in multi_text.split("\n")[0], f"Up did not return to line 1: {multi_text!r}"
        assert w.status()["keys"] == 0, w.status()
        print("PASS: Single-line, multiline, menu, and IME precedence for Up/Down/Delete")
    finally:
        w.close()

    # Scenario 3: Clicking into field B clears box A's outline in the next frame,
    # preserves B's caret and preedit, avoids extra rebuilds, and reports blur to empty space.
    w = Window(binary, client)
    try:
        w.click("box.a")
        assert w.find("box.outline") is not None
        assert w.status()["sel"] == 1

        # Click into field.single: next frame omits box.outline immediately.
        w.click("field.single")
        assert w.find("box.outline") is None
        st = w.status()
        assert st["sel"] == 0 and st["focus_active"] == 1 and st["focus_id"] == 10, st

        # Caret movement & IME preedit inside field.single survive without extra rebuilds.
        builds_before = st["builds"]
        for cmd in ("key left", "preedit 가"):
            w.send(cmd)
            w.settle()
        assert w.status()["builds"] == builds_before, (builds_before, w.status())
        w.send("text 나")
        w.settle()
        assert "나" in w.find("field.single")["text"], w.find("field.single")

        # Clicking empty space reports focus loss (focus_active == 0).
        w.send("click 610 340")
        w.settle()
        st = w.status()
        assert st["focus_active"] == 0 and st["focus_id"] == 0, st
        print("PASS: Selection observer clears box outline on focus move and reports focus loss")
    finally:
        w.close()

    # Scenario 4: Tab from selected box into an editable field clears box.outline
    # in the very next inspected frame and places focus/caret in field.single.
    w = Window(binary, client)
    try:
        w.click("box.a")
        assert w.find("box.outline") is not None
        assert w.status()["sel"] == 1

        w.send("key tab")
        w.settle()
        assert w.find("box.outline") is None
        st = w.status()
        assert st["sel"] == 0 and st["focus_active"] == 1 and st["focus_id"] == 10, st
        w.send("text M")
        w.settle()
        assert w.find("field.single")["text"] == "abcdM", w.find("field.single")
        print("PASS: Tab from selected box into field clears outline in next frame and moves caret")
    finally:
        w.close()

    # Scenario 5: Driver-triggered app restore (dagda.Action only offers .Activate;
    # direct driver focus on a label is intentionally unsupported, so driver focus
    # moves go through an app command calling restore_text_focus).
    w = Window(binary, client)
    try:
        # Focus field.single and place caret at ab|cd.
        w.click("field.single")
        for cmd in (f"key {PRIMARY_MOD}+a", "key left", "key right", "key right"):
            w.send(cmd)
            w.settle()

        # Click box.a: field.single blurs (saving caret at ab|cd) and box.outline appears.
        w.click("box.a")
        assert w.find("box.outline") is not None
        st = w.status()
        assert st["sel"] == 1 and st["focus_active"] == 0, st

        # Driver invokes cmd.restore -> App.handle calls restore_text_focus(SINGLE_ID).
        # The very next inspected frame omits box.outline and restores field.single at ab|cd.
        w.invoke("cmd.restore", "activate")
        assert w.find("box.outline") is None
        st = w.status()
        assert st["sel"] == 0 and st["focus_active"] == 1 and st["focus_id"] == 10, st
        w.send("text Z")
        w.settle()
        assert w.find("field.single")["text"] == "abZcd", w.find("field.single")
        print("PASS: Driver-triggered restore_text_focus clears outline in next frame and restores caret")
    finally:
        w.close()


def main():
    tmpdir = Path(tempfile.mkdtemp(prefix="dagda-ckf-build-"))
    try:
        binary = tmpdir / "canvas-keys-focus"
        client = tmpdir / "dagda-client"
        subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"])
        subprocess.check_call([ODIN, "build", str(ROOT / "examples" / "dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client}"])
        run_all(binary, client)
        print("ALL CANVAS-KEYS-FOCUS SCENARIOS PASSED")
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


if __name__ == "__main__":
    main()
