#!/usr/bin/env python3
"""Acceptance test for App.chrome_font and the desktop UI font (#307).

Runs the real chrome-font example over --control-stdin and reads its frame
through a separate dagda-client process:

  - With chrome_font.size = 13, every menu row (menu bar dropdown, submenu,
    context menu) is 26 points tall, and the menu item's text is as tall as
    the same words on the 13-point toolbar label, pixel for pixel, with its
    ink inside its row.
  - With --menu-size 0 the host keeps its original 30-point rows.
  - The driver's appearance op and System_Appearance report the desktop's
    interface font (DAGDA_APPEARANCE_UI_FONT pins it here, so the test never
    depends on this machine's desktop), and the app shows it.

Screenshots are kept in the evidence directory (argv[1] or
build/chrome-font-<driver>).
"""

import contextlib
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import DeadlineLineReader, decode_png_rgb, stop_process  # noqa: E402

EXE = ".exe" if os.name == "nt" else ""
ODIN = str(ROOT / ("scripts/odin.ps1" if os.name == "nt" else "scripts/odin.sh"))
WAIT_S = 10.0
UI_FONT = "Liberation Serif 11"


def check(name: str, ok: bool, detail="") -> None:
    if not ok:
        raise AssertionError(f"FAIL {name}: {detail}")
    print(f"ok   {name}")


