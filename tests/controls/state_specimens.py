#!/usr/bin/env python3
"""Interaction-state specimens for the default controls theme.

    state_specimens.py [OUT_DIR] [--no-build]

Drives the controls gallery the way a person does (pointer and keyboard
lines on --control-stdin) and captures every specimen control, light and
dark, in each state it has:

    rest      pointer away, nothing focused
    hover     pointer over the control
    pressed   button held down (released away from it, so nothing fires)
    focus     reached with Tab, so the keyboard focus ring shows
    disabled  the gallery's disabled buttons
    error     the text field whose value fails validation

Each crop is written as OUT_DIR/<theme>/<control>-<state>.png, the crops
are listed in OUT_DIR/specimens.json, and, when Pillow is available,
OUT_DIR/specimens-<theme>.png lays them out as a labelled sheet.

It fails when a state paints nothing different from rest (hover, pressed
and focus must each change the control's pixels), when a disabled button
looks like its enabled twin, or when the error field looks like the plain
one. Colours are not pinned: tests/controls/gallery_capture.py and the
token tests own those.
"""

import json
import os
import runpy
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MENU = runpy.run_path(str(ROOT / "tests/native-reference/dagda_menu_capture.py"))
LineReader = MENU["LineReader"]
SB = runpy.run_path(str(ROOT / "tests/native-reference/side_by_side.py"))
DECODE_PNG, encode_png = SB["DECODE_PNG"], SB["encode_png"]

EXE = ".exe" if sys.platform == "win32" else ""
GALLERY = ROOT / "build" / f"controls-gallery{EXE}"
CLIENT = ROOT / "build" / f"dagda-client{EXE}"

# (page, label, element id, states). IDs are the gallery's stable IDs
# (cid(entry, n) = 10000 + entry * 100 + n).
SPECIMENS = [
    ("buttons", "Standard", 10101, ["rest", "hover", "focus", "pressed"]),
    ("buttons", "Primary", 10102, ["rest", "hover", "focus", "pressed"]),
    ("buttons", "Danger", 10103, ["rest", "hover", "focus", "pressed"]),
    ("buttons", "Quiet", 10104, ["rest", "hover", "focus", "pressed"]),
    ("buttons", "Tinted", 10105, ["rest", "hover", "focus", "pressed"]),
    ("buttons", "Icon", 10122, ["rest", "hover", "focus", "pressed"]),
    ("toggles", "Checkbox", 10601, ["rest", "hover", "focus", "pressed"]),
    ("toggles", "Switch", 10604, ["rest", "hover", "focus", "pressed"]),
    ("sliders", "Slider", 10701, ["rest", "hover", "focus"]),
    ("tabs", "Tab", 10302, ["rest", "hover", "focus", "pressed"]),
    ("lists", "List row", 10403, ["rest", "hover", "focus", "pressed"]),
    ("text-fields", "Text field", 10801, ["rest", "hover", "focus"]),
]
# Disabled buttons sit beside an enabled twin of the same variant.
DISABLED = [("buttons", "Standard", 10131, 10101), ("buttons", "Primary", 10132, 10102)]
ERROR = ("text-fields", "Text field", 10802, 10801)
# Roving groups: the arrow that moves on, and the group's member IDs.
ROVING = {
    10302: ("right", (10301, 10302, 10303)),
    10403: ("down", (10401, 10402, 10403, 10404, 10405)),
}
STATES = ["rest", "hover", "pressed", "focus", "disabled", "error"]
PAD = 5  # past the focus ring (3 pt) and control shadows, short of neighbours
AWAY = (940, 590)  # empty page area, bottom right


