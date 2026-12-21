#!/usr/bin/env python3
"""New windows fit on their display (#446).

A window asked for at App.width x App.height logical points is created at
that size times the content scale on Windows (#435). If that and its frame
do not fit in the display's usable area, the host shrinks the window to fit
and centres it there; a size that fits is unchanged.

With a real video driver (Windows CI, or a desktop) this opens the counter
far larger than any screen, at 1x and with DAGDA_CONTENT_SCALE=1.5, and
checks via `window-info` that the window and its frame lie inside the
usable area; then that a small window keeps its size. With the dummy or
offscreen driver it checks the opposite: nothing is fitted, so headless
tests and snapshots never depend on the machine's screen.
"""

from __future__ import annotations

import json
import os
import queue
import shutil
import subprocess
import tempfile
import threading
import time
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
EXE = ".exe" if os.name == "nt" else ""
HEADLESS = os.environ.get("SDL_VIDEODRIVER", "") in ("dummy", "offscreen")
HUGE = (4000, 3000)


@contextmanager
def scratch_dir(prefix=None):
    """A temporary directory whose removal never fails the test (Python 3.9)."""
    d = tempfile.mkdtemp(prefix=prefix)
    try:
        yield d
    finally:
        shutil.rmtree(d, ignore_errors=True)


def odin_cmd() -> list[str]:
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        # The pinned compiler itself: `powershell -File odin.ps1` would
        # split arguments like -collection:dagda=... at the colon.
        version = json.loads((ROOT / "dagda.lock").read_text())["platforms"]["windows-amd64"]["version"]
        return [str(ROOT / ".tools" / f"odin-{version}" / "odin.exe")]
    return [str(ROOT / "scripts" / "odin.sh")]


def window_info(counter: Path, size: tuple[int, int], scale: str) -> dict[str, str]:
    env = dict(os.environ)
    if scale:
        env["DAGDA_CONTENT_SCALE"] = scale
    else:
        env.pop("DAGDA_CONTENT_SCALE", None)
    proc = subprocess.Popen(
        [str(counter), "--control-stdin", "--size", f"{size[0]}x{size[1]}"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        env=env,
    )
    lines: queue.Queue[str] = queue.Queue()
    threading.Thread(target=lambda: [lines.put(l.rstrip("\n")) for l in proc.stdout], daemon=True).start()
    try:
        time.sleep(0.5)
        proc.stdin.write("window-info\n")
        proc.stdin.flush()
        deadline = time.monotonic() + 15
        while True:
            got = lines.get(timeout=max(0.1, deadline - time.monotonic()))
            if got.startswith("CONTROL_"):
                assert got.startswith("CONTROL_OK window-info"), got
                return dict(part.split("=", 1) for part in got.split() if "=" in part)
    finally:
        try:
            proc.stdin.write("quit\n")
            proc.stdin.flush()
            proc.wait(timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            proc.kill()
            proc.wait(timeout=5)


def wh(value: str) -> tuple[int, int]:
    w, h = value.split("x")
    return int(w), int(h)


def check_fits(info: dict[str, str], label: str) -> None:
    ux, uy, rest = info["usable"].split(",")
    ux, uy = int(ux), int(uy)
    uw, uh = wh(rest)
    assert uw > 0 and uh > 0, f"{label}: no usable area reported: {info}"
    top, left, bottom, right = (int(v) for v in info["borders"].split(","))
    w, h = wh(info["win"])
    assert w + left + right <= uw, f"{label}: {w}+{left}+{right} wider than usable {uw}: {info}"
    assert h + top + bottom <= uh, f"{label}: {h}+{top}+{bottom} taller than usable {uh}: {info}"
    if info["pos"] != "unavailable":
        x, y = (int(v) for v in info["pos"].split(","))
        assert x - left >= ux and y - top >= uy, f"{label}: frame starts off the usable area: {info}"
        assert x + w + right <= ux + uw and y + h + bottom <= uy + uh, f"{label}: frame ends off the usable area: {info}"
    print(f"ok {label}: win={info['win']} pos={info['pos']} usable={info['usable']} borders={info['borders']}")


def main() -> None:
    with scratch_dir("dagda-fit-") as tmp:
        counter = Path(tmp) / f"counter{EXE}"
        subprocess.run(
            [*odin_cmd(), "build", str(ROOT / "examples" / "counter"), f"-collection:dagda={ROOT}", f"-out:{counter}"],
            cwd=ROOT,
            check=True,
        )
        if HEADLESS:
            info = window_info(counter, HUGE, "")
            assert wh(info["win"]) == HUGE, f"headless window was fitted: {info}"
            print(f"ok headless: {info['driver']} window stays {info['win']}")
        else:
            for scale in ("", "1.5"):
                check_fits(window_info(counter, HUGE, scale), f"{HUGE[0]}x{HUGE[1]} at {scale or 'native'} scale")
            info = window_info(counter, (320, 200), "1.5")
            assert wh(info["win"]) == (480, 300), f"a window that fits changed size: {info}"
            print(f"ok 320x200 at 1.5 stays {info['win']}")
    print("PASS e2e_window_fit")


if __name__ == "__main__":
    main()