class App:
    def __init__(self, app: Path, client: Path, out: Path, sock_dir: Path, tag: str, args: list[str]) -> None:
        self.client, self.out, self.tag = client, out, tag
        self.sock = sock_dir / f"{tag}.sock"
        env = dict(os.environ, DAGDA_APPEARANCE_UI_FONT=UI_FONT)
        self.proc = subprocess.Popen([str(app), "--size", "480x300", "--socket", str(self.sock), "--control-stdin", *args],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, cwd=ROOT, env=env)
        try:
            self.reader = DeadlineLineReader(self.proc.stdout)
            while True:
                line = self.reader.read_line("startup", timeout=10.0)
                if line.startswith("Listening "):
                    break
        except BaseException:
            stop_process(self.proc)
            raise

    def control(self, command: str) -> str:
        self.proc.stdin.write((command + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        while True:
            line = self.reader.read_line(f"control {command}", timeout=5.0)
            if line.startswith("CONTROL_"):
                assert line.startswith("CONTROL_OK"), f"{command!r} -> {line!r}"
                return line

    def client_json(self, *args: str) -> dict:
        proc = subprocess.run([str(self.client), str(self.sock), *args], capture_output=True, timeout=10)
        reply = json.loads(proc.stdout)
        assert reply.get("ok"), reply
        return reply

    def by_role(self) -> dict[str, dict]:
        return {el["role"]: el for el in self.client_json("inspect")["elements"]}

    def wait(self, what: str, predicate) -> dict[str, dict]:
        start = time.monotonic()
        while True:
            els = self.by_role()
            if predicate(els):
                return els
            assert time.monotonic() - start < WAIT_S, f"timed out waiting for {what}"
            time.sleep(0.02)

    def click(self, el: dict, right=False) -> None:
        b = el["bounds"]
        verb = "right-click" if right else "click"
        self.control(f"{verb} {b['x'] + b['width'] / 2:.2f} {b['y'] + b['height'] / 2:.2f}")

    def screenshot(self, name: str):
        # A round trip first, so the frame that opened the popup is presented.
        self.control("window-info")
        path = self.out / f"{self.tag}-{name}.png"
        self.control(f"screenshot {path}")
        return decode_png_rgb(path)

    def scale(self) -> float:
        info = self.control("window-info")
        win = info.split(" win=")[1].split(" ")[0].split("x")
        out_px = info.split(" output=")[1].split(" ")[0].split("x")
        return int(out_px[0]) / int(win[0])

    def close(self) -> int:
        try:
            self.control("quit")
            return self.proc.wait(timeout=5)
        except Exception:
            return -1
        finally:
            stop_process(self.proc)


def ink_rows(shot, bounds: dict, scale: float) -> tuple[int, int, int, int] | None:
    """Top, bottom, left and right output pixel of the text in bounds (one
    point in from each edge): pixels clearly brighter than the corner."""
    w, _h, rgb = shot
    x0, y0 = int((bounds["x"] + 1) * scale), int((bounds["y"] + 1) * scale)
    x1, y1 = int((bounds["x"] + bounds["width"] - 1) * scale), int((bounds["y"] + bounds["height"] - 1) * scale)

    def lum(x, y):
        i = (y * w + x) * 3
        return rgb[i] + rgb[i + 1] + rgb[i + 2]

    bg = lum(x0, y0)
    top = bottom = left = right = None
    for y in range(y0, y1):
        for x in range(x0, x1):
            if lum(x, y) > bg + 150:
                top = y if top is None else top
                bottom = y
                left = x if left is None else min(left, x)
                right = x if right is None else max(right, x)
    return None if top is None else (top, bottom, left, right)


def rows_fit(shot, els: dict, roles: list[str], scale: float) -> bool:
    for role in roles:
        b = els[role]["bounds"]
        ink = ink_rows(shot, b, scale)
        if ink is None or ink[0] <= b["y"] * scale + 1 or ink[1] >= (b["y"] + b["height"]) * scale - 2:
            print(f"     {role}: ink {ink} vs row {b}")
            return False
    return True


def sized_scenario(f: App) -> None:
    scale = f.scale()
    ap = f.client_json("raw", '{"op":"appearance"}')
    check("appearance op reports the desktop UI font", ap.get("ui_font_family") == "Liberation Serif" and ap.get("ui_font_size") == 11, ap)
    els = f.by_role()
    check("the app shows System_Appearance's font", els["status.font"]["text"] == "Desktop UI font: Liberation Serif 11 pt", els["status.font"])
    titles = [el for el in f.client_json("inspect")["elements"] if el["role"] == "menu.title"]
    check("menu bar titles keep the 32-point bar", all(t["bounds"]["y"] >= 0 and t["bounds"]["y"] + t["bounds"]["height"] <= 32 for t in titles), titles)

    f.click(titles[0])
    els = f.wait("File open", lambda e: e["file.sample"]["bounds"]["width"] > 0)
    items = ["file.sample", "file.save", "file.recent"]
    check("13-point menu rows are 26 points tall", all(els[r]["bounds"]["height"] == 26 for r in items), [els[r]["bounds"] for r in items])
    shot = f.screenshot("file")
    menu_ink = ink_rows(shot, els["file.sample"]["bounds"], scale)
    label_ink = ink_rows(shot, els["toolbar.sample"]["bounds"], scale)
    check("menu text and the 13-point label are both painted", menu_ink is not None and label_ink is not None, (menu_ink, label_ink))
    menu_h, label_h = menu_ink[1] - menu_ink[0] + 1, label_ink[1] - label_ink[0] + 1
    check("menu item text is as tall as the 13-point control label", abs(menu_h - label_h) <= 1, (menu_h, label_h))
    check("and as wide", abs((menu_ink[3] - menu_ink[2]) - (label_ink[3] - label_ink[2])) <= 2, (menu_ink, label_ink))
    check("no menu row clips its text", rows_fit(shot, els, items, scale))

    f.control("key up")  # wraps to Recent
    f.control("key right")
    els = f.wait("Recent open", lambda e: e["recent.first"]["bounds"]["width"] > 0)
    check("submenu rows follow the size", all(els[r]["bounds"]["height"] == 26 for r in ("recent.first", "recent.second")))
    shot = f.screenshot("submenu")
    check("no submenu row clips its text", rows_fit(shot, els, ["recent.first", "recent.second"], scale))
    f.control("key escape")
    f.control("key escape")
    f.wait("menus closed", lambda e: e["file.sample"]["bounds"]["width"] == 0)

    f.click(els["status.font"], right=True)
    els = f.wait("context menu open", lambda e: e["status.reset"]["bounds"]["width"] > 0)
    check("context menu rows follow the size", els["status.reset"]["bounds"]["height"] == 26, els["status.reset"])
    shot = f.screenshot("context")
    check("no context menu row clips its text", rows_fit(shot, els, ["status.reset", "status.info"], scale))
    f.control("key escape")


def default_scenario(f: App) -> None:
    titles = [el for el in f.client_json("inspect")["elements"] if el["role"] == "menu.title"]
    f.click(titles[0])
    els = f.wait("File open", lambda e: e["file.sample"]["bounds"]["width"] > 0)
    check("with no chrome size the rows stay 30 points", all(els[r]["bounds"]["height"] == 30 for r in ("file.sample", "file.save", "file.recent")))
    f.screenshot("file")


def main() -> int:
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / f"chrome-font-{os.environ['SDL_VIDEODRIVER']}"
    out = out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    with contextlib.ExitStack() as stack:
        bin_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dagda-chrome-font-bin.")))
        sock_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dagda-chrome-font.")))
        os.chmod(sock_dir, 0o700)
        app, client = bin_dir / f"chrome-font{EXE}", bin_dir / f"dagda-client{EXE}"
        for name, path in (("chrome-font", app), ("dagda-client", client)):
            subprocess.check_call([ODIN, "build", f"examples/{name}", "-collection:dagda=.", f"-out:{path}"], cwd=ROOT)
        print(f"SDL_VIDEODRIVER={os.environ['SDL_VIDEODRIVER']} evidence={out}")
        for tag, args, scenario in (("sized", [], sized_scenario), ("default", ["--menu-size", "0"], default_scenario)):
            f = App(app, client, out, sock_dir, tag, args)
            try:
                scenario(f)
            finally:
                code = f.close()
            check(f"{tag}: window exits 0", code == 0, code)
    print("All chrome-font checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