class Gallery:
    def __init__(self, page: str, theme: str, tmp: Path):
        self.sock = tmp / f"{page}-{theme}.sock"
        env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
        self.proc = subprocess.Popen(
            [str(GALLERY), "--entry", page, "--theme", theme, "--size", "960x640",
             "--socket", str(self.sock), "--control-stdin"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, env=env)
        self.reader = LineReader(self.proc)
        ready = self.reader.until("Listening")
        assert ready == f"Listening {self.sock}", ready
        self.tmp = tmp

    def control(self, line: str) -> None:
        self.proc.stdin.write((line + "\n").encode())
        self.proc.stdin.flush()
        reply = self.reader.until("CONTROL")
        assert reply.startswith("CONTROL_OK"), (line, reply)

    def client(self, *args: str) -> dict:
        done = subprocess.run([str(CLIENT), str(self.sock), *args], capture_output=True, text=True, timeout=30)
        assert done.returncode == 0, (args, done.stdout, done.stderr)
        return json.loads(done.stdout)

    def bounds(self, eid: int) -> dict:
        for e in self.client("inspect")["elements"]:
            if e["id"] == eid:
                return e["bounds"]
        raise AssertionError(f"element {eid} not found")

    def focused(self):
        path = self.client("raw", '{"op":"focus"}').get("path") or []
        return path[0]["id"] if path else None

    def settle(self) -> None:
        time.sleep(0.45)  # state transitions finish (default motion is under 300 ms)

    def shot(self, b: dict):
        png = self.tmp / "frame.png"
        self.client("capture", "--out", str(png))
        w, h, rgb = DECODE_PNG(png)
        x0, y0 = max(int(b["x"]) - PAD, 0), max(int(b["y"]) - PAD, 0)
        x1, y1 = min(int(b["x"] + b["width"]) + PAD, w), min(int(b["y"] + b["height"]) + PAD, h)
        rows = [rgb[(y * w + x0) * 3:(y * w + x1) * 3] for y in range(y0, y1)]
        return (x1 - x0, y1 - y0, b"".join(rows))

    def close(self) -> None:
        try:
            self.control("quit")
            self.proc.wait(timeout=15)
        finally:
            if self.proc.poll() is None:
                self.proc.kill()


def centre(b: dict) -> str:
    return f"{b['x'] + b['width'] / 2:.1f} {b['y'] + b['height'] / 2:.1f}"


def capture_page(page: str, theme: str, tmp: Path) -> dict:
    out = {}
    g = Gallery(page, theme, tmp)
    try:
        for spage, label, eid, states in SPECIMENS:
            if spage != page:
                continue
            b = g.bounds(eid)
            for state in states:
                g.control("hover %d %d" % AWAY)
                if state == "hover":
                    g.control(f"hover {centre(b)}")
                elif state == "pressed":
                    g.control(f"hover {centre(b)}")
                    g.control(f"down {centre(b)}")
                elif state == "focus":
                    # Tab into the control; in a roving group (tab strip,
                    # list) Tab lands on its current item and arrows move on.
                    arrow, group = ROVING.get(eid, (None, ()))
                    for _ in range(120):
                        f = g.focused()
                        if f == eid:
                            break
                        g.control(f"key {arrow}" if f in group else "key tab")
                    assert g.focused() == eid, f"keyboard never reached {label} ({eid})"
                g.settle()
                out[(label, state)] = g.shot(b)
                if state == "pressed":
                    g.control("hover %d %d" % AWAY)  # release away: nothing fires
                    g.control("up %d %d" % AWAY)
                if state == "focus":
                    g.control("key escape")
        for dpage, label, did, twin in DISABLED:
            if dpage == page:
                g.control("hover %d %d" % AWAY)
                g.settle()
                out[(label, "disabled")] = g.shot(g.bounds(did))
        if ERROR[0] == page:
            g.control("hover %d %d" % AWAY)
            g.settle()
            out[(ERROR[1], "error")] = g.shot(g.bounds(ERROR[2]))
    finally:
        g.close()
    return out


def differs(a, b) -> int:
    if (a[0], a[1]) != (b[0], b[1]):
        return 1 << 30
    return sum(1 for i in range(0, len(a[2]), 3) if a[2][i:i + 3] != b[2][i:i + 3])


def sheet(theme: str, shots: dict, out: Path) -> None:
    try:
        from PIL import Image, ImageDraw, ImageFont
    except ImportError:
        print("Pillow not installed: skipping the labelled sheet")
        return
    labels = []
    for _, label, _, _ in SPECIMENS:
        if label not in labels:
            labels.append(label)
    cw = max(s[0] for s in shots.values()) + 16
    ch = max(s[1] for s in shots.values()) + 12
    lw, top = 110, 28
    bg = (255, 255, 255) if theme == "light" else (22, 24, 28)
    fg = (40, 45, 55) if theme == "light" else (220, 223, 228)
    img = Image.new("RGB", (lw + cw * len(STATES), top + ch * len(labels)), bg)
    d = ImageDraw.Draw(img)
    try:
        font = ImageFont.truetype(str(ROOT / "assets/fonts/inter/InterVariable.ttf"), 13)
    except OSError:
        font = ImageFont.load_default()
    for c, st in enumerate(STATES):
        d.text((lw + c * cw + 6, 8), st, fill=fg, font=font)
    for r, label in enumerate(labels):
        d.text((8, top + r * ch + ch // 2 - 8), label, fill=fg, font=font)
        for c, st in enumerate(STATES):
            s = shots.get((label, st))
            if s:
                img.paste(Image.frombytes("RGB", (s[0], s[1]), s[2]), (lw + c * cw + 6, top + r * ch + 6))
    img.save(out)


def main() -> int:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    out = Path(args[0] if args else ROOT / "build" / "state-specimens").resolve()
    if "--no-build" not in sys.argv:
        for name in ("controls-gallery", "dagda-client"):
            subprocess.run([str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples" / name),
                            f"-collection:dagda={ROOT}", f"-out:{ROOT / 'build' / (name + EXE)}"], check=True)
    pages = []
    for p, *_ in SPECIMENS + DISABLED + [ERROR]:
        if p not in pages:
            pages.append(p)
    index, failures = [], []
    with tempfile.TemporaryDirectory(prefix="dagda-states.") as td:
        tmp = Path(td)
        for theme in ("light", "dark"):
            shots = {}
            for page in pages:
                shots.update(capture_page(page, theme, tmp))
            (out / theme).mkdir(parents=True, exist_ok=True)
            for (label, state), s in shots.items():
                name = f"{label.lower().replace(' ', '-')}-{state}.png"
                (out / theme / name).write_bytes(encode_png(*s))
                index.append({"theme": theme, "control": label, "state": state, "file": f"{theme}/{name}"})
            for (label, state), s in shots.items():
                if state in ("hover", "pressed", "focus") and differs(s, shots[(label, "rest")]) == 0:
                    failures.append(f"{theme} {label}: {state} looks the same as rest")
            for _, label, _, _ in DISABLED:
                if differs(shots[(label, "disabled")], shots[(label, "rest")]) == 0:
                    failures.append(f"{theme} {label}: disabled looks the same as enabled")
            if differs(shots[(ERROR[1], "error")], shots[(ERROR[1], "rest")]) == 0:
                failures.append(f"{theme}: the error field looks like the plain field")
            sheet(theme, shots, out / f"specimens-{theme}.png")
    (out / "specimens.json").write_text(json.dumps(index, indent=2) + "\n")
    for f in failures:
        print("FAIL", f)
    print(f"state specimens: {len(index)} crops in {out}" + (f", {len(failures)} failed" if failures else ", all states distinct"))
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
