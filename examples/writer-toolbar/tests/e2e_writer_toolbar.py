#!/usr/bin/env python3
"""Acceptance test for examples/writer-toolbar.

Drives the real app through --control-stdin (pointer and keyboard input) and
its driver socket (dagda-client inspect/invoke), and reads the app-owned
model from the "MODEL <describe>" lines it prints whenever the model changes
(see model.odin's describe for the notation). The status bar's
"writer.status.selection" label reports the document selection the toolbar
acts on.

  bold-pointer   Select "This memo" with the keyboard, click Bold: one
                 transaction, the selection and text focus survive (a
                 following Shift+Right extends the same selection).
  mixed          Extend over plain text: Bold reads Mixed; the menu item
                 is unchecked.
  bold-shortcut  Ctrl+B makes the mixed range bold, Ctrl+I italic.
  bold-driver    invoke Underline and Bold from the driver (origin driver).
  undo           Ctrl+Z, the toolbar Undo button and a driver Redo walk the
                 formatting history; the selection is untouched.
  font-pointer   Open the Font list with a click and click DejaVu Serif.
  size           Pick 18 from the driver, then type 22 + Enter in the size
                 field: focus and the selection return to the document.
  style          Paragraph style Heading 2 by pointer, Quote by driver; a
                 selection across two paragraph styles reads "Mixed".
  align          Center by pointer, Right by driver, Left by menu shortcut
                 free path (menu item invoke); Justify is disabled.
  color          Text colour and highlight swatches from the driver.
  narrow         At 560 wide the toolbar leaves out what does not fit and
                 the More list offers it: Center via More, pointer and driver.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/writer-toolbar/tests/e2e_writer_toolbar.py
"""

import json
import os
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
TIMEOUT = 6.0

# Paragraph 2 of the sample page starts after the heading and an empty
# paragraph.
P2 = len("Quarterly Planning Notes\n\n")


