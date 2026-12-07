#!/usr/bin/env python3
"""Drives the object-menu fixture: Shift+F10 and the Menu key open the context
menu of the object the app selected on a canvas (#265).

    SDL_VIDEODRIVER=dummy python3 examples/object-menu/tests/e2e_object_menu.py
    SDL_VIDEODRIVER=offscreen python3 examples/object-menu/tests/e2e_object_menu.py

Pointer and key input reach the window as SDL events over --control-stdin. A
separate dagda-client process reads the semantic frame and keyboard focus over
--socket, invokes commands, and sends keys through the driver's input op.
Screenshots go to build/object-menu-<driver>/ (or the first argument).

DAGDA_REPO points at a Dagda checkout when this file lives outside one, and
ODIN at a compiler when the checkout has none installed.
"""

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
WAIT_S = 3.0
HIGHLIGHT_RGB = (58, 118, 212)  # sdlhost MENU_ITEM_HIGHLIGHT_BG

CANVAS, PICTURE, TEXTBOX, NOTES = 1, 30, 31, 40
DELETE, KEY_MENUS = 60, 61
PIC_CUT, PIC_LOCK, PIC_ARRANGE, PIC_FRONT, PIC_BACK = 300, 301, 302, 303, 304
BOX_EDIT, NOTES_CLEAR = 310, 400


