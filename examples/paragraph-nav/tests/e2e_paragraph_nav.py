#!/usr/bin/env python3
"""Drives the paragraph-nav fixture: Ctrl+Up/Down (Option+Up/Down on macOS)
move by hard paragraph in editable text, and Shift extends the selection
(#270).

    SDL_VIDEODRIVER=dummy python3 examples/paragraph-nav/tests/e2e_paragraph_nav.py
    SDL_VIDEODRIVER=offscreen python3 examples/paragraph-nav/tests/e2e_paragraph_nav.py

Keys reach the window as real SDL events over --control-stdin, both as the
platform's literal chord (ctrl+up, or alt+up on macOS) and as the portable
editing-control name paragraph+up. A separate dagda-client process sends the
same chords through the driver's input op. The app prints the directional
selection it observes (App.on_text_selection).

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
from e2e_shared_text import DeadlineLineReader, decode_png_rgb, stop_process  # noqa: E402

ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
EXE = ".exe" if os.name == "nt" else ""
WAIT_S = 3.0
MOD = "alt" if sys.platform == "darwin" else "ctrl"  # the platform's paragraph modifier

NOTES, BODY, TITLE, BIDI = 1, 2, 3, 4
NOTES_TEXT = "Alpha one\nBravo paragraph that wraps across several visual lines in a narrow box\nCharlie three"
BODY_TEXT = "Title in bold\nBody text, larger\nClosing line"
TITLE_TEXT = "One line title"
BIDI_TEXT = "Hello مرحبا بالعالم world\nשלום עולם again\nend"
CLICK = {NOTES: (100, 40), BODY: (400, 40), TITLE: (400, 200), BIDI: (400, 260)}


def off(text: str, needle: str) -> int:
    """UTF-8 byte offset of needle in text, as the host reports carets."""
    return len(text[:text.index(needle)].encode("utf-8"))


def blen(text: str) -> int:
    return len(text.encode("utf-8"))


class Fixture:
    def __init__(self, app: Path, client: Path, out: Path, sock_dir: Path) -> None:
        self.client, self.out = client, out
        os.chmod(sock_dir, 0o700)
        self.sock = sock_dir / "paragraph-nav.sock"
        self.lines: list[str] = []
        self.all_lines: list[str] = []
        self.proc = subprocess.Popen([str(app), "--size", "640x380", "--socket", str(self.sock), "--control-stdin"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, cwd=ROOT)
        try:
            self.reader = DeadlineLineReader(self.proc.stdout)
            ready = self.reader.read_line("startup", timeout=10.0)
            assert ready == f"Listening {self.sock}", ready
        except BaseException:
            stop_process(self.proc)
            raise

    def control(self, *commands: str) -> None:
        self.proc.stdin.write("".join(c + "\n" for c in commands).encode("utf-8"))
        self.proc.stdin.flush()
        for command in commands:
            while True:
                line = self.reader.read_line(f"control {command}", timeout=5.0)
                if line.startswith("CONTROL_"):
                    assert line.startswith("CONTROL_OK"), f"{command!r} -> {line!r}"
                    break
                self.lines.append(line)
                self.all_lines.append(line)

    def drain(self) -> list[str]:
        self.control("window-info")
        out, self.lines = self.lines, []
        return out

    def selection(self) -> tuple[int, int, int] | None:
        """The last selection the app observed: (id, anchor, caret)."""
        sel = [line for line in self.all_lines if line.startswith("SELECTION id=")]
        if not sel:
            return None
        parts = dict(p.split("=") for p in sel[-1].split()[1:])
        return int(parts["id"]), int(parts["anchor"]), int(parts["caret"])

    def expect_selection(self, what: str, el: int, anchor: int, caret: int) -> None:
        start = time.monotonic()
        while True:
            self.drain()
            if self.selection() == (el, anchor, caret):
                return
            assert time.monotonic() - start < WAIT_S, f"{what}: selection {self.selection()}, wanted {(el, anchor, caret)}"
            time.sleep(0.02)

    def key(self, *names: str) -> None:
        self.control(*(f"key {n}" for n in names))

    def focus_at_start(self, el: int) -> None:
        x, y = CLICK[el]
        self.control(f"click {x} {y}", "key primary+home")
        self.expect_selection(f"focus {el}", el, 0, 0)

    def driver(self, *args: str) -> dict:
        proc = subprocess.run([str(self.client), str(self.sock), *args], capture_output=True, timeout=10)
        return json.loads(proc.stdout)

    def driver_key(self, name: str) -> None:
        reply = self.driver("raw", json.dumps({"op": "input", "kind": "key", "key": name}))
        assert reply.get("ok") and reply.get("tracked"), reply
        start = time.monotonic()
        while self.driver("raw", '{"op":"about"}')["input_done"] < reply["seq"]:
            assert time.monotonic() - start < WAIT_S, f"driver key {name} never handled"
            time.sleep(0.01)

    def close(self) -> int:
        try:
            self.control("quit")
            return self.proc.wait(timeout=5)
        except Exception:
            return -1
        finally:
            stop_process(self.proc)


def case_plain_soft_wrapped(f: Fixture) -> None:
    t = NOTES_TEXT
    p2, p3 = off(t, "Bravo"), off(t, "Charlie")
    f.focus_at_start(NOTES)
    f.key(f"{MOD}+down")
    f.expect_selection("ctrl+down", NOTES, p2, p2)
    # Plain Down moves one visual line: inside the soft-wrapped paragraph 2.
    f.key("down", "down")
    f.drain()
    _, _, mid = f.selection()
    assert p2 < mid < p3 - 1, f"Down left paragraph 2 ({p2}..{p3}): {mid}"
    # The issue's example: Shift selects back to the paragraph start, not
    # the start of the visual line; another step reaches the previous one.
    f.key(f"{MOD}+shift+up")
    f.expect_selection("ctrl+shift+up", NOTES, mid, p2)
    f.key("paragraph+shift+up")
    f.expect_selection("again", NOTES, mid, 0)
    f.key(f"{MOD}+shift+down", f"{MOD}+shift+down")
    f.expect_selection("shift+down twice", NOTES, mid, p3)
    f.key(f"{MOD}+shift+down")
    f.expect_selection("last paragraph: end of text", NOTES, mid, blen(t))
    f.key(f"{MOD}+up")
    f.expect_selection("collapsed back", NOTES, p3, p3)
    shot = f.out / "notes.png"
    f.control(f"screenshot {shot}")
    decode_png_rgb(shot)
    assert not [line for line in f.all_lines if line.startswith("KEY ")], "App.on_key saw a consumed chord"


def case_styled_single_and_bidi(f: Fixture) -> None:
    t = BODY_TEXT
    f.focus_at_start(BODY)
    f.key("paragraph+down")
    f.expect_selection("styled down", BODY, off(t, "Body"), off(t, "Body"))
    f.key(f"{MOD}+shift+down")
    f.expect_selection("styled shift+down", BODY, off(t, "Body"), off(t, "Closing"))

    f.focus_at_start(TITLE)
    f.key(f"{MOD}+shift+down")
    f.expect_selection("single line: one paragraph", TITLE, 0, blen(TITLE_TEXT))
    f.key(f"{MOD}+up")
    f.expect_selection("single line up", TITLE, 0, 0)

    b = BIDI_TEXT
    f.focus_at_start(BIDI)
    f.key(f"{MOD}+down")
    f.expect_selection("bidi down", BIDI, off(b, "שלום"), off(b, "שלום"))
    # Into the right-to-left paragraph: visual Left moves logically forward.
    f.key("left", "left")
    start = time.monotonic()
    while (inside := f.selection()[2]) == off(b, "שלום"):
        assert time.monotonic() - start < WAIT_S, "Left did not move into the paragraph"
        f.drain()
    assert off(b, "שלום") < inside < off(b, "end"), inside
    f.key(f"{MOD}+shift+up")
    f.expect_selection("bidi back to its paragraph start", BIDI, inside, off(b, "שלום"))
    f.key(f"{MOD}+shift+down", f"{MOD}+shift+down")
    f.expect_selection("bidi logical order", BIDI, inside, blen(b))
    assert not [line for line in f.all_lines if line.startswith("KEY ")], "App.on_key saw a consumed chord"


def case_driver_and_ime(f: Fixture) -> None:
    t = NOTES_TEXT
    p2, p3 = off(t, "Bravo"), off(t, "Charlie")
    f.focus_at_start(NOTES)
    # A separate client sends the same chords through the input op.
    f.driver_key(f"{MOD}+down")
    f.expect_selection("driver ctrl+down", NOTES, p2, p2)
    f.driver_key("paragraph+shift+down")
    f.expect_selection("driver paragraph+shift+down", NOTES, p2, p3)
    f.driver_key(f"{MOD}+shift+up")
    f.expect_selection("driver ctrl+shift+up", NOTES, p2, p2)

    # An active composition takes precedence: the chords change nothing.
    f.control("preedit ka")
    got = f.drain()
    assert f"COMPOSITION id={NOTES} composing=true" in got, got
    before = f.selection()
    f.key(f"{MOD}+down", f"{MOD}+shift+up", "paragraph+down")
    f.driver_key(f"{MOD}+down")
    got = f.drain()
    assert f"COMPOSITION id={NOTES} composing=false" not in got, got
    assert f.selection() == before, (before, f.selection(), got)
    f.key("escape")
    start = time.monotonic()
    while f"COMPOSITION id={NOTES} composing=false" not in f.all_lines:
        assert time.monotonic() - start < WAIT_S, f.all_lines
        f.drain()
    # After the composition, the chords move again.
    f.key(f"{MOD}+down")
    f.expect_selection("after composition", NOTES, p3, p3)
    assert not [line for line in f.all_lines if line.startswith("KEY ")], "App.on_key saw a consumed chord"


CASES = [case_plain_soft_wrapped, case_styled_single_and_bidi, case_driver_and_ime]


def main() -> int:
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    video = os.environ["SDL_VIDEODRIVER"]
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / f"paragraph-nav-{video}"
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="dagda-paragraph-nav-") as tmp:
        app, client = Path(tmp) / f"paragraph-nav{EXE}", Path(tmp) / f"dagda-client{EXE}"
        for src, dst in (("examples/paragraph-nav", app), ("examples/dagda-client", client)):
            subprocess.check_call([ODIN, "build", src, f"-collection:dagda={ROOT}", f"-out:{dst}"], cwd=ROOT)
        failed = 0
        for case in CASES:
            sock_dir = Path(tempfile.mkdtemp(prefix="pn-", dir=tmp))
            f = Fixture(app, client, out, sock_dir)
            try:
                case(f)
                print(f"PASS  {case.__name__}")
            except (AssertionError, TimeoutError, EOFError, subprocess.TimeoutExpired, json.JSONDecodeError, TypeError) as err:
                failed += 1
                print(f"FAIL  {case.__name__}: {err}")
            finally:
                code = f.close()
                if code != 0:
                    failed += 1
                    print(f"FAIL  {case.__name__}: the window exited {code}")
    print(f"\n{len(CASES) - failed} of {len(CASES)} paragraph-nav cases passed (SDL {video})")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
