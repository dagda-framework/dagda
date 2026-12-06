#!/usr/bin/env python3
"""Drives the deck-menus fixture through a running window: checked menu
items (#126) and submenus three levels deep (#134).

    SDL_VIDEODRIVER=dummy python3 examples/deck-menus/tests/e2e_deck_menus.py
    SDL_VIDEODRIVER=offscreen python3 examples/deck-menus/tests/e2e_deck_menus.py

Input reaches the window as SDL events injected over --control-stdin. A
separate dagda-client process reads the semantic frame over --socket and
invokes commands as a driver. Each check prints one line; screenshots go to
build/deck-menus-<driver>/ (or the directory given as the first argument).

DAGDA_REPO points at a Dagda checkout when this file lives outside one, and
ODIN at a compiler when the checkout has none installed.
"""

import contextlib
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(os.environ["DAGDA_REPO"]).resolve() if os.environ.get("DAGDA_REPO") else Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import DeadlineLineReader, decode_png_rgb, rgb_close, stop_process  # noqa: E402

ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
EXE = ".exe" if os.name == "nt" else ""
PRIMARY = "cmd" if sys.platform == "darwin" else "ctrl"
WAIT_S = 3.0
# sdlhost MENU_ITEM_ENABLED_TEXT and the check column (MENU_CHECK_X/W).
MARK_RGB = (242, 246, 252)
CHECK_X0, CHECK_X1 = 11, 25

LIGHT, DARK, APPLY = 10, 11, 12
LAYOUT, ARRANGE, DELETE = 20, 21, 22
L_TITLE, L_CONTENT, L_SECTION = 30, 31, 32
FRONT, BACK, ALIGN = 40, 41, 42
A_LEFT, A_CENTER = 50, 51
HIGHLIGHT_RGB = (58, 118, 212)  # sdlhost MENU_ITEM_HIGHLIGHT_BG


