#!/usr/bin/env python3
"""Acceptance test for restoring editing focus after a view swap.

Drives examples/focus-restore with injected SDL input (--control-stdin) and a
separate dagda-client for inspection. Each case starts a fresh window.

  present-roundtrip   ab|cd, Slide -> Present (menu bar), Escape, then type X
                      in the same input batch without clicking: abXcd, one
                      writer commit.
  reversed-selection  Select "cd" right to left (anchor 4, caret 2), Present,
                      Escape, Shift+Left: the selection keeps growing leftward
                      (anchor 4, caret 1), so typing Y gives aY.
  hide-show           The smallest example: click the field, type, Hide
                      (button click), Show, type: both land in order.
  navigated           Right during Present selects slide 4; Escape shows a
                      different headline and the app does not restore, so
                      typing is ignored. Going Right then Left restores.
  focus-changed       Hide, then Tab gives the Present button keyboard focus;
                      Show does not take focus back.
  opt-out             DAGDA_FOCUS_RESTORE=0 reproduces v0.3.5: after Escape
                      nothing is typed until the field is clicked.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/focus-restore/tests/e2e_focus_restore.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/focus-restore/tests/e2e_focus_restore.py
"""

import json
import os
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
TIMEOUT = 5.0


class Window:
    def __init__(self, binary: Path, client: Path, env: dict):
        self.client = client
        self.sock_dir = Path(tempfile.mkdtemp(prefix="dagda-focus-sock-"))
        self.socket = self.sock_dir / "focus.sock"
        self.proc = subprocess.Popen(
            [str(binary), "--size", "800x500", "--control-stdin", "--socket", str(self.socket)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        self.fd = self.proc.stdout.fileno()
        self.buf = bytearray()
        self.lines: list[str] = []

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)
        for stream in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            try:
                stream.close()
            except OSError:
                pass
        shutil.rmtree(self.sock_dir, ignore_errors=True)

    def _pump(self, wait: float) -> None:
        ready, _, _ = select.select([self.fd], [], [], max(0.0, wait))
        if not ready:
            return
        chunk = os.read(self.fd, 65536)
        if not chunk:
            err = self.proc.stderr.read().decode("utf-8", errors="replace")
            raise EOFError(f"window exited (rc={self.proc.poll()}): {err.strip()}")
        self.buf.extend(chunk)
        while (nl := self.buf.find(b"\n")) >= 0:
            self.lines.append(bytes(self.buf[:nl]).decode("utf-8"))
            del self.buf[: nl + 1]

    def wait_line(self, pred, timeout: float = TIMEOUT) -> str:
        deadline = time.monotonic() + timeout
        seen = 0
        while True:
            for line in self.lines[seen:]:
                if pred(line):
                    return line
            seen = len(self.lines)
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"no matching stdout line; got {self.lines}")
            self._pump(remaining)

    def send(self, *cmds: str) -> None:
        """Writes every command in one batch so their events queue together."""
        start = len(self.lines)
        self.proc.stdin.write(("".join(c + "\n" for c in cmds)).encode("utf-8"))
        self.proc.stdin.flush()
        deadline = time.monotonic() + TIMEOUT
        while sum(1 for l in self.lines[start:] if l.startswith("CONTROL_")) < len(cmds):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"control acks missing for {cmds}; got {self.lines[start:]}")
            self._pump(remaining)
        errs = [l for l in self.lines[start:] if l.startswith("CONTROL_ERR")]
        assert not errs, errs

    def inspect(self) -> list[dict]:
        done = subprocess.run([str(self.client), str(self.socket), "inspect"], capture_output=True, text=True, timeout=TIMEOUT)
        resp = json.loads(done.stdout)
        assert resp.get("ok") is True, resp
        return resp["elements"]

    def role(self, role: str) -> dict | None:
        els = [e for e in self.inspect() if e.get("role") == role]
        assert len(els) <= 1, els
        return els[0] if els else None

    def center(self, role: str) -> str:
        el = self.role(role)
        assert el is not None, f"no {role} element"
        b = el["bounds"]
        return f"{b['x'] + b['width'] / 2:g} {b['y'] + b['height'] / 2:g}"

    def wait_headline(self, want: str) -> None:
        deadline = time.monotonic() + TIMEOUT
        got = None
        while time.monotonic() < deadline:
            el = self.role("deck.headline")
            got = el and el["text"]
            if got == want:
                return
            time.sleep(0.03)
        raise AssertionError(f"headline {got!r}, want {want!r}")

    def settle(self) -> None:
        """One driver round trip: every injected event before it has run."""
        self.inspect()
        self._pump(0.05)

    def commits(self) -> list[str]:
        self._pump(0.0)
        return [l for l in self.lines if l.startswith("COMMIT ")]

    def click_headline_end(self) -> None:
        b = self.role("deck.headline")["bounds"]
        self.send(f"click {b['x'] + b['width'] - 8:g} {b['y'] + b['height'] / 2:g}")

    def present_from_menu(self) -> None:
        self.send(f"click {self.center('menu.title')}")
        self.send(f"click {self.center('cmd.present')}")
        self.wait_line(lambda l: l.startswith("PRESENT "))


