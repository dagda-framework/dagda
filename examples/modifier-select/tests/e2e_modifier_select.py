#!/usr/bin/env python3
"""Drives the modifier-select fixture: a canvas claims Shift+press and
Ctrl+press inside editable text boxes to toggle them in its selection (#259).

    SDL_VIDEODRIVER=dummy python3 examples/modifier-select/tests/e2e_modifier_select.py
    SDL_VIDEODRIVER=offscreen python3 examples/modifier-select/tests/e2e_modifier_select.py

Pointer, modifier keys and text reach the window as real SDL events over
--control-stdin (shift+click, ctrl+click, hold/release with down, move and
up, preedit, text). A separate dagda-client process reads keyboard focus and
the frame over --socket and sends modified clicks through the driver's input
op. Screenshots go to build/modifier-select-<driver>/ (or the first argument).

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

CLAIM, TITLE, BODY, SHAPE = 3, 10, 11, 12
TITLE_IN = (200, 90)     # interior of the title box (40,60 360x60)
BODY_IN = (200, 195)     # interior of the body box (40,150 360x90)
SHAPE_IN = (520, 120)    # interior of the shape (440,60 160x120)
TITLE_SE = (396, 116)    # the title's SE handle
TITLE_BORDER = (200, 62)  # the title's top border band


class Fixture:
    def __init__(self, app: Path, client: Path, out: Path, sock_dir: Path) -> None:
        self.client, self.out = client, out
        os.chmod(sock_dir, 0o700)
        self.sock = sock_dir / "modifier-select.sock"
        self.lines: list[str] = []
        self.proc = subprocess.Popen([str(app), "--size", "640x320", "--socket", str(self.sock), "--control-stdin"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, cwd=ROOT)
        try:
            self.reader = DeadlineLineReader(self.proc.stdout)
            ready = self.reader.read_line("startup", timeout=10.0)
            assert ready == f"Listening {self.sock}", ready
        except BaseException:
            stop_process(self.proc)
            raise

    def control(self, *commands: str) -> None:
        """Writes every command in one burst, so their SDL events queue back to
        back before the host drains any of them, then reads each reply."""
        self.proc.stdin.write("".join(c + "\n" for c in commands).encode("utf-8"))
        self.proc.stdin.flush()
        for command in commands:
            while True:
                line = self.reader.read_line(f"control {command}", timeout=5.0)
                if line.startswith("CONTROL_"):
                    assert line.startswith("CONTROL_OK"), f"{command!r} -> {line!r}"
                    break
                self.lines.append(line)

    def drain(self) -> list[str]:
        """Lines the app printed up to now, after a round trip that flushes them."""
        self.control("window-info")
        out, self.lines = self.lines, []
        return out

    def expect(self, what: str, wanted: list[str]) -> list[str]:
        """Waits until the app has printed every wanted line, in order, and
        returns everything printed since the last call."""
        got: list[str] = []
        start = time.monotonic()
        while True:
            got += self.drain()
            it = iter(got)
            if all(any(line == w for line in it) for w in wanted):
                return got
            assert time.monotonic() - start < WAIT_S, f"{what}: wanted {wanted} in order, got {got}"
            time.sleep(0.02)

    def driver(self, *args: str) -> dict:
        proc = subprocess.run([str(self.client), str(self.sock), *args], capture_output=True, timeout=10)
        return json.loads(proc.stdout)

    def raw(self, obj: dict) -> dict:
        return self.driver("raw", json.dumps(obj))

    def text_focus(self) -> int | None:
        reply = self.raw({"op": "focus"})
        assert reply.get("ok"), reply
        if not reply["focused"] or not reply["path"][0].get("text_field"):
            return None
        return reply["path"][0]["id"]

    def wait_text_focus(self, want: int | None) -> None:
        start = time.monotonic()
        while (got := self.text_focus()) != want:
            assert time.monotonic() - start < WAIT_S, f"text focus {got}, wanted {want}"
            time.sleep(0.01)

    def text(self, el_id: int) -> str:
        reply = self.driver("inspect")
        assert reply.get("ok"), reply
        return next(el["text"] for el in reply["elements"] if el["id"] == el_id)

    def driver_input(self, **fields) -> dict:
        reply = self.raw({"op": "input", **fields})
        if reply.get("ok"):
            assert reply.get("tracked"), reply
            seq = reply["seq"]
            start = time.monotonic()
            while self.raw({"op": "about"})["input_done"] < seq:
                assert time.monotonic() - start < WAIT_S, f"driver input {fields} never handled"
                time.sleep(0.01)
        return reply

    def close(self) -> int:
        try:
            self.control("quit")
            return self.proc.wait(timeout=5)
        except Exception:
            return -1
        finally:
            stop_process(self.proc)


def presses(lines: list[str]) -> list[str]:
    return [line for line in lines if line.startswith("POINTER phase=Press")]


def case_claim_toggles_and_leaves_editing(f: Fixture) -> None:
    # A plain press edits the title: text focus, no claim, no selection.
    f.control(f"click {TITLE_IN[0]} {TITLE_IN[1]}")
    f.wait_text_focus(TITLE)
    assert not [line for line in f.drain() if line.startswith("CLAIM")]

    # Compose in the title, then Shift+press inside the body: claimed before
    # text handling. The composition is cancelled (nothing committed), editing
    # ends, and the app toggles the body into its selection.
    f.control("preedit ka")
    f.expect("composition starts", [f"COMPOSITION id={TITLE} composing=true"])
    f.control(f"shift+click {BODY_IN[0]} {BODY_IN[1]}")
    got = f.expect("shift claim", [
        f"CLAIM id={BODY} mods=shift region=Interior answer=true",
        f"POINTER phase=Press id={BODY} region=Interior mods=shift",
        f"SELECTED ids={BODY}",
        f"POINTER phase=Release id={BODY} region=Interior mods=shift",
    ])
    # The host reports composition changes once the press is dispatched.
    assert f"COMPOSITION id={TITLE} composing=false" in got, got
    assert not [line for line in got if line.startswith("COMMIT")], got
    f.wait_text_focus(None)
    assert f.text(TITLE) == "Quarterly review"
    shot = f.out / "claimed.png"
    f.control(f"screenshot {shot}")
    decode_png_rgb(shot)

    # Ctrl+press inside the title adds it; Ctrl+press inside the body again
    # takes it out. Still no editing.
    f.control(f"ctrl+click {TITLE_IN[0]} {TITLE_IN[1]}")
    f.expect("ctrl claim", [f"CLAIM id={TITLE} mods=ctrl region=Interior answer=true", f"SELECTED ids={TITLE},{BODY}"])
    f.control(f"ctrl+click {BODY_IN[0]} {BODY_IN[1]}")
    f.expect("ctrl toggle out", [f"SELECTED ids={TITLE}"])
    f.wait_text_focus(None)

    # Alt is not claimed: the default places the caret, and typing edits.
    f.control(f"alt+click {BODY_IN[0]} {BODY_IN[1]}")
    f.expect("alt declined", [f"CLAIM id={BODY} mods=alt region=Interior answer=false"])
    f.wait_text_focus(BODY)


def case_event_order_and_edges(f: Fixture) -> None:
    # Plain, modified, plain, queued back to back before the host drains
    # them: each press reports only the keys that went down before it.
    f.control(f"click {SHAPE_IN[0]} {SHAPE_IN[1]}",
              f"ctrl+shift+click {SHAPE_IN[0]} {SHAPE_IN[1]}",
              f"click {SHAPE_IN[0]} {SHAPE_IN[1]}")
    want = [f"POINTER phase=Press id={SHAPE} region=Interior mods={m}" for m in ("none", "shift+ctrl", "none")]
    got = f.expect("queued shape presses", want)
    assert presses(got) == want, presses(got)

    # The same over an editable box: only the modified press is claimed.
    f.control(f"click {BODY_IN[0]} {BODY_IN[1]}",
              f"shift+click {BODY_IN[0]} {BODY_IN[1]}",
              f"click {BODY_IN[0]} {BODY_IN[1]}")
    got = f.expect("queued body presses", [f"CLAIM id={BODY} mods=shift region=Interior answer=true"])
    got += f.drain()
    assert len([line for line in got if line.startswith("CLAIM")]) == 1, got
    f.wait_text_focus(BODY)  # the trailing plain press edits again

    # A Shift drag from the title's SE handle keeps its edge capture and the
    # press's modifiers to the end, though Shift goes up mid-drag.
    f.control("hold shift", f"down {TITLE_SE[0]} {TITLE_SE[1]}", "move 430 150",
              "release shift", "move 440 160", "up 440 160")
    got = f.expect("edge drag", [
        f"POINTER phase=Press id={TITLE} region=SE mods=shift",
        f"POINTER phase=Move id={TITLE} region=SE mods=shift",
        f"POINTER phase=Release id={TITLE} region=SE mods=shift",
    ])
    assert not [line for line in got if line.startswith("CLAIM")], got
    assert [line for line in got if line.startswith("POINTER phase=Move")][-1].endswith("mods=shift"), got

    # Ctrl on the border band: a Border press, not a claim.
    f.control(f"ctrl+click {TITLE_BORDER[0]} {TITLE_BORDER[1]}")
    got = f.expect("border press", [f"POINTER phase=Press id={TITLE} region=Border mods=ctrl"])
    assert not [line for line in got if line.startswith("CLAIM")], got

    # A plain drag inside the title still selects text: typing replaces it.
    f.control("click 50 90", "down 50 90", "move 380 90", "up 380 90")
    f.wait_text_focus(TITLE)
    f.control("text Z")
    f.expect("drag selection replaced", ["COMMIT id=10 text=Z"])


def case_driver_client(f: Fixture) -> None:
    # Malformed modifiers are refused with no input at all.
    before = f.raw({"op": "about"})["input_queued"]
    for bad in (None, 1, ["ctrl"], "hyper"):
        reply = f.driver_input(kind="click", x=BODY_IN[0], y=BODY_IN[1], modifiers=bad)
        assert reply.get("error") == "Malformed_Request", reply
    # Kinds that take no modifiers refuse them too, typing nothing.
    for fields in ({"kind": "key", "key": "a"}, {"kind": "text", "text": "x"}):
        reply = f.driver_input(**fields, modifiers="ctrl")
        assert reply.get("error") == "Malformed_Request", reply
    assert f.raw({"op": "about"})["input_queued"] == before
    assert not presses(f.drain())

    # A separate client's Ctrl click is claimed like a person's.
    f.driver_input(kind="click", x=TITLE_IN[0], y=TITLE_IN[1], modifiers="ctrl")
    f.expect("driver ctrl claim", [
        f"CLAIM id={TITLE} mods=ctrl region=Interior answer=true",
        f"POINTER phase=Press id={TITLE} region=Interior mods=ctrl",
        f"SELECTED ids={TITLE}",
    ])
    f.driver_input(kind="click", x=BODY_IN[0], y=BODY_IN[1], modifiers="shift")
    f.expect("driver shift claim", [f"SELECTED ids={TITLE},{BODY}"])
    f.wait_text_focus(None)
    # A plain driver click edits.
    f.driver_input(kind="click", x=BODY_IN[0], y=BODY_IN[1])
    f.wait_text_focus(BODY)


def case_driver_click_keeps_operator_modifiers(f: Fixture) -> None:
    # The operator holds Ctrl; a separate client Ctrl+clicks the title; the
    # operator then clicks the body before letting go. The driver's click
    # carries Ctrl for its own gesture and releases nothing, so the body
    # press is still a Ctrl press and is claimed.
    f.control("hold ctrl")
    f.driver_input(kind="click", x=TITLE_IN[0], y=TITLE_IN[1], modifiers="ctrl")
    f.control(f"click {BODY_IN[0]} {BODY_IN[1]}", "release ctrl")
    f.expect("operator ctrl survives", [
        f"CLAIM id={TITLE} mods=ctrl region=Interior answer=true",
        f"CLAIM id={BODY} mods=ctrl region=Interior answer=true",
        f"SELECTED ids={TITLE},{BODY}",
    ])
    f.wait_text_focus(None)
    # ... and a driver Shift+click leaves nothing held behind.
    f.driver_input(kind="click", x=SHAPE_IN[0], y=SHAPE_IN[1], modifiers="shift")
    f.control(f"click {SHAPE_IN[0]} {SHAPE_IN[1]}")
    got = f.expect("scoped shift", [f"POINTER phase=Press id={SHAPE} region=Interior mods=shift",
                                    f"POINTER phase=Press id={SHAPE} region=Interior mods=none"])


def case_opt_out_restores_default(f: Fixture) -> None:
    reply = f.driver("invoke", str(CLAIM), "activate")
    assert reply.get("ok"), reply
    f.expect("claim off", ["CLAIM_SET off"])
    # Shift+press inside the title now extends a text selection: typing
    # replaces "Quarterly" through the Shift+press point.
    f.control("click 50 90")
    f.wait_text_focus(TITLE)
    f.control("shift+click 380 90")
    f.expect("declined", [f"CLAIM id={TITLE} mods=shift region=Interior answer=false"])
    f.wait_text_focus(TITLE)
    f.control("text Z")
    got = f.expect("shift selection replaced", [])
    start = time.monotonic()
    while not [line for line in got if line.startswith("COMMIT")]:
        assert time.monotonic() - start < WAIT_S, got
        got += f.drain()
    commit = next(line for line in got if line.startswith("COMMIT"))
    assert commit.startswith(f"COMMIT id={TITLE} text=Z") and len(commit) < len("COMMIT id=10 text=Quarterly review"), commit
    assert not [line for line in got if line.startswith("SELECTED")], got


CASES = [
    case_claim_toggles_and_leaves_editing,
    case_event_order_and_edges,
    case_driver_client,
    case_driver_click_keeps_operator_modifiers,
    case_opt_out_restores_default,
]


def main() -> int:
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    video = os.environ["SDL_VIDEODRIVER"]
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / f"modifier-select-{video}"
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="dagda-modifier-select-") as tmp:
        app, client = Path(tmp) / f"modifier-select{EXE}", Path(tmp) / f"dagda-client{EXE}"
        for src, dst in (("examples/modifier-select", app), ("examples/dagda-client", client)):
            subprocess.check_call([ODIN, "build", src, f"-collection:dagda={ROOT}", f"-out:{dst}"], cwd=ROOT)
        failed = 0
        for case in CASES:
            sock_dir = Path(tempfile.mkdtemp(prefix="ms-", dir=tmp))
            f = Fixture(app, client, out, sock_dir)
            try:
                case(f)
                print(f"PASS  {case.__name__}")
            except (AssertionError, TimeoutError, EOFError, subprocess.TimeoutExpired, json.JSONDecodeError, StopIteration) as err:
                failed += 1
                print(f"FAIL  {case.__name__}: {err}")
            finally:
                code = f.close()
                if code != 0:
                    failed += 1
                    print(f"FAIL  {case.__name__}: the window exited {code}")
    print(f"\n{len(CASES) - failed} of {len(CASES)} modifier-select cases passed (SDL {video})")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
