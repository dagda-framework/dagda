#!/usr/bin/env python3
"""Bounded process and pixel acceptance test for examples/command-palette (#246).

On SDL_VIDEODRIVER=dummy or offscreen, through real --control-stdin input
and a separate dagda-client process:
  - Primary+Shift+P opens the palette from the focused notes field; typing
    filters; Enter runs the action with source Palette; the field keeps its
    text and focus; the recent action leads next time;
  - the palette and its highlight paint in the dark and light chrome;
  - an IME composition owns the keys: in the search field (preedit shown,
    Enter does not run, the driver is refused) and in the notes field (the
    binding does not open it, the driver is refused);
  - ":3" runs slide.go with arg 3; a disabled action shows its reason and
    the driver cannot run it;
  - "?" in the outline opens the shortcut sheet, grouped, with the sequence
    and the Primary+S conflict marked; a user keymap edit shows live;
  - an inspect-only driver token reads the palette but cannot change it.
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

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
DECODE_PNG = runpy.run_path(str(ROOT / "examples/label-style/tests/e2e_label_style.py"))["decode_png_rgb"]

NOTES = (300, 68)
SLIDE_1 = (100, 67)
# Palette geometry: below the 32 px menu bar + 24; field 40 high; rows of 30.
FIRST_ROW_Y = 32 + 24 + 8 + 40 + 8
DARK_HIGHLIGHT, DARK_POPUP = (58, 118, 212), (30, 35, 46)
LIGHT_HIGHLIGHT, LIGHT_POPUP = (214, 228, 252), (255, 255, 255)

# Primary is Cmd on macOS and Ctrl elsewhere, in the labels the sheet shows.
# KeyTip hints open with an Alt tap on Linux and Windows, and with Ctrl+F2
# on macOS, where Option keeps its typing role (#369).
MACOS = sys.platform == "darwin"
PRIMARY = "Cmd" if MACOS else "Ctrl"
ALT = "Option" if MACOS else "Alt"
HINTS_KEY = "key ctrl+f2" if MACOS else "key alt"


def pixel(path, x, y):
    w, _, px = DECODE_PNG(Path(path))
    off = (y * w + x) * 3
    return (px[off], px[off + 1], px[off + 2])


class LineReader:
    def __init__(self, stream):
        self.fd = stream.fileno()
        self.buf = bytearray()

    def read_line(self, timeout=5.0):
        deadline = time.monotonic() + timeout
        while True:
            nl = self.buf.find(b"\n")
            if nl >= 0:
                raw = bytes(self.buf[:nl])
                del self.buf[:nl + 1]
                return raw.decode("utf-8", errors="replace").rstrip("\r")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"timed out waiting for line; partial={bytes(self.buf)!r}")
            r, _, _ = select.select([self.fd], [], [], min(0.2, remaining))
            if r:
                chunk = os.read(self.fd, 4096)
                if not chunk:
                    raise EOFError("window exited")
                self.buf.extend(chunk)


def client(client_bin, sock, *args, token=None):
    cmd = [str(client_bin)]
    if token:
        cmd += ["--token-file", str(token)]
    res = subprocess.run(cmd + [str(sock), *args], capture_output=True, encoding="utf-8", timeout=5.0)
    return json.loads(res.stdout)


class App:
    def __init__(self, app_bin, client_bin, tmp, driver_name, extra=()):
        self.client_bin = client_bin
        self.sock = tmp / "app.sock"
        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = driver_name
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        self.proc = subprocess.Popen([str(app_bin), "--socket", str(self.sock), "--control-stdin", *extra],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.reader = LineReader(self.proc.stdout)
        self.events = []
        self.tmp = tmp
        self.shots = 0
        while self.reader.read_line() != "READY":
            pass
        deadline = time.monotonic() + 5.0
        while not self.sock.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        assert self.sock.exists(), f"socket not created at {self.sock}"
        self.settle()

    def note(self, line):
        if line.startswith("CONTROL_ERR"):
            raise AssertionError(f"host refused control command: {line}")
        if line.startswith("CONTROL_OK"):
            return True
        if line.startswith("ACTION "):
            name, arg, source, origin = line.split()[1:5]
            self.events.append((name, arg, source, origin))
        return False

    def settle(self):
        self.proc.stdin.write(b"window-info\n")
        self.proc.stdin.flush()
        while True:
            line = self.reader.read_line()
            if self.note(line) and "window-info" in line:
                return

    def send(self, *batch):
        self.proc.stdin.write("".join(line + "\n" for line in batch).encode("utf-8"))
        self.proc.stdin.flush()
        seen = 0
        while seen < len(batch):
            if self.note(self.reader.read_line()):
                seen += 1
        self.settle()

    def op(self, obj, token=None):
        self.settle()
        out = client(self.client_bin, self.sock, "raw", json.dumps(obj), token=token)
        self.settle()
        return out

    def palette(self):
        return self.op({"op": "palette"})

    def els(self):
        self.settle()
        return {e["role"]: e for e in client(self.client_bin, self.sock, "inspect")["elements"]}

    def shot(self):
        self.shots += 1
        path = self.tmp / f"shot{self.shots}.png"
        self.send(f"screenshot {path}")
        return path

    def quit(self):
        self.proc.stdin.write(b"quit\n")
        self.proc.stdin.flush()
        _, err = self.proc.communicate(timeout=5.0)
        assert self.proc.returncode == 0, f"exited {self.proc.returncode}: {err.decode('utf-8', errors='replace')!r}"

    def kill(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait(timeout=3.0)


def rows(state, kind="action"):
    return [r for r in state["rows"] if r["kind"] == kind]


def run_e2e(app_bin, client_bin, driver_name):
    with tempfile.TemporaryDirectory(prefix="dagda-palette-e2e-") as tmp:
        tmp = Path(tmp)
        user_keymap = tmp / "user.json"
        app = App(app_bin, client_bin, tmp, driver_name, ["--user-keymap", str(user_keymap)])
        try:
            assert app.palette()["surface"] == "closed"

            # 1. From the notes field: open, filter, run; the field keeps focus and text.
            app.send(f"click {NOTES[0]} {NOTES[1]}", "key primary+shift+p")
            st = app.palette()
            assert st["surface"] == "commands" and st["highlight"] == 0, st
            focus = app.op({"op": "focus"})
            assert any(p["id"] == 30 for p in focus["path"]), focus
            app.send("text add sl")
            st = app.palette()
            assert st["query"] == "add sl" and rows(st)[0]["action"] == "slide.add", st
            assert rows(st)[0]["keys"] == f"{PRIMARY}+K {PRIMARY}+A" and rows(st)[0]["chord"], rows(st)[0]

            # Pixels: the highlighted first row and the panel, dark chrome.
            p = app.shot()
            assert pixel(p, 560, FIRST_ROW_Y + 3) == DARK_HIGHLIGHT, pixel(p, 560, FIRST_ROW_Y + 3)
            assert pixel(p, 24, 70) == DARK_POPUP, pixel(p, 24, 70)

            app.send("key enter")
            assert app.events[-1] == ("slide.add", "-", "Palette", "Local"), app.events
            assert app.palette()["surface"] == "closed"
            e = app.els()
            assert e["editor.notes"]["text"] == "Speaker notes", e["editor.notes"]
            assert e["deck.status"]["text"].startswith("slide=1 of 5"), e["deck.status"]
            focus = app.op({"op": "focus"})
            assert any(p["id"] == 30 for p in focus["path"]), focus

            # 2. Recent first; light chrome.
            app.send("appearance scheme=light", "key primary+shift+p")
            st = app.palette()
            assert rows(st)[0]["action"] == "slide.add" and rows(st)[0]["recent"], rows(st)[0]
            p = app.shot()
            assert pixel(p, 560, FIRST_ROW_Y + 3) == LIGHT_HIGHLIGHT, pixel(p, 560, FIRST_ROW_Y + 3)
            assert pixel(p, 24, 70) == LIGHT_POPUP, pixel(p, 24, 70)
            app.send("appearance scheme=dark")

            # 3. IME in the search field owns its keys; the driver is refused.
            app.send("preedit すら")
            assert app.palette()["preedit"] == "すら"
            app.send("key enter", "key escape")
            st = app.palette()
            assert st["surface"] == "commands" and len(app.events) == 1, (st, app.events)
            assert app.op({"op": "palette-set", "run": True}) == {"ok": False, "error": "Composing"}
            assert app.op({"op": "palette-set", "surface": "closed"}) == {"ok": False, "error": "Composing"}
            app.send("preedit ", "text スライド")
            st = app.palette()
            assert st["query"] == "スライド" and st["preedit"] == "", st
            app.send("key escape")
            assert app.palette()["surface"] == "closed"
            assert len(app.events) == 1

            # 4. IME in the notes field: the binding does not open, the driver is refused.
            app.send(f"click {NOTES[0]} {NOTES[1]}", "preedit か", "key primary+shift+p")
            assert app.palette()["surface"] == "closed"
            assert app.op({"op": "palette-set", "surface": "commands"}) == {"ok": False, "error": "Composing"}
            app.send("preedit ")

            # 5. A mode row with its arg, run by the driver.
            st = app.op({"op": "palette-set", "surface": "commands", "query": ":3", "run": True})
            assert st["ran"] == {"action": "slide.go", "arg": "3"} and st["surface"] == "closed", st
            assert app.events[-1] == ("slide.go", "3", "Palette", "Driver"), app.events

            # 6. Disabled with its reason once one slide is left.
            for _ in range(4):
                assert client(client_bin, app.sock, "raw", '{"op":"perform","action":"slide.delete"}')["ok"]
            st = app.op({"op": "palette-set", "surface": "commands", "query": "delete"})
            d = [r for r in rows(st) if r["action"] == "slide.delete"][0]
            assert d["enabled"] is False and d["reason"] == "A deck needs one slide", d
            assert app.op({"op": "palette-set", "run": st["rows"].index(d)}) == {"ok": False, "error": "Row_Disabled"}
            app.send("key escape")

            # 7. "?" on a slide opens the sheet: groups, sequence, conflict.
            app.send(f"click {SLIDE_1[0]} {SLIDE_1[1]}", "key shift+slash")
            st = app.palette()
            assert st["surface"] == "keymap", st
            groups = [r["label"] for r in st["rows"] if r["kind"] == "group"]
            assert groups == ["Slide", "File", "Help"], groups
            by = {r["action"]: r for r in rows(st)}
            assert by["slide.next"]["keys"] == "Down" and by["slide.next"]["group"] == "Slide"
            assert by["slide.add"]["chord"] and by["slide.add"]["keys"] == f"{PRIMARY}+K {PRIMARY}+A"
            assert by["app.publish"]["conflict"] and by["app.publish"]["keys"] == f"{PRIMARY}+S"
            assert by["dagda.save"]["conflict"] and by["dagda.save"]["detail"] == f"{PRIMARY}+S runs Publish", by["dagda.save"]
            assert by["dagda.show_palette"]["keys"] == f"{PRIMARY}+Shift+P" and by["dagda.show_palette"]["group"] == "Help"

            # 8. A user keymap edit shows live in the open sheet.
            user_keymap.write_text(json.dumps({"bindings": [
                {"keys": "down", "action": None, "context": "outline"},
                {"keys": "alt-n", "action": "slide.next", "context": "outline"},
            ]}), encoding="utf-8")
            deadline = time.monotonic() + 5.0
            while True:
                by = {r["action"]: r for r in rows(app.palette())}
                if by["slide.next"]["keys"] == f"{ALT}+N":
                    break
                assert time.monotonic() < deadline, by["slide.next"]
                time.sleep(0.1)
            assert app.palette()["surface"] == "keymap"
            app.send("key escape")
            focus = app.op({"op": "focus"})
            assert any(p["id"] == 11 for p in focus["path"]), focus

            # 8b. KeyTip hints (#245) never come up behind the palette, by
            # Alt or by driver, with or without a composition in its search;
            # opening the palette over hints, by key or driver, ends them.
            def hints():
                return app.op({"op": "hints"})["active"]

            app.send(HINTS_KEY)
            assert hints(), "Alt did not enter hints on a slide"
            app.send("key escape")
            assert not hints()
            app.send("key primary+shift+p")
            for composing in (False, True):
                if composing:
                    app.send("preedit すら")
                app.send(HINTS_KEY)
                assert app.palette()["surface"] == "commands"
                assert not hints(), f"Alt opened hints behind the palette (composing={composing})"
                r = app.op({"op": "hint-type", "open": True})
                assert r["ok"] is False and not hints(), r
                r = app.op({"op": "hint-type", "open": True, "keys": "s"})
                assert r["ok"] is False and not hints(), r
            app.send("preedit ", "key escape")
            assert app.palette()["surface"] == "closed"
            app.send(HINTS_KEY)
            assert hints()
            app.send("key primary+shift+p")
            assert app.palette()["surface"] == "commands" and not hints()
            app.send("key escape")
            assert not hints(), "hints came back when the palette closed"
            app.send(HINTS_KEY)
            assert hints()
            st = app.op({"op": "palette-set", "surface": "commands"})
            assert st["surface"] == "commands" and not hints(), st
            app.send("key escape")
            assert not hints()
            app.quit()
        finally:
            app.kill()

        # 9. An inspect-only token reads the palette but cannot open or run it.
        token = tmp / "launch.token"
        app = App(app_bin, client_bin, tmp, driver_name, ["--auth-token-file", str(token)])
        try:
            deadline = time.monotonic() + 5.0
            while not token.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            st = app.op({"op": "palette"}, token=token)
            assert st["ok"] and st["surface"] == "closed", st
            for req in ({"op": "palette-set", "surface": "commands"}, {"op": "palette-set", "run": True}):
                assert app.op(req, token=token) == {"ok": False, "error": "Permission_Denied"}, req
            assert app.op({"op": "palette"}, token=token)["surface"] == "closed"
            app.quit()
        finally:
            app.kill()


def main():
    driver_name = os.environ.get("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-palette-build-") as build_dir:
        app_bin = Path(build_dir) / "command-palette"
        client_bin = Path(build_dir) / "dagda-client"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{app_bin}"], check=True)
        subprocess.run([ODIN, "build", str(ROOT / "examples" / "dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client_bin}"], check=True)
        run_e2e(app_bin, client_bin, driver_name)
    print(f"PASS [{driver_name}]: command palette and shortcut sheet: keys, IME, modes, pixels, live keymap, KeyTips, driver permissions")


if __name__ == "__main__":
    main()
