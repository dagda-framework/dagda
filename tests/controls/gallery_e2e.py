#!/usr/bin/env python3
"""Separate-process acceptance test for the control gallery (#151).

Runs build/controls-gallery on SDL_VIDEODRIVER=dummy and offscreen and drives
it only from outside, through the `dagda` CLI (driver socket): inspect,
invoke, synthetic keys and pointer input, capture. It checks that every
control is reachable by its stable ID and role, operable by keyboard
(Tab to it, then its keys), by pointer and by driver invoke, and that the
light and dark themes reach the pixels.

Usage: python3 tests/controls/gallery_e2e.py   (builds what it needs)
"""

import json
import os
import runpy
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / "build"
EXE = ".exe" if os.name == "nt" else ""
GALLERY = BUILD / ("controls-gallery" + EXE)
DAGDA = BUILD / ("dagda" + EXE)
DECODE_PNG = runpy.run_path(str(ROOT / "examples/label-style/tests/e2e_label_style.py"))["decode_png_rgb"]

FAILS = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("" if cond else f": {detail}"), flush=True)
    if not cond:
        FAILS.append(name)


def odin():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        return ["powershell", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts/odin.ps1")]
    return [str(ROOT / "scripts/odin.sh")]


def build():
    BUILD.mkdir(exist_ok=True)
    for src, out in (("examples/controls-gallery", GALLERY), ("tools/dagda", DAGDA)):
        subprocess.run(odin() + ["build", src, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)


class Session:
    def __init__(self, video, tmp):
        self.tmp = tmp
        self.sock = tmp / "g.sock"
        self.env = dict(os.environ, SDL_VIDEODRIVER=video, SDL_AUDIODRIVER="dummy", DAGDA_RUNTIME_DIR=str(tmp / "rt"))
        self.proc = subprocess.Popen([str(GALLERY), "--socket", str(self.sock), "--size", "960x640"],
                                     env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        deadline = time.monotonic() + 20
        while not self.sock.exists():
            if self.proc.poll() is not None or time.monotonic() > deadline:
                raise AssertionError(f"gallery did not open its socket: {self.proc.stderr.read()!r}")
            time.sleep(0.05)

    def cli(self, *args, ok=True):
        p = subprocess.run([str(DAGDA), *args, "--socket", str(self.sock), "--timeout", "10", "--json"],
                           capture_output=True, text=True, encoding="utf-8", env=self.env, timeout=30)
        out = json.loads(p.stdout)
        if ok and not out.get("ok"):
            raise AssertionError(f"dagda {' '.join(args)} failed: {out}")
        return out

    def elements(self):
        return self.cli("inspect")["result"]["elements"]

    def one(self, **sel):
        args = []
        for k, v in sel.items():
            args += [f"--{k}", str(v)]
        els = self.cli("inspect", *args)["result"]["elements"]
        assert len(els) == 1, f"{sel}: {len(els)} matches"
        return els[0]

    def text(self, role):
        return self.one(role=role)["text"]

    def invoke(self, id):
        return self.cli("invoke", "--id", str(id))

    def key(self, name, times=1):
        for _ in range(times):
            self.cli("input", "key", name)

    def show(self, entry):
        rows = [e for e in self.elements() if e.get("role") == "gallery.entry" and e["text"] == entry]
        assert len(rows) == 1, entry
        self.invoke(rows[0]["id"])
        assert self.text("gallery.entry.title") == entry

    def focus(self, id):
        """Tab to element id from no focus (show() replaced the entry, so
        focus on its elements was dropped): Tab stops are the elements with
        the activate action, in declaration (inspect) order."""
        stops = [e["id"] for e in self.elements() if "activate" in (e.get("actions") or [])]
        assert id in stops, f"{id} is not a Tab stop"
        self.key("tab", stops.index(id) + 1)

    def close(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        return self.proc.returncode


def pixel(path, x, y):
    w, _, px = DECODE_PNG(Path(path))
    o = (y * w + x) * 3
    return tuple(px[o:o + 3])


def run(video):
    print(f"--- {video}", flush=True)
    tmp = Path(tempfile.mkdtemp(prefix="dgal.", dir="/tmp" if os.name != "nt" else None))
    s = Session(video, tmp)
    try:
        els = s.elements()
        ids = [e["id"] for e in els]
        check(f"{video}: element IDs are unique", len(ids) == len(set(ids)))
        rows = [e for e in els if e.get("role") == "gallery.entry"]
        names = subprocess.run([str(GALLERY), "--list"], capture_output=True, text=True, check=True).stdout.split()
        check(f"{video}: one entry row per gallery entry, by stable ID", [r["text"] for r in rows] == names and
              [r["id"] for r in rows] == list(range(1000, 1000 + len(names))), rows)

        # Buttons: driver invoke reaches the app's handler.
        s.show("button/primary")
        btn = s.one(role="gallery.button")
        s.invoke(btn["id"])
        check(f"{video}: button invoke", s.text("gallery.status") == f"Pressed {btn['id']}", s.text("gallery.status"))

        # Toolbar toggle items report state to drivers.
        s.show("toolbar/commands")
        bold = s.one(role="format.bold")
        check(f"{video}: toolbar toggle starts off", bold.get("toggle") == "off", bold)
        s.invoke(bold["id"])
        check(f"{video}: toolbar toggle on after invoke", s.one(role="format.bold").get("toggle") == "on")

        # Checkbox: pointer click on the row toggles it; mixed is reported.
        s.show("checkbox/states")
        boxes = [e for e in s.elements() if e.get("role") == "gallery.checkbox"]
        check(f"{video}: checkbox states off/on/mixed", [b.get("toggle") for b in boxes] == ["off", "on", "mixed"], boxes)
        s.cli("input", "click", "--id", str(boxes[0]["id"]))
        check(f"{video}: checkbox pointer click", s.one(id=boxes[0]["id"]).get("toggle") == "on")
        s.focus(boxes[2]["id"])
        s.key("space")
        check(f"{video}: checkbox Space from Tab focus", s.one(id=boxes[2]["id"]).get("toggle") == "on")

        # Slider: Tab to it, arrows/Home/End; pointer press sets the value.
        s.show("slider/continuous")
        sl = s.one(role="gallery.slider")
        check(f"{video}: slider value readable", s.text("slider.value") == "40")
        s.focus(sl["id"])
        s.key("right")
        check(f"{video}: slider Right", s.text("slider.value") == "41", s.text("slider.value"))
        s.key("end")
        check(f"{video}: slider End", s.text("slider.value") == "100")
        s.key("pagedown")
        check(f"{video}: slider PageDown", s.text("slider.value") == "90")
        b = sl["bounds"]
        s.cli("input", "click", "--x", str(b["x"] + b["width"] / 2), "--y", str(b["y"] + b["height"] / 2))
        check(f"{video}: slider pointer press at the middle", s.text("slider.value") == "50", s.text("slider.value"))

        s.show("slider/stepped")
        s.focus(s.one(role="gallery.slider")["id"])
        s.key("right")
        check(f"{video}: stepped slider moves by its step", s.text("slider.value") == "8")

        # Tabs: Right on the focused tab selects the next; the panel follows.
        s.show("tabs/basic")
        tabs = [e for e in s.elements() if e.get("role") == "tab"]
        check(f"{video}: tabs report the selected one", [t.get("toggle") for t in tabs] == ["on", "off", "off"])
        s.focus(tabs[0]["id"])
        s.key("right")
        check(f"{video}: tab Right selects the next", s.text("tab.content") == "Layout settings live here.")
        s.invoke(tabs[2]["id"])
        check(f"{video}: tab invoke", s.text("tab.content") == "Advanced settings live here.")

        # Lists: Down from the focused row selects the next; outline collapses.
        s.show("list/flat")
        rows = [e for e in s.elements() if e.get("role") == "slide.row"]
        s.focus(rows[1]["id"])
        s.key("down")
        check(f"{video}: list Down selects the next row", s.text("gallery.status") == f"Selected {rows[2]['id']}")
        s.show("list/outline")
        before = [e["text"] for e in s.elements() if e.get("role") == "outline.row"]
        disc = [e for e in s.elements() if e.get("role") == "list.disclosure"]
        s.invoke(disc[0]["id"])
        after = [e["text"] for e in s.elements() if e.get("role") == "outline.row"]
        check(f"{video}: outline disclosure collapses its children",
              "Opening" in before and "Opening" not in after and "Chapter 2" in after, (before, after))

        # Split: the divider moves by key and by drag.
        s.show("split/horizontal")
        d = s.one(role="gallery.divider")
        s.focus(d["id"])
        s.key("right", 5)
        d2 = s.one(role="gallery.divider")
        check(f"{video}: divider moves right by key", d2["bounds"]["x"] > d["bounds"]["x"], (d["bounds"], d2["bounds"]))

        # Dialog: open by default; Escape dismisses, invoke reopens, Delete confirms.
        s.show("dialog/confirm")
        check(f"{video}: dialog open", any(e.get("role") == "dialog.delete" for e in s.elements()))
        s.key("escape")
        check(f"{video}: Escape dismisses", s.text("gallery.status") == "Dialog dismissed" and
              not any(e.get("role") == "dialog.delete" for e in s.elements()))
        s.invoke(s.one(role="gallery.open-dialog")["id"])
        s.invoke(s.one(role="dialog.confirm")["id"])
        check(f"{video}: default button confirms", s.text("gallery.status") == "Deleted")
        s.invoke(s.one(role="gallery.open-dialog")["id"])
        # A press on an entry row behind the scrim must not switch entries.
        row = [e for e in s.elements() if e.get("role") == "gallery.entry" and e["text"] == "button/standard"][0]
        b = row["bounds"]
        s.cli("input", "click", "--x", str(b["x"] + b["width"] / 2), "--y", str(b["y"] + b["height"] / 2), ok=False)
        check(f"{video}: scrim takes presses outside the dialog",
              s.text("gallery.entry.title") == "dialog/confirm" and any(e.get("role") == "dialog.delete" for e in s.elements()),
              s.text("gallery.entry.title"))
        s.key("escape")

        # Text input: validation follows typing.
        s.show("text-input/error")
        check(f"{video}: invalid value shows the error", "example.com" in s.text("field.error"))
        f = s.one(role="field.email")
        s.cli("input", "click", "--id", str(f["id"]))
        s.key("end")
        for _ in range(len(f["text"])):
            s.key("backspace")
        s.cli("input", "text", "ada@example.com")
        check(f"{video}: valid value clears the error",
              s.one(role="field.email")["text"] == "ada@example.com" and
              not any(e.get("role") == "field.error" for e in s.elements()), s.text("gallery.status"))

        # Themes reach the pixels: the sheet colour in a corner.
        for theme_id, sheet in ((12, (0x16, 0x19, 0x1F)), (11, (0xF4, 0xF5, 0xF7))):
            s.invoke(theme_id)
            png = tmp / f"theme-{theme_id}.png"
            s.cli("capture", "--out", str(png))
            check(f"{video}: theme {theme_id} sheet pixel", pixel(png, 955, 635) == sheet, pixel(png, 955, 635))
    finally:
        rc = s.close()
        shutil.rmtree(tmp, ignore_errors=True)
    check(f"{video}: gallery exits cleanly", rc == 0, rc)


def main():
    if "--no-build" not in sys.argv:
        build()
    for video in ("dummy", "offscreen"):
        run(video)
    print(f"{len(FAILS)} failed" if FAILS else "all passed")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
