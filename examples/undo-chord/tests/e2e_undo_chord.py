#!/usr/bin/env python3
"""Drives the undo-chord fixture through a running window.

    SDL_VIDEODRIVER=dummy python3 examples/undo-chord/tests/e2e_undo_chord.py
    SDL_VIDEODRIVER=offscreen python3 examples/undo-chord/tests/e2e_undo_chord.py

Input reaches the window as SDL events injected over --control-stdin; a
separate dagda-client process reads the semantic frame over --socket and
invokes commands as a driver. Every step compares the exact callback lines the
app printed, so a second undo or a stray activation fails. Screenshots go to
build/undo-chord-<driver>/ (or the directory given as the first argument);
binaries and the socket live in temporary directories removed on exit.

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
from e2e_shared_text import DeadlineLineReader, stop_process  # noqa: E402

ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
EXE = ".exe" if os.name == "nt" else ""
PRIMARY = "cmd" if sys.platform == "darwin" else "ctrl"
CHORD = "Cmd+Z" if sys.platform == "darwin" else "Ctrl+Z"
SAVE_CHORD = "Cmd+S" if sys.platform == "darwin" else "Ctrl+S"
WAIT_S = 3.0
UNDO_CMD = 10


class Fixture:
    def __init__(self, app: Path, client: Path, out: Path, sock_dir: Path) -> None:
        self.client, self.out = client, out
        os.chmod(sock_dir, 0o700)
        self.sock = sock_dir / "undo.sock"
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

    def control(self, command: str) -> str:
        self.proc.stdin.write((command + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        while True:
            line = self.reader.read_line(f"control {command}", timeout=5.0)
            if line.startswith("CONTROL_"):
                assert line.startswith("CONTROL_OK"), f"{command!r} -> {line!r}"
                return line
            self.lines.append(line)

    def client_json(self, *args) -> dict:
        proc = subprocess.run([str(self.client), str(self.sock), *map(str, args)], capture_output=True, timeout=10)
        return json.loads(proc.stdout)

    def roles(self) -> dict[str, dict]:
        reply = self.client_json("inspect")
        assert reply.get("ok"), reply
        return {el["role"]: el for el in reply["elements"]}

    def wait(self, what: str, predicate) -> dict[str, dict]:
        start = time.monotonic()
        while True:
            els = self.roles()
            if predicate(els):
                return els
            assert time.monotonic() - start < WAIT_S, f"timed out after {WAIT_S}s waiting for {what}"
            time.sleep(0.01)

    def at(self, verb: str, role: str) -> None:
        b = self.roles()[role]["bounds"]
        self.control(f"{verb} {b['x'] + b['width'] / 2:.2f} {b['y'] + b['height'] / 2:.2f}")

    def drain(self) -> list[str]:
        self.control("window-info")  # a round trip flushes lines printed before it
        out, self.lines = self.lines, []
        return out

    def close(self) -> int:
        try:
            self.control("quit")
            return self.proc.wait(timeout=5)
        except Exception:
            return -1
        finally:
            stop_process(self.proc)


def check(name: str, ok: bool, detail="") -> None:
    print(f"{'PASS' if ok else 'FAIL'} {name}" + (f": {detail}" if not ok else ""))
    if not ok:
        raise SystemExit(1)


def scenario(f: Fixture) -> None:
    els = f.roles()
    check("inspect: toolbar Undo tooltip names the built-in chord",
          els["toolbar.undo"]["tooltip"] == {"text": "Undo", "shortcut": CHORD, "visible": False}, els["toolbar.undo"])
    check("inspect: Save still shows its own chord; an unbound tooltip shows none",
          els["toolbar.save"]["tooltip"]["shortcut"] == SAVE_CHORD and els["toolbar.stamp"]["tooltip"]["shortcut"] == "")
    check("inspect: Edit > Undo keeps its text and actions",
          els["edit.undo"]["text"] == "Undo" and els["edit.undo"]["actions"] == ["activate"], els["edit.undo"])

    f.at("move", "toolbar.undo")
    els = f.wait("Undo tooltip shown", lambda e: e["toolbar.undo"]["tooltip"]["visible"])
    check("hover: shown tooltip carries the chord and bounds",
          els["toolbar.undo"]["tooltip"]["shortcut"] == CHORD and els["toolbar.undo"]["tooltip"]["bounds"]["width"] > 0)
    f.control(f"screenshot {f.out / 'tooltip-undo.png'}")

    f.control(f"key {PRIMARY}+z")
    check("one press outside the field: App.on_undo once, no activation", f.drain() == ["APP_UNDO stamps=1"])

    f.control("key f10")
    f.wait("Edit open", lambda e: e["edit.undo"]["bounds"]["width"] > 0)
    f.control(f"screenshot {f.out / 'menu-edit.png'}")
    f.control(f"key {PRIMARY}+z")
    check("an open menu swallows the chord", f.drain() == [])
    f.control("key escape")

    f.at("click", "deck.title")
    f.control("key end")
    f.control("text X")
    check("typing commits to the field", f.drain() == ["COMMIT text=DeckX"])
    f.control(f"key {PRIMARY}+z")
    check("focused field keeps precedence: its own undo, not the app's", f.drain() == ["FIELD_UNDO"])
    f.wait("field undone", lambda e: e["deck.title"]["text"] == "Deck")

    f.control("preedit か")
    f.control(f"key {PRIMARY}+z")
    check("an IME composition keeps the chord: nothing undoes", f.drain() == [])
    f.control("text か")
    check("the composition then commits once", f.drain() == ["COMMIT text=Deckか"])

    f.at("click", "deck.status")  # leave the field
    f.control(f"key {PRIMARY}+z")
    check("outside the field again: App.on_undo once", f.drain() == ["APP_UNDO stamps=0"])

    f.at("click", "toolbar.stamp")
    f.at("click", "toolbar.undo")
    check("toolbar Undo button: one local activation",
          f.drain() == ["ACTION stamp origin=local", "ACTION undo origin=local stamps=0"])

    f.at("click", "toolbar.stamp")
    reply = f.client_json("invoke", UNDO_CMD, "activate")
    check("driver invoke of Edit > Undo accepted", reply.get("ok") is True, reply)
    check("driver: one activation, no host undo",
          f.drain() == ["ACTION stamp origin=local", "ACTION undo origin=driver stamps=0"])

    f.at("click", "toolbar.stamp")
    f.control("key f10")
    f.control("key enter")
    check("Edit > Undo from the keyboard: one local activation",
          f.drain() == ["ACTION stamp origin=local", "ACTION undo origin=local stamps=0"])

    f.control(f"key {PRIMARY}+s")
    check("a real bound shortcut still activates its item", f.drain() == ["ACTION save origin=local"])


def main() -> int:
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    os.environ["DAGDA_TOOLTIP_DELAY_MS"] = "0"
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / f"undo-chord-{os.environ['SDL_VIDEODRIVER']}"
    out = out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    with contextlib.ExitStack() as stack:
        bin_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dagda-undo-bin.")))
        sock_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dagda-undo.")))
        app, client = bin_dir / f"undo-chord{EXE}", bin_dir / f"dagda-client{EXE}"
        for name, path in (("undo-chord", app), ("dagda-client", client)):
            subprocess.check_call([ODIN, "build", f"examples/{name}", "-collection:dagda=.", f"-out:{path}"], cwd=ROOT)
        print(f"SDL_VIDEODRIVER={os.environ['SDL_VIDEODRIVER']} evidence={out}")
        f = Fixture(app, client, out, sock_dir)
        try:
            scenario(f)
        finally:
            code = f.close()
        check("window exits 0", code == 0, code)
    print("All undo-chord checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
