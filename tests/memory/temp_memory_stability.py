#!/usr/bin/env python3
"""Memory stays flat after warm-up: the host frees its temp memory.

The SDL host owns `context.temp_allocator`: a rebuild's temp memory lives
until the rebuild after next, and everything else for one pass of the loop
(dagda/sdlhost/temp_storage.odin). Before that, nothing freed it and a
long-running app grew without bound (about 12 MB per pass through a long
Markdown document).

Each scenario runs the real binary headless over --control-stdin, warms up,
samples the resident set (VmRSS), repeats the same work several more times
and samples again. The growth must stay under a small bound, for the bundled
Inter font and for the system font:

- scroll:    a long document in the virtualized Markdown view, wheeled down
             and back up.
- ime:       IME composition in that app's multiline field: preedit updates,
             commits and deletes.
- windows:   two independent windows of the multiwindow example, alternately
             focused, typed into and scrolled.

Linux only (reads /proc/<pid>/status).
"""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ODIN = str(ROOT / "scripts" / "odin.sh")
TIMEOUT = 60.0

# Growth allowed between the sample after warm-up and the final one. The leak
# this guards against grew tens of MB over the same work.
MAX_GROWTH_KB = int(os.environ.get("DAGDA_TEMP_MAX_GROWTH_KB", "4096"))

FONTS = {
    "inter": {},
    "system": {"DAGDA_UI_FONT": "system"},
}


