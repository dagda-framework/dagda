#!/usr/bin/env python3
"""System title bar colours follow App.palette (#449).

Starts examples/themed-chrome and reads `title-bar-color` on --control-stdin:

  none    no palette: the title bar is never touched (applied=0).
  custom  the sepia palette's title_bar, title_bar_text and title_bar_border,
          light (dark mode off).
  tokens  controls tokens: light under a light appearance; after the driver's
          `prefer --appearance dark`, the palette is rebuilt dark and the
          title bar follows (dark mode on, a dark caption).

With the windows video driver it also checks what the window has now (read
live when asked): dark mode reads back as wanted, and each colour was
accepted ("?": DWM takes caption, text and border colours but does not read
them back) or refused ("x": Windows 10 and Server 2022 have no caption
colours). It then sends the window WM_SETTINGCHANGE "ImmersiveColorSet",
which makes SDL reset dark mode from the system theme (an accent colour
change does this too, with no SDL event), and checks the app's dark mode is
back. Headless drivers report platform=none.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/themed-chrome/tests/e2e_title_bar_color.py
    python examples/themed-chrome/tests/e2e_title_bar_color.py   (Windows desktop)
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


class App:
    def __init__(self, binary: Path, client: Path, tmp: str, palette: str, scheme: str):
        self.client = client
        self.sock = str(Path(tmp) / f"{palette}.sock")
        env = dict(os.environ, DAGDA_APPEARANCE_SCHEME=scheme)
        self.proc = subprocess.Popen(
            [str(binary), "--palette", palette, "--control-stdin", "--socket", self.sock],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            env=env,
        )
        self.lines: queue.Queue[str] = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        deadline = time.monotonic() + 15
        while not Path(self.sock).exists():
            assert self.proc.poll() is None, "app exited early"
            assert time.monotonic() < deadline, "no driver socket"
            time.sleep(0.05)

    def _read(self) -> None:
        for line in self.proc.stdout:
            self.lines.put(line.rstrip("\n"))

    def colors(self) -> dict[str, str]:
        self.proc.stdin.write("title-bar-color\n")
        self.proc.stdin.flush()
        deadline = time.monotonic() + 10
        while True:
            got = self.lines.get(timeout=max(0.1, deadline - time.monotonic()))
            if got.startswith("CONTROL_"):
                assert got.startswith("CONTROL_OK title-bar-color"), got
                return dict(part.split("=", 1) for part in got.split() if "=" in part)

    def wait_colors(self, ok, what: str) -> dict[str, str]:
        deadline = time.monotonic() + 10
        while True:
            got = self.colors()
            if ok(got):
                return got
            assert time.monotonic() < deadline, f"{what}: {got}"
            time.sleep(0.1)

    def prefer(self, *args: str) -> None:
        out = subprocess.run([str(self.client), self.sock, "prefer", *args], capture_output=True, text=True, timeout=10)
        assert out.returncode == 0, out

    def close(self) -> None:
        try:
            self.proc.stdin.write("quit\n")
            self.proc.stdin.flush()
            self.proc.wait(timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            self.proc.kill()
            self.proc.wait(timeout=5)


def check_platform(c: dict[str, str], label: str) -> None:
    """What the window really got, against what was wanted."""
    if HEADLESS or os.name != "nt":
        # Linux and headless drivers leave the title bar to the desktop.
        if HEADLESS:
            assert c["platform"] == "none", f"{label}: {c}"
        return
    assert c["platform"] == "windows", f"{label}: {c}"
    assert c["dark"] == c["want_dark"], f"{label}: dark mode reads back {c['dark']}, wanted {c['want_dark']}: {c}"
    for got, want in (("caption", "want"), ("text", "want_text"), ("border", "want_border")):
        if c[want] == "-":
            assert c[got] == "-", f"{label}: {got} reported without being asked: {c}"
        else:
            # A read-back value must match; "?" accepted but unreadable;
            # "x" refused (no caption colours before Windows 11).
            assert c[got] in (c[want], "?", "x"), f"{label}: {got} is {c[got]}, wanted {c[want]}: {c}"


def immersive_color_set(app: "App", label: str) -> None:
    """Send the app's window the theme message SDL resets dark mode on, then
    check the app's dark mode is back (Windows desktop only)."""
    if HEADLESS or os.name != "nt":
        return
    import ctypes
    from ctypes import wintypes as W

    u32 = ctypes.WinDLL("user32")
    found: list[int] = []
    proto = ctypes.WINFUNCTYPE(W.BOOL, W.HWND, W.LPARAM)

    def each(hwnd, _):
        pid = W.DWORD()
        u32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if pid.value == app.proc.pid and u32.IsWindowVisible(hwnd):
            found.append(hwnd)
        return True

    u32.EnumWindows(proto(each), 0)
    assert found, f"{label}: no visible window for pid {app.proc.pid}"
    u32.SendMessageTimeoutW.argtypes = [W.HWND, W.UINT, W.WPARAM, ctypes.c_wchar_p, W.UINT, W.UINT, ctypes.POINTER(ctypes.c_size_t)]
    res = ctypes.c_size_t()
    sent = u32.SendMessageTimeoutW(found[0], 0x001A, 0, "ImmersiveColorSet", 0x0002, 5000, ctypes.byref(res))
    assert sent, f"{label}: WM_SETTINGCHANGE was not delivered"
    c = app.colors()
    assert c["dark"] == c["want_dark"], f"{label}: dark mode {c['dark']} after ImmersiveColorSet, wanted {c['want_dark']}: {c}"
    print(f"ok {label}: dark mode {c['dark']} kept after ImmersiveColorSet")


def main() -> None:
    with scratch_dir("dagda-tbc-") as tmp:
        binary = Path(tmp) / f"themed-chrome{EXE}"
        client = Path(tmp) / f"dagda-client{EXE}"
        for pkg, out in (("examples/themed-chrome", binary), ("examples/dagda-client", client)):
            subprocess.run([*odin_cmd(), "build", str(ROOT / pkg), f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)

        app = App(binary, client, tmp, "none", "light")
        try:
            c = app.colors()
            assert c["applied"] == "0" and c["want"] == "-", f"none touched the title bar: {c}"
            print("ok none: title bar left alone")
        finally:
            app.close()

        app = App(binary, client, tmp, "custom", "light")
        try:
            c = app.colors()
            assert (c["want"], c["want_text"], c["want_border"], c["want_dark"]) == ("F0E6D2", "322212", "AA8C64", "0"), c
            assert c["applied"] == "1", c
            check_platform(c, "custom")
            print(f"ok custom: {c}")
            immersive_color_set(app, "custom")
        finally:
            app.close()

        app = App(binary, client, tmp, "tokens", "light")
        try:
            light = app.colors()
            assert light["want_dark"] == "0" and light["want"] != "-", light
            check_platform(light, "tokens light")
            app.prefer("--appearance", "dark")
            dark = app.wait_colors(lambda c: c["want_dark"] == "1", "switching to dark")
            assert dark["want"] != light["want"], f"caption did not change: {light} -> {dark}"
            check_platform(dark, "tokens dark")
            immersive_color_set(app, "tokens dark")
            print(f"ok tokens: light {light['want']} -> dark {dark['want']} (platform {dark['platform']}, dark={dark['dark']})")
        finally:
            app.close()
    print("PASS e2e_title_bar_color")


if __name__ == "__main__":
    main()
