#!/usr/bin/env python3
"""Process acceptance for #178 (examples/keymap): named actions, key contexts
and a live user keymap, driven with real injected keys and clicks
(--control-stdin) and read back through the driver's actions op and the
app's status line.

  contexts  With a slide focused, Up and Down move the outline selection; with
            the notes field focused they move the caret and leave the outline
            alone. The Outline menu row shows the binding active for the focus.
  standard  Primary+S still saves through File > Save (now dagda.save).
  sequence  Primary+K Primary+S runs app.show_keymap once.
  rebind    A user keymap file binding outline Move Up to Alt+Up (and
            unbinding Up) is picked up live: Alt+Up moves, Up does not, and
            the menu row and the actions op show the new binding.
  invalid   A broken rewrite is reported and keeps the user bindings.
  driver    perform runs an action with origin Driver; unknown names fail.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/keymap/tests/e2e_keymap.py
    SDL_VIDEODRIVER=offscreen python3 examples/keymap/tests/e2e_keymap.py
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
import runpy

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
MACOS = sys.platform == "darwin"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 10.0
CASES = ["scoped", "context", "contexts", "standard", "sequence", "rebind", "invalid", "driver"]
ALT_UP = "Option+Up" if MACOS else "Alt+Up"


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
        self.client, self.tmp_dir = client, Path(tmp)
        self.socket = Path(tmp) / "keymap.sock"
        self.keymap = Path(tmp) / "user-keymap.json"
        self.err = open(Path(tmp) / "stderr.txt", "wb")
        self.proc = subprocess.Popen([str(binary), "--user-keymap", str(self.keymap), "--driven-clock", "--control-stdin", "--socket", str(self.socket)],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, env=env)
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l == "READY")
        # window-info is answered in the event loop, after server_start binds the socket.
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
        text = self.element("keymap.status")["text"]
        return dict(re.findall(r"(\w+)=(.*?)(?= \w+=|$)", text))

    def click_role(self, role):
        b = self.element(role)["bounds"]
        self.send(f"click {int(b['x'] + b['width'] / 2)} {int(b['y'] + b['height'] / 2)}")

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


    def actions(self):
        reply = self.driver("raw", '{"op":"actions"}')
        assert reply["ok"], reply
        return reply

    def shown(self, action):
        """The shortcut text each control of an action shows right now."""
        for a in self.actions()["actions"]:
            if a["name"] == action:
                return a.get("keys", ""), [c["shown"] for c in a.get("controls", [])]
        raise AssertionError(f"no action {action}")

    def write_keymap(self, text):
        # A different size each time, so a coarse mtime cannot hide a change.
        self.keymap.write_text(text, encoding="utf-8")

    def lines_since(self, start, prefix):
        with self.cond:
            return [l for l in self.lines[start:] if l.startswith(prefix)]

    def mark(self):
        with self.cond:
            return len(self.lines)


def expect_status(app, **want):
    """Direct status assertion (no polling, no sleep)."""
    got = app.status()
    assert all(got.get(k) == v for k, v in want.items()), (got, want)
    return got


REBIND = """{"bindings": [
  {"keys": "alt-up", "action": "outline.move_up", "context": "outline"},
  {"keys": "up", "action": null, "context": "outline"}
]}
"""


def run(app, passed):
    # scoped (#251): Tab/Shift+Tab claimed by the outline-scoped bindings,
    # Ctrl+Enter claimed in the editor and focus moves to the other field.
    app.click_role("outline.slide")  # Intro: selects it and focuses the outline
    path, _ = app.focus()
    assert path == ["outline.slide", "outline"], path
    app.key("tab")
    expect_status(app, selected="Plan", last="deck.cycle_next/Key/Local")
    path, _ = app.focus()
    assert path == ["outline.slide", "outline"], path  # claimed: no traversal
    app.key("tab")
    expect_status(app, selected="Budget")
    app.key("shift+tab")
    app.key("shift+tab")
    expect_status(app, selected="Intro", last="deck.cycle_prev/Key/Local")
    # An open menu keeps precedence over the scoped Tab binding.
    app.send("click 24 16")  # File menu title
    items = [e for e in app.driver("inspect")["elements"] if e["role"] == "file.save" and e["bounds"]["height"] > 0]
    assert items, "File menu did not open"
    app.key("tab")
    expect_status(app, selected="Intro", last="deck.cycle_prev/Key/Local")
    app.key("escape")
    # Ctrl+Enter in the Title field focuses the Body field; typing lands there.
    app.click_role("editor.notes")
    app.key("ctrl+enter")
    expect_status(app, last="editor.next_field/Key/Local")
    path, _ = app.focus()
    assert path == ["editor.body"], path
    app.send("text X")
    assert app.element("editor.body")["text"] == "Body textX", app.element("editor.body")
    assert app.element("editor.notes")["text"] == "Speaker notes"
    # IME composition keeps precedence: Ctrl+Enter does not fire mid-composition.
    app.click_role("editor.notes")
    app.send("preedit \u00e9")
    before = app.status().get("last")
    app.key("ctrl+enter")
    assert app.status().get("last") == before, app.status()
    app.send("text \u00e9")
    assert app.element("editor.notes")["text"] == "Speaker notes\u00e9", app.element("editor.notes")
    # Unclaimed Tab in the editor (no editor Tab binding) still traverses.
    app.click_role("editor.body")
    before = app.status().get("last")
    app.key("tab")
    assert app.status().get("last") == before, app.status()
    path, _ = app.focus()
    assert path != ["editor.body"], path
    passed.append("scoped")
    # context (#252): the mapped rows on a slide's context menu (their own
    # IDs, distinct from the menu-bar rows) render their active bindings,
    # including the arg binding Ctrl+1, and opening the menu does not claim
    # the binding a second time. A user-keymap edit visibly changes one
    # hint and removes the other.
    Shot = runpy.run_path(str(ROOT / "examples/label-style/tests/e2e_label_style.py"))["Shot"]
    app.click_role("outline.slide")  # Intro
    b = app.element("outline.slide")["bounds"]
    cx, cy = int(b['x'] + b['width'] / 2), int(b['y'] + b['height'] / 2)

    def open_ctx(png_name):
        app.send(f"right-click {cx} {cy}")
        items = {e["id"]: e for e in app.driver("inspect")["elements"]
                 if e["bounds"]["height"] > 0 and e["id"] in (106, 107, 105)}
        assert set(items) == {106, 107, 105}, items.keys()
        png = app.tmp_dir / png_name
        subprocess.run([str(app.client), str(app.socket), "capture", "--out", str(png)],
                       capture_output=True, timeout=TIMEOUT, check=True)
        return items, Shot(png, 1)

    def hint_pixels(shot, row):
        x0, x1 = int(row["x"] + row["width"] - 78), int(row["x"] + row["width"] - 6)
        y0, y1 = int(row["y"] + 4), int(row["y"] + row["height"] - 4)
        colors = [shot.at(x, y) for y in range(y0, y1) for x in range(x0, x1)]
        bg = max(set(colors), key=colors.count)
        return sum(1 for c in colors if c != bg), colors

    items, shot = open_ctx("context.png")
    for row_id in (107, 105):  # Move Down (Down) and Go to First Slide (Ctrl+1, with arg)
        n, _ = hint_pixels(shot, items[row_id]["bounds"])
        assert n > 8, row_id
    _, up_colors_before = hint_pixels(shot, items[106]["bounds"])
    app.key("escape")

    m = app.mark()
    app.write_keymap("""{"bindings": [
      {"keys": "alt-up", "action": "outline.move_up", "context": "outline"},
      {"keys": "up", "action": null, "context": "outline"},
      {"keys": "down", "action": null, "context": "outline"}
    ]}