class App:
    def __init__(self, args: list[str], env_extra: dict, log: Path, ready: str):
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"
        env["DAGDA_FONT_SYSTEM"] = "1"  # what a live app does
        env.pop("DAGDA_UI_FONT", None)
        env.pop("DAGDA_FONT", None)
        env.update(env_extra)
        self.err = open(log, "wb")
        self.proc = subprocess.Popen(
            args + ["--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines: list[str] = []
        self.buf = bytearray()
        self.eof = False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l.startswith(ready), 0)

    def _pump(self):
        fd = self.proc.stdout.fileno()
        while True:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                chunk = b""
            with self.cond:
                if not chunk:
                    self.eof = True
                    self.cond.notify_all()
                    return
                self.buf.extend(chunk)
                while (nl := self.buf.find(b"\n")) >= 0:
                    self.lines.append(bytes(self.buf[:nl]).decode("utf-8", "replace").rstrip("\r"))
                    del self.buf[: nl + 1]
                self.cond.notify_all()

    def wait(self, pred, start: int) -> str:
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                rem = deadline - time.monotonic()
                assert rem > 0, f"timed out; last lines={self.lines[-10:]}"
                assert not self.eof, f"app exited early; last lines={self.lines[-10:]}"
                self.cond.wait(rem)

    def batch(self, cmds: list[str]):
        """Send the commands one at a time, each after the last was applied.

        The host reads every line waiting on stdin in one pass, and wheel
        events queued in one pass coalesce into one frame. One line per pass
        gives one frame per line, as a person scrolling would.
        """
        for cmd in cmds:
            with self.cond:
                start = len(self.lines)
            self.proc.stdin.write((cmd + "\n").encode("utf-8"))
            self.proc.stdin.flush()
            line = self.wait(lambda l: l.startswith("CONTROL_"), start)
            assert line.startswith("CONTROL_OK"), (cmd, line)

    def rss_kb(self) -> int:
        with open(f"/proc/{self.proc.pid}/status") as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1])
        raise AssertionError("no VmRSS")

    def close(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
        except OSError:
            pass
        try:
            code = self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            raise AssertionError("app did not quit")
        self.err.close()
        assert code == 0, f"exit code {code}"


def scroll_cycle() -> list[str]:
    x, y = 380, 400
    return [f"wheel -3 {x} {y}"] * 80 + [f"wheel 3 {x} {y}"] * 80


def ime_cycle(box: tuple[float, float]) -> list[str]:
    x, y = box
    cmds = [f"click {x:.1f} {y:.1f}"]
    for _ in range(20):
        cmds += ["preedit \u314e", "preedit \ud558", "preedit \ud55c", "text \ud55c", "key backspace"]
        cmds += ["preedit \u304b", "preedit \u304b\u3093", "preedit \u611f", "text a", "key backspace"]
    return cmds


UNDO = "cmd+z" if sys.platform == "darwin" else "ctrl+z"


def windows_cycle() -> list[str]:
    cmds: list[str] = []
    for _ in range(10):
        for win, x in ((1, 200), (2, 420)):
            cmds += [f"focus-window {win}", f"click {x} 68", "key end"]
            cmds += ["text  memory"] + ["key backspace"] * 7
            cmds += ["preedit \u304b", "text \u304b", "key backspace", f"wheel -3 {x} 200", f"wheel 3 {x} 200"]
            # The example keeps an unbounded undo stack (a copy of the text
            # per edit); undoing every edit keeps that growth out of the
            # measurement.
            cmds += [f"key {UNDO}"] * 12
    return cmds


def measure(name: str, app: App, cycle, warmup: int, repeats: int) -> tuple[int, int, int]:
    for _ in range(warmup):
        app.batch(cycle())
    time.sleep(0.3)
    base = app.rss_kb()
    for _ in range(repeats):
        app.batch(cycle())
    time.sleep(0.3)
    final = app.rss_kb()
    return base, final, final - base


def paste_box_center(app: App, sock: Path, client: Path) -> tuple[float, float]:
    import json

    out = subprocess.run([str(client), str(sock), "inspect", "paste.box"], capture_output=True, text=True, timeout=10)
    assert out.returncode == 0, out.stderr
    data = json.loads(out.stdout)
    els = data["elements"] if isinstance(data, dict) else data
    b = els[0]["bounds"]
    return b["x"] + b["width"] / 2, b["y"] + b["height"] / 2


def main() -> int:
    if not sys.platform.startswith("linux"):
        print("temp_memory_stability: SKIP (needs /proc)")
        return 0
    failures: list[str] = []
    with tempfile.TemporaryDirectory(prefix="dagda-temp-memory-") as td:
        tmp = Path(td)
        md = tmp / "markdown-view"
        mw = tmp / "multiwindow"
        client = tmp / "dagda-client"
        for src, out in (("examples/markdown-view", md), ("examples/multiwindow", mw), ("examples/dagda-client", client)):
            subprocess.check_call([ODIN, "build", src, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT)

        for font, env in FONTS.items():
            sock = tmp / f"md-{font}.sock"
            app = App([str(md), "--size", "760x640", "--socket", str(sock), "--long", "60"], env, tmp / f"md-{font}.log", "READY")
            try:
                deadline = time.monotonic() + TIMEOUT
                while not sock.exists():
                    assert time.monotonic() < deadline, "no driver socket"
                    time.sleep(0.05)
                results = [("scroll", measure("scroll", app, scroll_cycle, 2, 4))]
                box = paste_box_center(app, sock, client)
                results.append(("ime", measure("ime", app, lambda: ime_cycle(box), 2, 4)))
            finally:
                app.close()

            app = App([str(mw)], env, tmp / f"mw-{font}.log", "READY")
            try:
                results.append(("windows", measure("windows", app, windows_cycle, 2, 4)))
            finally:
                app.close()

            for scenario, (base, final, growth) in results:
                line = f"{scenario:8s} {font:7s} after warm-up {base / 1024:6.1f} MB, after 4 more cycles {final / 1024:6.1f} MB, growth {growth:+6d} KB"
                print(line)
                if growth > MAX_GROWTH_KB:
                    failures.append(line)

    if failures:
        print(f"temp_memory_stability: FAIL (growth over {MAX_GROWTH_KB} KB)")
        for f in failures:
            print("  " + f)
        return 1
    print("temp_memory_stability: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