def case_present_roundtrip(w: Window) -> str:
    w.click_headline_end()
    w.send("key left", "key left")  # ab|cd
    w.present_from_menu()
    saved = w.wait_line(lambda l: l.startswith("SAVED "))
    assert saved == "SAVED slide=3 id=103 anchor=2 caret=2", saved
    assert w.role("deck.headline") is None, "headline still on the Present canvas"
    w.send("key escape", "text X")  # same batch: no click, no wait in between
    w.wait_headline("abXcd")
    w.settle()
    assert w.wait_line(lambda l: l.startswith("EDIT ")) == "EDIT slide=3 restore=requested"
    assert w.commits() == ["COMMIT id=103 text=abXcd"], w.commits()
    return "abXcd, 1 commit"


def case_reversed_selection(w: Window) -> str:
    w.click_headline_end()
    w.send("key shift+left", "key shift+left")  # anchor 4, caret 2
    w.present_from_menu()
    saved = w.wait_line(lambda l: l.startswith("SAVED "))
    assert saved == "SAVED slide=3 id=103 anchor=4 caret=2", saved
    w.send("key escape", "key shift+left", "text Y")
    w.wait_headline("aY")
    w.settle()
    assert w.commits() == ["COMMIT id=103 text=aY"], w.commits()
    return "anchor=4 caret=2 -> shift+left -> aY"


def case_hide_show(w: Window) -> str:
    w.click_headline_end()
    w.send("text Q")
    w.wait_headline("abcdQ")
    w.send(f"click {w.center('deck.toggle')}")  # Hide (the click itself ends the session)
    w.wait_line(lambda l: l.startswith("SAVED "))
    assert w.role("deck.headline") is None
    w.send(f"click {w.center('deck.toggle')}", "text Z")  # Show, then type at once
    w.wait_headline("abcdQZ")
    w.settle()
    assert w.commits() == ["COMMIT id=103 text=abcdQ", "COMMIT id=103 text=abcdQZ"], w.commits()
    return "abcdQ -> hide/show -> abcdQZ"


def case_navigated(w: Window) -> str:
    w.click_headline_end()
    w.present_from_menu()
    w.send("key right", "key escape", "text X")
    w.settle()
    assert w.wait_line(lambda l: l.startswith("EDIT ")) == "EDIT slide=4 restore=skipped"
    w.wait_headline("Slide 4")
    assert w.commits() == [], w.commits()
    # Navigate away and back while presenting: the app's selection matches again.
    w.send(f"click {w.center('deck.present')}")
    w.wait_line(lambda l: l == "SAVED slide=4 none")
    w.send("key left", "key escape", "text X")
    w.wait_line(lambda l: l == "EDIT slide=3 restore=skipped")
    w.settle()
    assert w.commits() == [], w.commits()
    return "slide 4: not restored; nothing typed"


def case_navigated_back(w: Window) -> str:
    w.click_headline_end()
    w.send("key left")
    w.present_from_menu()
    w.send("key right", "key left", "key escape", "text X")
    w.wait_headline("abcXd")
    w.settle()
    assert w.commits() == ["COMMIT id=103 text=abcXd"], w.commits()
    return "slide 3 -> 4 -> 3: restored"


def case_focus_changed(w: Window) -> str:
    w.click_headline_end()
    w.send(f"click {w.center('deck.toggle')}")  # Hide
    w.wait_line(lambda l: l.startswith("SAVED slide=3 id=103"))
    w.send("key tab")  # Present button takes keyboard focus
    w.send(f"click {w.center('deck.toggle')}", "text X")  # Show
    w.wait_line(lambda l: l.startswith("EDIT "))
    w.settle()
    assert [l for l in w.lines if l.startswith("EDIT ")] == ["EDIT slide=3 restore=skipped"]
    w.wait_headline("abcd")
    assert w.commits() == [], w.commits()
    return "Tab moved focus: not restored"


def case_opt_out(w: Window) -> str:
    w.click_headline_end()
    w.send("key left", "key left")
    w.present_from_menu()
    w.send("key escape", "text X")
    w.wait_line(lambda l: l == "EDIT slide=3 restore=off")
    w.settle()
    w.wait_headline("abcd")
    assert w.commits() == [], w.commits()
    w.click_headline_end()
    w.send("text X")
    w.wait_headline("abcdX")
    return "v0.3.5 behavior: X lost until click"


CASES = [
    ("present-roundtrip", case_present_roundtrip, "1"),
    ("reversed-selection", case_reversed_selection, "1"),
    ("hide-show", case_hide_show, "1"),
    ("navigated", case_navigated, "1"),
    ("navigated-back", case_navigated_back, "1"),
    ("focus-changed", case_focus_changed, "1"),
    ("opt-out", case_opt_out, "0"),
]


def main() -> int:
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    failures = 0
    with tempfile.TemporaryDirectory(prefix="dagda-focus-build-") as tmp:
        binary, client = Path(tmp) / "focus-restore", Path(tmp) / "dagda-client"
        subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"], cwd=ROOT)
        subprocess.check_call([ODIN, "build", "examples/dagda-client", f"-collection:dagda={ROOT}", f"-out:{client}"], cwd=ROOT)
        for name, case, restore in CASES:
            w = Window(binary, client, {**env, "DAGDA_FOCUS_RESTORE": restore})
            try:
                w.wait_line(lambda l: l == "READY")
                note = case(w)
                w.send("quit")
                rc = w.proc.wait(timeout=TIMEOUT)
                assert rc == 0, f"exit {rc}"
                print(f"PASS  {name}: {note}")
            except Exception as exc:  # noqa: BLE001 - report every case
                failures += 1
                print(f"FAIL  {name}: {type(exc).__name__}: {exc}")
            finally:
                w.close()
    print(f"{len(CASES) - failures}/{len(CASES)} passed on {env['SDL_VIDEODRIVER']}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