""")
    app.driver("clock", "+250")
    app.wait(lambda l: l == "KEYMAP ok User", m)
    items2, shot2 = open_ctx("context2.png")
    n, _ = hint_pixels(shot2, items2[107]["bounds"])
    assert n <= 8, f"Move Down hint should disappear when Down is unbound, got {n} hint pixels"
    _, up_colors_after = hint_pixels(shot2, items2[106]["bounds"])
    diff = sum(1 for a, bb in zip(up_colors_before, up_colors_after) if a != bb)
    assert diff > 10, f"Move Up hint should visibly change to Alt+Up, only {diff} pixels differ"
    app.key("escape")

    m = app.mark()
    app.write_keymap('{"bindings": []}   \n')
    app.driver("clock", "+250")
    app.wait(lambda l: l == "KEYMAP ok User", m)
    app.key("down")  # the binding fires exactly once after the menu closes
    expect_status(app, selected="Plan", last="outline.move_down/Key/Local")
    passed.append("context")


    # contexts
    app.click_role("outline.slide")  # Intro: selects it and focuses the outline
    path = [e["role"] for e in app.driver("raw", '{"op":"focus"}')["path"]]
    assert path == ["outline.slide", "outline"], path
    assert app.actions()["contexts"] == ["outline"]
    app.key("down")
    expect_status(app, selected="Plan", last="outline.move_down/Key/Local")
    app.key("down")
    expect_status(app, selected="Budget")
    app.key("up")
    expect_status(app, selected="Plan")
    assert app.shown("outline.move_up") == ("Up", ["Up", "Up"]), app.shown("outline.move_up")
    # The Next button performs move_down and its tooltip shows Down.
    assert app.shown("outline.move_down") == ("Down", ["Down", "Down", "Down"]), app.shown("outline.move_down")
    # Clicking the mapped Next button performs outline.move_down.
    app.click_role("toolbar.next")
    expect_status(app, selected="Budget", last="outline.move_down/Control/Local")
    app.click_role("outline.slide")  # Intro
    app.key("down")
    expect_status(app, selected="Plan")
    app.click_role("editor.notes")
    assert app.actions()["contexts"] == ["editor"]
    app.key("down")
    app.key("up")
    expect_status(app, selected="Plan")
    # Outside the outline the binding is not active, so the row shows none.
    assert app.shown("outline.move_up")[1] == ["", ""], app.shown("outline.move_up")
    passed.append("contexts")

    # standard
    m = app.mark()
    app.key("primary+s")
    app.wait(lambda l: l == "SAVED", m)
    expect_status(app, saved="1")
    passed.append("standard")

    # sequence: also verify pending sequence expires deterministically on clock settle.
    app.key("primary+k")
    c_pend = app.driver("clock", "now")
    assert c_pend["driven"] is True and c_pend["pending_sequence"] is True, c_pend
    c_set = app.driver("clock", "settle")
    assert c_set["settled"] is True and c_set["pending_sequence"] is False, c_set
    expect_status(app, shown="0")
    app.key("primary+k")
    expect_status(app, shown="0")
    app.key("primary+s")
    expect_status(app, shown="1", saved="1", last="app.show_keymap/Key/Local")
    passed.append("sequence")

    # rebind
    m = app.mark()
    app.write_keymap(REBIND)
    app.driver("clock", "+250")
    app.wait(lambda l: l == "KEYMAP ok User", m)
    app.click_role("outline.slide")  # Intro
    expect_status(app, selected="Intro")
    app.key("down")
    expect_status(app, selected="Plan")
    app.key("up")  # unbound in the outline now: nothing runs
    expect_status(app, selected="Plan", last="outline.move_down/Key/Local")
    app.key("alt+up")
    expect_status(app, selected="Intro", last="outline.move_up/Key/Local")
    app.key("down")
    app.key("up")
    expect_status(app, selected="Plan")
    assert app.shown("outline.move_up") == (ALT_UP, [ALT_UP, ALT_UP]), app.shown("outline.move_up")
    binds = [a for a in app.actions()["actions"] if a["name"] == "outline.move_up"][0]["bindings"]
    assert {(b["keys"], b["layer"], b["active"]) for b in binds} >= {(ALT_UP, "user", True)}, binds
    passed.append("rebind")

    # invalid
    m = app.mark()
    app.write_keymap('{"bindings": [{"keys": "hyper-q", "action": "outline.move_up"}]}  ')
    app.driver("clock", "+250")
    line = app.wait(lambda l: l.startswith("KEYMAP error User"), m)
    assert " 0 " in line, line
    app.key("alt+up")
    expect_status(app, selected="Intro")
    assert app.shown("outline.move_up") == (ALT_UP, [ALT_UP, ALT_UP]), app.shown("outline.move_up")
    passed.append("invalid")

    # driver
    m = app.mark()
    reply = app.driver("raw", '{"op":"perform","action":"outline.move_down"}')
    assert reply["ok"], reply
    app.wait(lambda l: l == "ACTION outline.move_down Name Driver", m)
    expect_status(app, selected="Plan", last="outline.move_down/Name/Driver")
    out = subprocess.run([str(app.client), str(app.socket), "raw", '{"op":"perform","action":"nope"}'],
                         capture_output=True, timeout=TIMEOUT, encoding="utf-8")
    assert "Unknown_Action" in out.stdout + out.stderr, (out.stdout, out.stderr)
    passed.append("driver")


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "default")
    env = dict(os.environ)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    passed = []
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / f"keymap{EXE}"
        client = Path(tmp) / f"dagda-client{EXE}"
        for pkg, out in (("keymap", binary), ("dagda-client", client)):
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