class App:
    def __init__(self, binary, client, env, tmp, size, name):
        self.client = client
        self.sock = Path(tmp) / f"{name}.sock"
        self.proc = subprocess.Popen(
            [str(binary), "--theme", "light", "--size", size, "--control-stdin", "--socket", str(self.sock)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.buf, self.lines = bytearray(), []
        self.wait_line(lambda l: l == "READY")

    def _pump(self, wait):
        ready, _, _ = select.select([self.proc.stdout.fileno()], [], [], max(0.0, wait))
        if ready:
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                raise EOFError(f"app exited: {self.proc.stderr.read().decode(errors='replace')}")
            self.buf.extend(chunk)
            while (nl := self.buf.find(b"\n")) >= 0:
                self.lines.append(self.buf[:nl].decode())
                del self.buf[: nl + 1]

    def drain(self):
        while select.select([self.proc.stdout.fileno()], [], [], 0)[0]:
            self._pump(0)

    def wait_line(self, pred, start=0):
        deadline = time.monotonic() + TIMEOUT
        while True:
            for line in self.lines[start:]:
                if pred(line):
                    return line
            if time.monotonic() > deadline:
                raise TimeoutError(f"no matching line in {self.lines[start:]}")
            self._pump(deadline - time.monotonic())

    def send(self, *cmds):
        for cmd in cmds:
            start = len(self.lines)
            self.proc.stdin.write((cmd + "\n").encode())
            self.proc.stdin.flush()
            line = self.wait_line(lambda l: l.startswith("CONTROL_"), start)
            assert line.startswith("CONTROL_OK"), (cmd, line)

    def call(self, *args, ok=True):
        out = subprocess.run([str(self.client), str(self.sock), *args],
                             capture_output=True, text=True, timeout=TIMEOUT).stdout
        resp = json.loads(out)
        if ok:
            assert resp.get("ok") is True, (args, resp)
        return resp

    def elements(self):
        els = {e["id"]: e for e in self.call("inspect")["elements"]}
        self.drain()
        return els

    def el(self, role):
        found = [e for e in self.elements().values() if e.get("role") == role]
        assert len(found) == 1, (role, found)
        return found[0]

    def model(self):
        self.elements()  # a round trip: lines printed before it are in the pipe
        models = [l[6:] for l in self.lines if l.startswith("MODEL ")]
        return models[-1]

    def click_el(self, role_or_el):
        e = self.el(role_or_el) if isinstance(role_or_el, str) else role_or_el
        # Open list rows are window overlays: they have window bounds only
        # (the canvas maps 1:1 to the window here).
        b = e["canvas_bounds"] if e["canvas_bounds"]["width"] > 0 else e["bounds"]
        self.send(f"click {b['x'] + b['width'] / 2} {b['y'] + b['height'] / 2}")

    def invoke(self, id_, action="activate", ok=True):
        return self.call("invoke", str(id_), action, ok=ok)

    def events(self, start, prefix="CMD "):
        self.elements()
        return [l for l in self.lines[start:] if l.startswith(prefix)]

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)


def expect(app, *, model_has=(), model_lacks=(), status=None, roles=None):
    """Poll until the model and roles match (pointer input can take one more
    loop turn than a driver round trip)."""
    deadline = time.monotonic() + TIMEOUT
    while True:
        m = app.model()
        els = {e.get("role"): e for e in app.elements().values()}
        bad = [f"model lacks {s!r}" for s in model_has if s not in m]
        bad += [f"model has {s!r}" for s in model_lacks if s in m]
        sel = els["writer.status.selection"]["text"]
        if status is not None and sel != status:
            bad.append(f"status {sel!r} != {status!r}")
        for role, (key, want) in (roles or {}).items():
            have = els.get(role, {}).get(key)
            if have != want:
                bad.append(f"{role}.{key} {have!r} != {want!r}")
        if not bad:
            return m, els
        if time.monotonic() > deadline:
            raise AssertionError("; ".join(bad) + f"\nmodel: {m}")
        time.sleep(0.02)


def sel(lo, hi):
    return f"Selection {lo}–{hi}"


def run_wide(binary, client, env, tmp):
    app = App(binary, client, env, tmp, "1120x760", "wide")
    passed = []
    try:
        # Focus the page, then select "This memo" with the keyboard.
        app.click_el("doc.body")
        app.send("key ctrl+home", "key down", "key down")
        expect(app, status=f"Caret at {P2}")
        app.send(*["key shift+right"] * 9)
        expect(app, status=sel(P2, P2 + 9), roles={"format.bold": ("toggle", "off")})

        # bold-pointer: one click, one transaction, selection and focus kept.
        start = len(app.lines)
        app.click_el("format.bold")
        expect(app, model_has=["[L P] *This memo* collects"], status=sel(P2, P2 + 9),
               roles={"format.bold": ("toggle", "on")})
        assert app.events(start) == ["CMD bold local"], app.lines[start:]
        app.send("key shift+right")  # the field still has focus and its selection
        expect(app, status=sel(P2, P2 + 10))
        passed.append("bold-pointer")

        # mixed: "This memo collects" is part bold.
        app.send(*["key shift+right"] * 8)
        expect(app, status=sel(P2, P2 + 18), roles={"format.bold": ("toggle", "mixed")})
        assert app.el("menu.bold").get("checked") in (False, None), app.el("menu.bold")
        passed.append("mixed")

        # bold-shortcut: Ctrl+B turns a mixed range on, Ctrl+I adds italic.
        start = len(app.lines)
        app.send("key ctrl+b")
        expect(app, model_has=["*This memo collects* the"], roles={"format.bold": ("toggle", "on")})
        app.send("key ctrl+i")
        expect(app, model_has=["_*This memo collects*_ the"], roles={"format.italic": ("toggle", "on")},
               status=sel(P2, P2 + 18))
        assert app.events(start) == ["CMD bold local", "CMD italic local"], app.lines[start:]
        passed.append("bold-shortcut")

        # bold-driver: the same handler through the socket.
        ids = {e.get("role"): i for i, e in app.elements().items()}
        start = len(app.lines)
        app.invoke(ids["format.underline"])
        expect(app, model_has=["+_*This memo collects*_+ the"], roles={"format.underline": ("toggle", "on")})
        app.invoke(ids["format.bold"])
        expect(app, model_has=["+_This memo collects_+ the"], roles={"format.bold": ("toggle", "off")})
        assert app.events(start) == ["CMD underline driver", "CMD bold driver"], app.lines[start:]
        passed.append("bold-driver")

        # undo: keyboard, toolbar button, driver redo.
        app.send("key ctrl+z")
        expect(app, model_has=["+_*This memo collects*_+ the"], status=sel(P2, P2 + 18))
        app.click_el("edit.undo")
        expect(app, model_has=["_*This memo collects*_ the"], status=sel(P2, P2 + 18))
        app.invoke(ids["edit.redo"])
        expect(app, model_has=["+_*This memo collects*_+ the"], status=sel(P2, P2 + 18),
               roles={"edit.redo": ("disabled", None)})  # one more redo left
        passed.append("undo")

        # font-pointer: the list opens on a click and an option is clicked.
        app.click_el("format.font")
        deadline = time.monotonic() + TIMEOUT
        while True:
            opt = [e for e in app.elements().values() if e.get("role") == "format.font.option" and e["text"] == "DejaVu Serif"][0]
            if opt.get("bounds", {}).get("width", 0) > 0:
                break
            assert time.monotonic() < deadline, opt
            time.sleep(0.02)
        app.click_el(opt)
        expect(app, model_has=["{f=DejaVu Serif}+_*This memo collects*_+{} the"], status=sel(P2, P2 + 18),
               roles={"format.font": ("text", "DejaVu Serif")})
        app.send("key shift+left")  # still focused, same selection
        expect(app, status=sel(P2, P2 + 17))
        app.send("key shift+right")
        passed.append("font-pointer")

        # size: driver pick, then typed in the field with Enter.
        size_opt = [i for i, e in app.elements().items() if e.get("role") == "format.size.option" and e["text"] == "18"][0]
        app.invoke(size_opt)
        expect(app, model_has=["{f=DejaVu Serif,s=18}"], roles={"format.size": ("text", "18")})
        app.click_el("format.size")
        app.send("key ctrl+a", "text 22", "key enter")
        expect(app, model_has=["{f=DejaVu Serif,s=22}"], roles={"format.size": ("text", "22")}, status=sel(P2, P2 + 18))
        app.send("key shift+right")  # focus came back to the page with its selection
        expect(app, status=sel(P2, P2 + 19))
        app.send("key shift+left")
        start = len(app.lines)
        app.click_el("format.size")
        app.send("key ctrl+a", "text 999", "key enter")
        assert app.wait_line(lambda l: l.startswith("CMD size-refused"), start)
        app.send("key escape")
        expect(app, roles={"format.size": ("text", "22")})
        passed.append("size")

        # style: Heading 2 by pointer (clears direct bold/italic/size), Quote by driver.
        app.click_el("doc.body")
        app.send("key ctrl+home", "key down", "key down", *["key shift+right"] * 9)
        expect(app, status=sel(P2, P2 + 9))
        app.click_el("format.paragraph-style")
        deadline = time.monotonic() + TIMEOUT
        while True:
            opt = [e for e in app.elements().values() if e.get("role") == "format.paragraph-style.option" and e["text"] == "Heading 2"][0]
            if opt.get("bounds", {}).get("width", 0) > 0:
                break
            assert time.monotonic() < deadline, opt
            time.sleep(0.02)
        app.click_el(opt)
        m, _ = expect(app, model_has=["[L H2] {f=DejaVu Serif}+*This memo collects*+{}* the decisions"], status=sel(P2, P2 + 9),
                      roles={"format.paragraph-style": ("text", "Heading 2"), "format.size": ("text", "20")})
        app.invoke(203)  # Quote
        expect(app, model_has=["[L Q] {f=DejaVu Serif}+_This memo collects_+{}_ the decisions"],
               roles={"format.paragraph-style": ("text", "Quote")})
        # A selection from the heading into this paragraph mixes two styles.
        app.send("key shift+ctrl+home")
        expect(app, status=sel(0, P2), roles={"format.paragraph-style": ("text", "Mixed")})
        app.send("key ctrl+home", "key down", "key down", *["key shift+right"] * 9)
        passed.append("style")

        # align: pointer, driver, menu item (the same handler).
        app.click_el("format.align-center")
        expect(app, model_has=["[C Q] {f=DejaVu Serif"], roles={"format.align-center": ("toggle", "on")}, status=sel(P2, P2 + 9))
        app.invoke(ids["format.align-right"])
        expect(app, model_has=["[R Q] {f=DejaVu Serif"], roles={"format.align-right": ("toggle", "on")})
        menu_left = [i for i, e in app.elements().items() if e.get("role") == "menu.align-left"][0]
        app.invoke(menu_left)
        expect(app, model_has=["[L Q] {f=DejaVu Serif"], roles={"format.align-left": ("toggle", "on")})
        resp = app.invoke(ids["format.justify"], ok=False)
        assert resp.get("ok") is False, resp
        passed.append("align")

        # color: text colour and highlight swatches through the driver.
        app.invoke(501)  # Dark red
        expect(app, model_has=["{f=DejaVu Serif,c=A41E22}+_This memo_+{}"],
               roles={"format.text-color": ("color_picker", {"kind": "full", "expanded": False, "enabled": True, "alpha": False, "value": "#A41E22FF"})})
        app.invoke(601)  # Yellow
        expect(app, model_has=["{f=DejaVu Serif,c=A41E22,h=FFE86B}+_This memo_+{}"])
        app.invoke(600)  # No highlight
        expect(app, model_has=["{f=DejaVu Serif,c=A41E22}+_This memo_+{}"])
        passed.append("color")
    finally:
        app.close()
    return passed


def run_narrow(binary, client, env, tmp):
    app = App(binary, client, env, tmp, "560x520", "narrow")
    passed = []
    try:
        els = app.elements()
        roles = {e.get("role") for e in els.values()}
        assert "format.bold" in roles and "writer.more" in roles, sorted(r for r in roles if r)
        assert "format.align-center" not in roles and "format.text-color" not in roles, sorted(r for r in roles if r)
        more = app.el("writer.more")
        assert more["dropdown"]["kind"] == "list", more
        opts = {e["text"]: i for i, e in els.items() if e.get("role") == "writer.more.option"}
        assert "Center" in opts and "Align right" in opts, opts
        # Put the caret in paragraph 2 and center it from the More list by pointer.
        app.click_el("doc.body")
        app.send("key ctrl+home", "key down", "key down")
        expect(app, status=f"Caret at {P2}")
        app.click_el("writer.more")
        deadline = time.monotonic() + TIMEOUT
        while True:
            opt = app.elements()[opts["Center"]]
            if opt.get("bounds", {}).get("width", 0) > 0:
                break
            assert time.monotonic() < deadline, opt
            time.sleep(0.02)
        app.click_el(opt)
        expect(app, model_has=["[C P] This memo"], status=f"Caret at {P2}")
        app.invoke(opts["Align right"])
        expect(app, model_has=["[R P] This memo"])
        app.send("key ctrl+z")
        expect(app, model_has=["[C P] This memo"])
        passed.append("narrow")
    finally:
        app.close()
    return passed


CASES = ["bold-pointer", "mixed", "bold-shortcut", "bold-driver", "undo", "font-pointer",
         "size", "style", "align", "color", "narrow"]


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env["DAGDA_CARET_BLINK"] = "0"
    with tempfile.TemporaryDirectory(prefix="dagda-writer-toolbar-") as tmp:
        binary, client = Path(tmp) / "writer-toolbar", Path(tmp) / "client"
        for pkg, out in (("examples/writer-toolbar", binary), ("examples/dagda-client", client)):
            subprocess.run([ODIN, "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)
        passed = run_wide(binary, client, env, tmp) + run_narrow(binary, client, env, tmp)
    for name in passed:
        print(f"PASS {name}")
    print(f"{len(passed)}/{len(CASES)} writer toolbar cases passed on {env['SDL_VIDEODRIVER']}")
    return 0 if passed == CASES else 1


if __name__ == "__main__":
    sys.exit(main())