class Fixture:
    def __init__(self, app: Path, client: Path, out: Path, sock_dir: Path) -> None:
        self.client, self.out = client, out
        os.chmod(sock_dir, 0o700)
        self.sock = sock_dir / "object-menu.sock"
        self.lines: list[str] = []
        self.proc = subprocess.Popen([str(app), "--size", "640x360", "--socket", str(self.sock), "--control-stdin"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, cwd=ROOT)
        try:
            self.reader = DeadlineLineReader(self.proc.stdout)
            ready = self.reader.read_line("startup", timeout=10.0)
            assert ready == f"Listening {self.sock}", ready
        except BaseException:
            stop_process(self.proc)
            raise

    # Local input, as a person's.
    def control(self, command: str) -> str:
        self.proc.stdin.write((command + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        while True:
            line = self.reader.read_line(f"control {command}", timeout=5.0)
            if line.startswith("CONTROL_"):
                assert line.startswith("CONTROL_OK"), f"{command!r} -> {line!r}"
                return line
            self.lines.append(line)

    def drain(self) -> list[str]:
        """Lines the app printed up to now, after a round trip that flushes them."""
        self.control("window-info")
        out, self.lines = self.lines, []
        return out

    # The driver: a separate process on the socket.
    def driver(self, *args: str) -> dict:
        proc = subprocess.run([str(self.client), str(self.sock), *args], capture_output=True, timeout=10)
        return json.loads(proc.stdout)

    def by_id(self) -> dict[int, dict]:
        reply = self.driver("inspect")
        assert reply.get("ok"), reply
        return {el["id"]: el for el in reply["elements"]}

    def focused(self) -> int | None:
        reply = self.driver("raw", '{"op":"focus"}')
        assert reply.get("ok"), reply
        return reply["path"][0]["id"] if reply["focused"] else None

    def driver_key(self, key: str) -> None:
        reply = self.driver("raw", json.dumps({"op": "input", "kind": "key", "key": key}))
        assert reply.get("ok") and reply.get("tracked"), reply
        seq = reply["seq"]
        self.wait_for(f"driver key {key} handled", lambda: self.driver("raw", '{"op":"about"}')["input_done"] >= seq)

    def wait_for(self, what: str, predicate):
        start = time.monotonic()
        while True:
            value = predicate()
            if value:
                return value
            assert time.monotonic() - start < WAIT_S, f"timed out after {WAIT_S}s waiting for {what}"
            time.sleep(0.01)

    def wait(self, what: str, predicate) -> dict[int, dict]:
        return self.wait_for(what, lambda: (lambda els: els if predicate(els) else None)(self.by_id()))

    def click(self, el_id: int) -> None:
        b = self.by_id()[el_id]["bounds"]
        self.control(f"click {b['x'] + b['width'] / 2:.2f} {b['y'] + b['height'] / 2:.2f}")

    def focus_canvas(self) -> None:
        for _ in range(6):
            if self.focused() == CANVAS:
                return
            self.control("key tab")
        raise AssertionError(f"Tab never reached the canvas (focus {self.focused()})")

    def screenshot(self, name: str):
        path = self.out / name
        self.control(f"screenshot {path}")
        return decode_png_rgb(path)

    def close(self) -> int:
        try:
            self.control("quit")
            return self.proc.wait(timeout=5)
        except Exception:
            return -1
        finally:
            stop_process(self.proc)


def is_open(els: dict, item: int) -> bool:
    return els[item]["bounds"]["width"] > 0


def status(els: dict) -> str:
    return next(el["text"] for el in els.values() if el["role"] == "deck.status")


def row_highlighted(shot, row: dict, scale: float) -> bool:
    w, _h, rgb = shot
    b = row["bounds"]
    x, y = int((b["x"] + b["width"] - 8) * scale), int((b["y"] + b["height"] / 2) * scale)
    i = (y * w + x) * 3
    return rgb_close((rgb[i], rgb[i + 1], rgb[i + 2]), HIGHLIGHT_RGB, tol=2)


def case_keyboard_menu_on_selected_picture(f: Fixture) -> None:
    f.click(PICTURE)
    f.focus_canvas()
    assert f.drain() == ["SELECTED id=30"], f.lines

    f.control("key shift+f10")
    els = f.wait("picture menu open", lambda e: is_open(e, PIC_CUT))
    asks = [l for l in f.drain() if l.startswith("ASK")]
    assert asks == ["ASK focused=1 has_focus=true answer=30"], asks
    cut, pic = els[PIC_CUT]["bounds"], els[PICTURE]["bounds"]
    # The popup's top-left is the picture's top-left (rows sit 2 points in
    # and below the popup's 4-point padding), and only the picture's menu is
    # open.
    assert (cut["x"], cut["y"]) == (pic["x"] + 2, pic["y"] + 4), (cut, pic)
    assert not is_open(els, BOX_EDIT) and not is_open(els, NOTES_CLEAR)
    shot = f.screenshot("picture-menu.png")
    scale = shot[0] / 640
    assert row_highlighted(shot, els[PIC_CUT], scale), "first enabled row is not painted highlighted"
    print("PASS  Shift+F10 opens the selected picture's menu at its top-left corner")

    f.control("key escape")
    els = f.wait("menu closed", lambda e: not is_open(e, PIC_CUT))
    assert f.focused() == CANVAS, f.focused()
    assert "selected=30" in status(els), status(els)
    assert not any(l.startswith("ACTION") for l in f.drain())
    shot = f.screenshot("picture-menu-closed.png")
    assert not row_highlighted(shot, els[PIC_CUT] | {"bounds": cut}, scale), "menu still painted after Escape"
    print("PASS  Escape keeps the canvas focused and the picture selected")

    # Menu key, keyboard navigation past the disabled row, into the submenu.
    f.control("key menu")
    f.wait("picture menu open by the Menu key", lambda e: is_open(e, PIC_CUT))
    f.control("key down")  # skips the disabled Lock
    f.control("key right")
    f.wait("Arrange submenu open", lambda e: is_open(e, PIC_FRONT))
    f.control("key down")
    f.control("key enter")
    els = f.wait("menu closed after the command", lambda e: not is_open(e, PIC_CUT) and not is_open(e, PIC_BACK))
    actions = [l for l in f.drain() if l.startswith("ACTION")]
    assert actions == ["ACTION picture.back target=30 origin=local"], actions
    assert f.focused() == CANVAS and "selected=30" in status(els)
    print("PASS  Menu key, Down, Right and Enter run Arrange > Send to Back once")


def case_driver_client(f: Fixture) -> None:
    f.click(TEXTBOX)
    f.focus_canvas()
    # The driver sends the same key through its input op and sees the result.
    f.driver_key("shift+f10")
    els = f.wait("text box menu open", lambda e: is_open(e, BOX_EDIT))
    box, edit = els[TEXTBOX]["bounds"], els[BOX_EDIT]["bounds"]
    assert (edit["x"], edit["y"]) == (box["x"] + 2, box["y"] + 4), (edit, box)
    f.driver_key("escape")
    f.wait("menu closed", lambda e: not is_open(e, BOX_EDIT))
    assert f.focused() == CANVAS
    f.driver_key("menu")
    f.wait("text box menu open by the Menu key", lambda e: is_open(e, BOX_EDIT))
    f.driver_key("enter")
    f.wait("menu closed", lambda e: not is_open(e, BOX_EDIT))
    assert [l for l in f.drain() if l.startswith("ACTION")] == ["ACTION textbox.edit target=31 origin=local"]
    # Commands stay invokable by ID, as for any context menu.
    reply = f.driver("invoke", str(PIC_CUT), "activate")
    assert reply.get("ok"), reply
    assert [l for l in f.drain() if l.startswith("ACTION")] == ["ACTION picture.cut target=30 origin=driver"]
    print("PASS  a separate driver client opens, navigates and closes the menu with input keys")


def case_removed_and_opt_out(f: Fixture) -> None:
    f.click(PICTURE)
    f.focus_canvas()
    f.control("key shift+f10")
    f.wait("picture menu open", lambda e: is_open(e, PIC_CUT))
    f.drain()
    # The driver deletes the picture while its menu is open: the menu closes
    # with it, and focus stays on the canvas.
    reply = f.driver("invoke", str(DELETE), "activate")
    assert reply.get("ok"), reply
    els = f.wait("menu closed with its target", lambda e: PICTURE not in e and not is_open(e, PIC_CUT))
    assert f.focused() == CANVAS, f.focused()
    assert "selected=-1" in status(els), status(els)
    f.control("key shift+f10")
    f.control("key menu")
    els = f.by_id()
    assert not any(is_open(els, i) for i in (PIC_CUT, BOX_EDIT, NOTES_CLEAR)), "a menu opened with no selection"
    asks = [l for l in f.drain() if l.startswith("ASK")]
    assert asks == ["ASK focused=1 has_focus=true answer=-1"] * 2, asks
    print("PASS  deleting the target closes its menu; with no selection nothing opens")

    f.click(TEXTBOX)
    reply = f.driver("invoke", str(KEY_MENUS), "activate")
    assert reply.get("ok"), reply
    f.wait("key menus off", lambda e: "key_menus=off" in status(e))
    f.control("key shift+f10")
    els = f.by_id()
    assert not is_open(els, BOX_EDIT), "opted-out app still got a menu"
    assert f.focused() == CANVAS, f.focused()
    assert "selected=31" in status(els), status(els)
    f.driver("invoke", str(KEY_MENUS), "activate")
    f.wait("key menus on", lambda e: "key_menus=on" in status(e))
    f.control("key shift+f10")
    f.wait("text box menu open again", lambda e: is_open(e, BOX_EDIT))
    f.control("key escape")
    print("PASS  the app opts out per key press and back in")


def case_field_and_ime(f: Fixture) -> None:
    f.click(PICTURE)
    f.click(NOTES)  # a text session in the notes field; the picture stays selected
    assert f.focused() == NOTES
    f.control("key shift+f10")
    els = f.wait("notes menu open", lambda e: is_open(e, NOTES_CLEAR))
    assert not is_open(els, PIC_CUT)
    f.control("key escape")
    f.wait("notes menu closed", lambda e: not is_open(e, NOTES_CLEAR))
    assert not any(l.startswith("ASK") for l in f.drain()), "the field's own menu must not ask the app"
    f.control("key end")
    f.control("preedit é")
    f.control("key shift+f10")
    f.control("key menu")
    els = f.by_id()
    assert not any(is_open(els, i) for i in (PIC_CUT, NOTES_CLEAR)), "a menu opened during composition"
    f.control("text é")
    lines = f.drain()
    assert "COMMIT id=40 text=Notesé" in lines, lines
    assert not any(l.startswith("ASK") for l in lines), lines
    assert f.focused() == NOTES
    print("PASS  a focused field keeps its own menu, and composition keeps precedence")


CASES = [
    case_keyboard_menu_on_selected_picture,
    case_driver_client,
    case_removed_and_opt_out,
    case_field_and_ime,
]


def main() -> int:
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    video = os.environ["SDL_VIDEODRIVER"]
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / f"object-menu-{video}"
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="dagda-object-menu-") as tmp:
        app, client = Path(tmp) / f"object-menu{EXE}", Path(tmp) / f"dagda-client{EXE}"
        for src, dst in (("examples/object-menu", app), ("examples/dagda-client", client)):
            subprocess.check_call([ODIN, "build", src, f"-collection:dagda={ROOT}", f"-out:{dst}"], cwd=ROOT)
        failed = 0
        for case in CASES:
            sock_dir = Path(tempfile.mkdtemp(prefix="om-", dir=tmp))
            f = Fixture(app, client, out, sock_dir)
            try:
                case(f)
            except (AssertionError, TimeoutError, EOFError, subprocess.TimeoutExpired, json.JSONDecodeError) as err:
                failed += 1
                print(f"FAIL  {case.__name__}: {err}")
            finally:
                code = f.close()
                if code != 0:
                    failed += 1
                    print(f"FAIL  {case.__name__}: the window exited {code}")
    print(f"\n{len(CASES) - failed} of {len(CASES)} object-menu cases passed (SDL {video})")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