class Fixture:
    def __init__(self, app: Path, client: Path, out: Path, sock_dir: Path) -> None:
        self.client, self.out = client, out
        os.chmod(sock_dir, 0o700)
        self.sock = sock_dir / "deck.sock"
        self.lines: list[str] = []
        self.proc = subprocess.Popen([str(app), "--size", "640x360", "--socket", str(self.sock), "--control-stdin"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, cwd=ROOT)
        try:
            self.reader = DeadlineLineReader(self.proc.stdout)
            ready = self.reader.read_line("startup", timeout=10.0)
            assert ready == f"Listening {self.sock}", ready
        except BaseException:
            stop_process(self.proc)  # never leave the window running
            raise

    def control(self, command: str) -> str:
        self.proc.stdin.write((command + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        while True:
            line = self.reader.read_line(f"control {command}", timeout=5.0)
            if line.startswith("CONTROL_"):
                assert line.startswith("CONTROL_OK"), f"{command!r} -> {line!r}"
                return line
            self.lines.append(line)  # ACTION/COMMIT printed before the reply

    def inspect(self) -> list[dict]:
        proc = subprocess.run([str(self.client), str(self.sock), "inspect"], capture_output=True, timeout=10)
        reply = json.loads(proc.stdout)
        assert reply.get("ok"), reply
        return reply["elements"]

    def invoke(self, el_id: int) -> dict:
        proc = subprocess.run([str(self.client), str(self.sock), "invoke", str(el_id), "activate"], capture_output=True, timeout=10)
        return json.loads(proc.stdout)

    def by_id(self) -> dict[int, dict]:
        return {el["id"]: el for el in self.inspect()}

    def wait(self, what: str, predicate) -> dict[int, dict]:
        start = time.monotonic()
        while True:
            els = self.by_id()
            if predicate(els):
                return els
            assert time.monotonic() - start < WAIT_S, f"timed out after {WAIT_S}s waiting for {what}"
            time.sleep(0.01)

    def click_el(self, el: dict) -> None:
        b = el["bounds"]
        self.control(f"click {b['x'] + b['width'] / 2:.2f} {b['y'] + b['height'] / 2:.2f}")

    def move_el(self, el: dict) -> None:
        b = el["bounds"]
        self.control(f"move {b['x'] + b['width'] / 2:.2f} {b['y'] + b['height'] / 2:.2f}")

    def title(self, text: str) -> dict:
        return next(el for el in self.inspect() if el["role"] == "menu.title" and el["text"] == text)

    def drain(self) -> list[str]:
        """Lines the app printed up to now, after a round trip that flushes them."""
        self.control("window-info")
        out, self.lines = self.lines, []
        return out

    def screenshot(self, name: str):
        path = self.out / name
        self.control(f"screenshot {path}")
        return decode_png_rgb(path)

    def close(self) -> int:
        """Quit the window and return its exit status, or -1 if it would not
        quit cleanly; the child is always stopped."""
        try:
            self.control("quit")
            return self.proc.wait(timeout=5)
        except Exception:
            return -1
        finally:
            stop_process(self.proc)


def checked(els: dict, el_id: int):
    return els[el_id].get("checked")


def mark_pixels(shot, row: dict, scale: float) -> int:
    w, h, rgb = shot
    b = row["bounds"]
    count = 0
    for y in range(int(b["y"] * scale), int((b["y"] + b["height"]) * scale)):
        for x in range(int((b["x"] + CHECK_X0) * scale), int((b["x"] + CHECK_X1) * scale)):
            i = (y * w + x) * 3
            if rgb_close((rgb[i], rgb[i + 1], rgb[i + 2]), MARK_RGB, tol=2):
                count += 1
    return count


def check(name: str, ok: bool, detail="") -> None:
    print(f"{'PASS' if ok else 'FAIL'} {name}" + (f": {detail}" if detail and not ok else ""))
    if not ok:
        raise SystemExit(1)


def scenario(f: Fixture) -> None:
    els = f.by_id()
    check("initial inspect: Dark checked, Light unchecked, ordinary command has no key",
          checked(els, DARK) is True and checked(els, LIGHT) is False and "checked" not in els[APPLY],
          {k: els[k] for k in (LIGHT, DARK, APPLY)})
    check("labels are the app's text, unchanged by the state",
          [els[k]["text"] for k in (LIGHT, DARK, APPLY)] == ["Light", "Dark", "Apply to All Slides"])
    check("a closed menu's items have zero bounds and still report state", els[DARK]["bounds"]["width"] == 0)

    # Pointer: open Design, see the mark on Dark only, choose Light.
    f.click_el(f.title("Design"))
    els = f.wait("Design open", lambda e: e[DARK]["bounds"]["width"] > 0)
    info = f.control("window-info")
    win = info.split(" win=")[1].split(" ")[0].split("x")
    out = info.split(" output=")[1].split(" ")[0].split("x")
    scale = int(out[0]) / int(win[0])
    shot = f.screenshot("design-dark.png")
    dark_px, light_px, apply_px = (mark_pixels(shot, els[k], scale) for k in (DARK, LIGHT, APPLY))
    check("screenshot: mark painted in Dark's check column only",
          dark_px >= 8 and light_px == 0 and apply_px == 0, (dark_px, light_px, apply_px))
    f.move_el(els[LIGHT])
    f.click_el(els[LIGHT])
    els = f.wait("Light checked", lambda e: checked(e, LIGHT) is True)
    check("pointer: choosing Light moves the mark at the next rebuild and closes the menu",
          checked(els, DARK) is False and els[LIGHT]["bounds"]["width"] == 0)
    check("pointer: one local activation", f.drain() == ["ACTION light origin=local"])

    # Keyboard: F10 opens Design on Light, Down to Dark, Enter.
    f.control("key f10")
    f.wait("Design open by keyboard", lambda e: e[DARK]["bounds"]["width"] > 0)
    shot = f.screenshot("design-light.png")
    els = f.by_id()
    check("screenshot: the mark moved to Light",
          mark_pixels(shot, els[LIGHT], scale) >= 8 and mark_pixels(shot, els[DARK], scale) == 0)
    f.control("key down")
    f.control("key enter")
    els = f.wait("Dark checked", lambda e: checked(e, DARK) is True)
    check("keyboard: Enter on Dark checks Dark and unchecks Light", checked(els, LIGHT) is False)
    check("keyboard: one local activation", f.drain() == ["ACTION dark origin=local"])

    # An ordinary command stays ordinary and leaves the choice alone.
    f.control("key f10")
    f.control("key up")
    f.control("key enter")
    els = f.wait("apply counted", lambda e: "applied=1 " in e[2]["text"])
    check("ordinary command: activates once, choice unchanged, no checked key",
          f.drain() == ["ACTION apply origin=local"] and checked(els, DARK) is True and "checked" not in els[APPLY])

    # Driver: invoke Light from a separate process.
    reply = f.invoke(LIGHT)
    check("driver: invoke accepted", reply.get("ok") is True, reply)
    els = f.wait("Light checked by driver", lambda e: checked(e, LIGHT) is True)
    check("driver: the mark follows a driver activation", checked(els, DARK) is False)
    check("driver: one driver activation", f.drain() == ["ACTION light origin=driver"])

    # The title field keeps the keyboard through all of it.
    title = next(el for el in f.inspect() if el["role"] == "deck.title")
    f.click_el(title)
    f.control("key end")
    f.control("text X")
    f.control("key f10")
    f.control("key escape")
    f.control("text Y")
    check("menus never take the title field's keyboard", f.drain() == ["COMMIT text=DeckX", "COMMIT text=DeckXY"])


def is_open(els: dict, el_id: int) -> bool:
    return els[el_id]["bounds"]["width"] > 0


def submenu_scenario(f: Fixture, scale: float) -> None:
    """#134: Slide > Layout and Slide > Arrange > Align, three levels."""
    els = f.by_id()
    check("inspect: parents say submenu and have no action",
          all(els[k].get("submenu") is True and els[k]["actions"] == [] for k in (LAYOUT, ARRANGE, ALIGN)),
          {k: els[k] for k in (LAYOUT, ARRANGE, ALIGN)})
    check("inspect: nested items name their parent; the current layout is checked",
          els[L_TITLE].get("menu_parent") == LAYOUT and els[ALIGN].get("menu_parent") == ARRANGE
          and els[A_CENTER].get("menu_parent") == ALIGN and checked(els, L_TITLE) is True
          and checked(els, L_SECTION) is False, {k: els[k] for k in (L_TITLE, L_SECTION, A_CENTER)})
    check("inspect: top-level commands keep the old shape",
          "submenu" not in els[DELETE] and "menu_parent" not in els[DELETE] and "menu_parent" not in els[LAYOUT])
    check("inspect: closed submenus list their items with zero bounds",
          not any(is_open(els, k) for k in (L_TITLE, FRONT, A_CENTER)))

    # Pointer: open Slide, hover Layout (opens), move in, click Section Header.
    f.click_el(f.title("Slide"))
    els = f.wait("Slide open", lambda e: is_open(e, LAYOUT))
    f.move_el(els[LAYOUT])
    els = f.wait("Layout opened by hover", lambda e: is_open(e, L_SECTION))
    check("pointer: the submenu opens beside its parent row",
          els[L_TITLE]["bounds"]["x"] >= els[LAYOUT]["bounds"]["x"] + els[LAYOUT]["bounds"]["width"] - 8
          and els[L_TITLE]["bounds"]["y"] == els[LAYOUT]["bounds"]["y"])
    f.move_el(els[L_SECTION])
    f.click_el(els[L_SECTION])
    els = f.wait("Section checked", lambda e: checked(e, L_SECTION) is True)
    check("pointer: one local activation, the whole chain closes, the check moves",
          f.drain() == ["ACTION layout-section origin=local"] and not is_open(els, LAYOUT)
          and not is_open(els, L_SECTION) and checked(els, L_TITLE) is False)

    # Pointer, three levels: hover Arrange, then Align, screenshot the chain.
    f.click_el(f.title("Slide"))
    els = f.wait("Slide open", lambda e: is_open(e, ARRANGE))
    f.move_el(els[ARRANGE])
    els = f.wait("Arrange open", lambda e: is_open(e, ALIGN))
    f.move_el(els[ALIGN])
    els = f.wait("Align open", lambda e: is_open(e, A_CENTER))
    f.move_el(els[A_CENTER])
    w, h, rgb = f.screenshot("slide-arrange-align.png")
    b = els[A_CENTER]["bounds"]
    x, y = int((b["x"] + b["width"] - 12) * scale), int((b["y"] + b["height"] / 2) * scale)
    i = (y * w + x) * 3
    check("screenshot: the third level paints its highlighted row",
          rgb_close((rgb[i], rgb[i + 1], rgb[i + 2]), HIGHLIGHT_RGB, tol=2), (rgb[i], rgb[i + 1], rgb[i + 2]))
    f.control("key escape")
    els = f.wait("chain closed", lambda e: not is_open(e, A_CENTER) and not is_open(e, ARRANGE))
    check("Escape closes the whole chain and runs nothing", f.drain() == [])

    # Keyboard: F10, Right to Slide, Down to Arrange, Right in, Down skips the
    # disabled Send to Back, Right into Align, Left back out, Right, Down, Enter.
    f.control("key f10")
    f.control("key right")
    f.control("key down")
    f.control("key right")
    els = f.wait("Arrange open by keyboard", lambda e: is_open(e, FRONT))
    f.control("key down")
    f.control("key right")
    els = f.wait("Align open by keyboard", lambda e: is_open(e, A_LEFT))
    f.control("key left")
    els = f.wait("Left closes only Align", lambda e: not is_open(e, A_LEFT) and is_open(e, FRONT))
    f.control("key right")
    f.control("key down")
    f.control("key enter")
    els = f.wait("all closed", lambda e: not is_open(e, ARRANGE))
    check("keyboard: Enter three levels down runs Center once", f.drain() == ["ACTION align-center origin=local"])

    # The nested command's shortcut works with every menu closed.
    f.control(f"key {PRIMARY}+b")
    check("shortcut: a nested command's chord activates it once", f.drain() == ["ACTION align-center origin=local"])

    # Driver: invoke a nested command directly; a parent is not a command.
    reply = f.invoke(L_CONTENT)
    check("driver: invoking a nested command succeeds", reply.get("ok") is True, reply)
    f.wait("Content checked", lambda e: checked(e, L_CONTENT) is True)
    check("driver: one driver activation", f.drain() == ["ACTION layout-content origin=driver"])
    reply = f.invoke(LAYOUT)
    check("driver: a parent cannot be invoked", reply.get("ok") is False, reply)
    check("driver: nothing ran", f.drain() == [])

    # The title field kept the keyboard throughout.
    f.control("text Z")
    check("submenus never take the title field's keyboard", f.drain() == ["COMMIT text=DeckXYZ"])


def main() -> int:
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / f"deck-menus-{os.environ['SDL_VIDEODRIVER']}"
    out = out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    # Binaries and the socket live in temporary directories removed on every
    # exit path; only the screenshots in `out` are kept.
    with contextlib.ExitStack() as stack:
        bin_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dagda-deck-bin.")))
        sock_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dagda-deck.")))
        app, client = bin_dir / f"deck-menus{EXE}", bin_dir / f"dagda-client{EXE}"
        for name, path in (("deck-menus", app), ("dagda-client", client)):
            subprocess.check_call([ODIN, "build", f"examples/{name}", "-collection:dagda=.", f"-out:{path}"], cwd=ROOT)
        print(f"SDL_VIDEODRIVER={os.environ['SDL_VIDEODRIVER']} evidence={out}")
        f = Fixture(app, client, out, sock_dir)
        try:
            scenario(f)
            info = f.control("window-info")
            win = info.split(" win=")[1].split(" ")[0].split("x")
            out_px = info.split(" output=")[1].split(" ")[0].split("x")
            submenu_scenario(f, int(out_px[0]) / int(win[0]))
        finally:
            code = f.close()  # stops the child before its directories go away
        check("window exits 0", code == 0, code)
    print("All deck-menus checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
