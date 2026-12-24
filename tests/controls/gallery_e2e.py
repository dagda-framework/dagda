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
CLIENT = BUILD / ("dagda-client" + EXE)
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
    for src, out in (("examples/controls-gallery", GALLERY), ("tools/dagda", DAGDA), ("examples/dagda-client", CLIENT)):
        subprocess.run(odin() + ["build", src, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)


class Session:
    def __init__(self, video, tmp):
        self.tmp = tmp
        self.sock = tmp / "g.sock"
        self.env = dict(os.environ, SDL_VIDEODRIVER=video, SDL_AUDIODRIVER="dummy", DAGDA_RUNTIME_DIR=str(tmp / "rt"))
        # --control-stdin lets the test change the system appearance (#170).
        self.proc = subprocess.Popen([str(GALLERY), "--socket", str(self.sock), "--size", "960x640", "--control-stdin"],
                                     env=self.env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.PIPE, text=True)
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
        names, titles = listing()
        title = titles[names.index(entry)]
        rows = [e for e in self.elements() if e.get("role") == "gallery.entry" and e["text"] == title]
        assert len(rows) == 1, entry
        self.invoke(rows[0]["id"])
        assert self.text("gallery.entry.title") == title

    def texts(self, role):
        return [e["text"] for e in self.elements() if e.get("role") == role]

    def system(self, settings):
        """Set the system appearance as the host sees it, then wait for the
        rebuild it triggers to show in the window."""
        self.proc.stdin.write(f"appearance {settings}\n")
        self.proc.stdin.flush()
        time.sleep(0.5)
        self.cli("inspect")

    def path(self):
        """The focused path from the #179 driver op, innermost first:
        (ids, modal)."""
        p = subprocess.run([str(CLIENT), str(self.sock), "raw", '{"op":"focus"}'],
                           capture_output=True, text=True, encoding="utf-8", env=self.env, timeout=30)
        out = json.loads(p.stdout)
        assert out.get("ok"), out
        return [e["id"] for e in out["path"]], out.get("modal")

    def focused(self):
        ids, _ = self.path()
        return ids[0] if ids else None

    def focus(self, id, limit=60):
        """Tab until element id (or any of a list of IDs) has keyboard focus
        (a toolbar, tab strip or list is one stop, entered at its member
        focused last, else its initial member)."""
        want = id if isinstance(id, list) else [id]
        seen = []
        for _ in range(limit):
            f = self.focused()
            if f in want:
                return
            seen.append(f)
            self.key("tab")
        raise AssertionError(f"Tab never reached {id}; focus went {seen[:12]}")

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
            self.proc.terminate()
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        return self.proc.returncode


def listing():
    """(page names, titles) from controls-gallery --list."""
    out = subprocess.run([str(GALLERY), "--list"], capture_output=True, text=True, check=True).stdout
    pairs = [line.split("\t", 1) for line in out.splitlines()]
    return [p[0] for p in pairs], [p[1] for p in pairs]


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
        names, titles = listing()
        check(f"{video}: one sidebar row per gallery page, by stable ID", [r["text"] for r in rows] == titles and
              [r["id"] for r in rows] == list(range(1000, 1000 + len(names))), rows)

        # Buttons: driver invoke reaches the app's handler.
        s.show("buttons")
        btn = s.one(role="gallery.button.primary")
        s.invoke(btn["id"])
        check(f"{video}: button invoke", s.text("gallery.status") == f"Pressed {btn['id']}", s.text("gallery.status"))

        # Toolbar toggle items report state to drivers.
        s.show("toolbar")
        bold = s.one(role="format.bold")
        check(f"{video}: toolbar toggle starts off", bold.get("toggle") == "off", bold)
        s.invoke(bold["id"])
        check(f"{video}: toolbar toggle on after invoke", s.one(role="format.bold").get("toggle") == "on")

        # Checkbox: pointer click on the row toggles it; mixed is reported.
        s.show("toggles")
        boxes = [e for e in s.elements() if e.get("role") == "gallery.checkbox"]
        check(f"{video}: checkbox states off/on/mixed", [b.get("toggle") for b in boxes] == ["off", "on", "mixed"], boxes)
        s.cli("input", "click", "--id", str(boxes[0]["id"]))
        check(f"{video}: checkbox pointer click", s.one(id=boxes[0]["id"]).get("toggle") == "on")
        s.focus(boxes[2]["id"])
        s.key("space")
        check(f"{video}: checkbox Space from Tab focus", s.one(id=boxes[2]["id"]).get("toggle") == "on")

        # Slider: Tab to it, arrows/Home/End; pointer press sets the value.
        # The Sliders page has two: continuous first, then stepped.
        s.show("sliders")
        value = lambda i: s.texts("slider.value")[i]
        sl = s.one(role="gallery.slider")
        check(f"{video}: slider value readable", value(0) == "40")
        s.focus(sl["id"])
        s.key("right")
        check(f"{video}: slider Right", value(0) == "41", value(0))
        s.key("end")
        check(f"{video}: slider End", value(0) == "100")
        s.key("pagedown")
        check(f"{video}: slider PageDown", value(0) == "90")
        b = sl["bounds"]
        s.cli("input", "click", "--x", str(b["x"] + b["width"] / 2), "--y", str(b["y"] + b["height"] / 2))
        check(f"{video}: slider pointer press at the middle", value(0) == "50", value(0))

        s.focus(s.one(role="gallery.slider.stepped")["id"])
        s.key("right")
        check(f"{video}: stepped slider moves by its step", value(1) == "8", value(1))

        # Tabs: Right on the focused tab selects the next; the panel follows.
        s.show("tabs")
        tabs = [e for e in s.elements() if e.get("role") == "tab"]
        check(f"{video}: tabs report the selected one", [t.get("toggle") for t in tabs] == ["on", "off", "off"])
        s.focus(tabs[0]["id"])
        s.key("right")
        check(f"{video}: tab Right selects the next", s.text("tab.content") == "Layout settings live here.")
        s.invoke(tabs[2]["id"])
        check(f"{video}: tab invoke", s.text("tab.content") == "Advanced settings live here.")

        # Lists: Down from the focused row selects the next; outline collapses.
        s.show("lists")
        rows = [e for e in s.elements() if e.get("role") == "slide.row"]
        s.focus(rows[1]["id"])
        s.key("down")
        check(f"{video}: list Down selects the next row", s.text("gallery.status") == f"Selected {rows[2]['id']}")
        s.show("lists")
        before = [e["text"] for e in s.elements() if e.get("role") == "outline.row"]
        disc = [e for e in s.elements() if e.get("role") == "list.disclosure"]
        s.invoke(disc[0]["id"])
        after = [e["text"] for e in s.elements() if e.get("role") == "outline.row"]
        check(f"{video}: outline disclosure collapses its children",
              "Opening" in before and "Opening" not in after and "Chapter 2" in after, (before, after))

        # Split: the divider moves by key and by drag.
        s.show("split-view")
        d = s.one(role="gallery.divider")
        s.focus(d["id"])
        s.key("right", 5)
        d2 = s.one(role="gallery.divider")
        check(f"{video}: divider moves right by key", d2["bounds"]["x"] > d["bounds"]["x"], (d["bounds"], d2["bounds"]))

        # Dialog: open by default; Escape dismisses, invoke reopens, Delete confirms.
        s.show("dialog")
        check(f"{video}: dialog open", any(e.get("role") == "dialog.delete" for e in s.elements()))
        s.key("escape")
        check(f"{video}: Escape dismisses", s.text("gallery.status") == "Dialog dismissed" and
              not any(e.get("role") == "dialog.delete" for e in s.elements()))
        s.invoke(s.one(role="gallery.open-dialog")["id"])
        s.invoke(s.one(role="dialog.confirm")["id"])
        check(f"{video}: default button confirms", s.text("gallery.status") == "Deleted")
        s.invoke(s.one(role="gallery.open-dialog")["id"])
        # A press on an entry row behind the scrim must not switch entries.
        row = [e for e in s.elements() if e.get("role") == "gallery.entry" and e["text"] == "Buttons"][0]
        b = row["bounds"]
        s.cli("input", "click", "--x", str(b["x"] + b["width"] / 2), "--y", str(b["y"] + b["height"] / 2), ok=False)
        check(f"{video}: scrim takes presses outside the dialog",
              s.text("gallery.entry.title") == "Dialog" and any(e.get("role") == "dialog.delete" for e in s.elements()),
              s.text("gallery.entry.title"))
        s.key("escape")

        # Text input: validation follows typing.
        s.show("text-fields")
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

        # Focus scopes (#179). The toolbar demo is one Tab stop entered at its
        # first item; Right moves focus inside it, and Enter activates.
        s.show("toolbar")
        items = [s.one(role=r)["id"] for r in ("format.undo", "format.redo", "format.bold")]
        s.focus(items[0])
        ids, _ = s.path()
        check(f"{video}: toolbar item's path is item < toolbar scope", len(ids) == 2, ids)
        s.key("right")
        check(f"{video}: Right moves focus along the toolbar", s.focused() == items[1], s.focused())
        s.key("enter")
        check(f"{video}: Enter activates the focused toolbar item", s.text("gallery.status") == f"Pressed {items[1]}")
        # Tab leaves the toolbar in one step, Shift+Tab comes back to the
        # remembered member.
        s.key("tab")
        check(f"{video}: one Tab leaves the toolbar", s.focused() not in items + [s.one(role="format.italic")["id"], s.one(role="view.grid")["id"]], s.focused())
        s.key("shift+tab")
        check(f"{video}: Shift+Tab returns to the last focused item", s.focused() == items[1], s.focused())

        # The chrome toolbar and the sidebar are one stop each: a full Tab
        # cycle visits far fewer stops than there are buttons.
        s.show("buttons")
        seen = []
        for _ in range(40):
            s.key("tab")
            f = s.focused()
            if f in seen:
                break
            seen.append(f)
        buttons = [e for e in s.elements() if "activate" in (e.get("actions") or [])]
        rows = [e["id"] for e in buttons if e.get("role") == "gallery.entry"]
        check(f"{video}: Tab cycle has one stop for the entry list", len([f for f in seen if f in rows]) == 1, seen)
        check(f"{video}: Tab cycle is shorter than the button count", len(seen) < len(buttons) - 10, (len(seen), len(buttons)))

        # Selection follows focus in the entry list: Down shows the next entry.
        # Tab into it selects nothing; Down then shows the entry after the
        # focused row, and Up the one before.
        row = [f for f in seen if f in rows][0]
        names, titles = listing()
        title = s.text("gallery.entry.title")
        s.focus(row)
        check(f"{video}: Tab into the entry list keeps the entry", s.text("gallery.entry.title") == title)
        i = rows.index(s.focused())
        s.key("down")
        check(f"{video}: Down in the entry list focuses and shows the next entry",
              s.focused() == rows[i + 1] and s.text("gallery.entry.title") == titles[i + 1], (s.focused(), s.text("gallery.entry.title")))
        s.key("up")
        check(f"{video}: Up shows the entry before", s.text("gallery.entry.title") == titles[i])

        # Selection follows focus in a tab strip, and Home/End go to the ends.
        s.show("tabs")
        tabs = [e["id"] for e in s.elements() if e.get("role") == "tab"]
        s.focus(tabs)  # the strip, at the tab focused last
        s.key("home")
        check(f"{video}: Home focuses and selects the first tab",
              s.focused() == tabs[0] and s.text("tab.content") == "General settings live here.", s.text("tab.content"))
        s.key("end")
        check(f"{video}: End focuses and selects the last tab",
              s.focused() == tabs[-1] and s.text("tab.content") == "Advanced settings live here.")

        # Outline rows: Right/Left (off the list's axis) open and close.
        s.show("lists")
        orow = [e for e in s.elements() if e.get("role") == "outline.row"][0]
        s.focus(orow["id"])
        s.key("left")
        collapsed = [e["text"] for e in s.elements() if e.get("role") == "outline.row"]
        s.key("right")
        expanded = [e["text"] for e in s.elements() if e.get("role") == "outline.row"]
        check(f"{video}: Left closes and Right opens the focused outline row",
              len(collapsed) < len(expanded) and s.focused() == orow["id"], (collapsed, expanded))

        # The dialog is a modal scope: opening it from the keyboard moves focus
        # to its default button, Tab stays inside, Escape closes it and returns
        # focus to the opener.
        s.show("dialog")
        if any(e.get("role") == "dialog.delete" for e in s.elements()):
            s.key("escape")
        opener = s.one(role="gallery.open-dialog")["id"]
        s.focus(opener)
        s.key("enter")
        ids, modal = s.path()
        confirm, cancel = s.one(role="dialog.confirm")["id"], s.one(role="dialog.cancel")["id"]
        check(f"{video}: the dialog opens with focus on its default button",
              ids and ids[0] == confirm and modal == s.one(role="dialog.delete")["id"], (ids, modal))
        stops = []
        for _ in range(4):
            s.key("tab")
            stops.append(s.focused())
        check(f"{video}: Tab stays inside the dialog", set(stops) == {confirm, cancel}, stops)
        s.key("escape")
        ids, modal = s.path()
        check(f"{video}: Escape closes the dialog and focus returns to the opener",
              modal is None and ids and ids[0] == opener, (ids, modal))

        # The theme follows the system appearance until one is chosen; the
        # explicit choice then holds against system changes; System follows
        # again. Headless runs start from the dark default.
        LIGHT, DARK = (0xF4, 0xF5, 0xF7), (0x1E, 0x20, 0x26)  # the status strip surface
        def sheet():
            png = tmp / "sheet.png"
            s.cli("capture", "--out", str(png))
            return pixel(png, 955, 635)
        check(f"{video}: follows the (dark) system theme at start", sheet() == DARK, sheet())
        check(f"{video}: System is on at start", s.one(role="gallery.theme.system").get("toggle") == "on")
        s.system("scheme=light")
        check(f"{video}: a live system switch to light reaches the pixels", sheet() == LIGHT, sheet())
        s.invoke(12)  # Dark, explicitly
        s.system("scheme=light")
        check(f"{video}: an explicit Dark holds against the light system", sheet() == DARK, sheet())
        check(f"{video}: Dark is the chosen theme", s.one(role="gallery.theme.dark").get("toggle") == "on" and
              s.one(role="gallery.theme.system").get("toggle") == "off")
        s.invoke(18)  # System
        check(f"{video}: System follows the light system again", sheet() == LIGHT, sheet())
        s.system("contrast=high")
        check(f"{video}: high contrast keeps the theme", sheet() == LIGHT, sheet())
        s.system("reset")
        check(f"{video}: reset returns to the dark default", sheet() == DARK, sheet())

        # Keyboard focus scrolls the page: at 200% the Overview's list is
        # below the fold; tabbing to it brings the focused row into the page's
        # scroll viewport (its clip), and the row stays the one a click hits.
        s.show("overview")
        s.invoke(17)  # the scale menu's 200% option
        check(f"{video}: 200% scale chosen", s.one(id=25)["text"] == "200%", s.one(id=25)["text"])
        rows = [10054, 10055, 10056, 10057]
        before = s.one(id=10055)
        check(f"{video}: list starts below the fold (not visible)", before.get("visible_canvas_bounds") is None, before)
        s.focus(rows)
        row = s.one(id=s.focused())
        b = row["bounds"]
        check(f"{video}: focused row scrolled wholly into view", row.get("visible_canvas_bounds") == b, row)
        hit = subprocess.run([str(CLIENT), str(s.sock), "hit-test", str(round(b["x"] + b["width"] / 2)), str(round(b["y"] + b["height"] / 2))],
                             capture_output=True, text=True, encoding="utf-8", env=s.env, timeout=30).stdout
        check(f"{video}: the scrolled row is hit where it is drawn", f'"id":{row["id"]}' in hit.replace(" ", ""), hit)
        s.invoke(15)  # back to 100%

        # Themes reach the pixels: the sheet colour in a corner.
        for theme_id, sheet in ((12, (0x1E, 0x20, 0x26)), (11, (0xF4, 0xF5, 0xF7))):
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
