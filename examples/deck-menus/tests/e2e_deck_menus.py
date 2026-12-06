#!/usr/bin/env python3
"""Drives the deck-menus fixture through a running window.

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
    els = f.wait("apply counted", lambda e: e[2]["text"].endswith("applied=1"))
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
        finally:
            code = f.close()  # stops the child before its directories go away
        check("window exits 0", code == 0, code)
    print("All deck-menus checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
