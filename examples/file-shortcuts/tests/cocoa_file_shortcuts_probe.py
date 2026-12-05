#!/usr/bin/env python3
"""Native macOS probe for the New, Open, Save and Save As menu shortcuts.

Runs examples/file-shortcuts in a real Cocoa window with no --control-stdin,
so SDL text input stays live, and drives it only with native macOS keyboard
events:

- Input provenance: CoreGraphics keyboard events (CGEventCreateKeyboardEvent)
  posted with CGEventPostToPid to the fixture's own process ID. They reach no
  other application.
- Before every key the probe asks System Events whether the fixture's process
  is frontmost and refuses to post if it is not. It activates the fixture once
  through System Events at the start and re-activates the previously frontmost
  application at the end.

Steps (all native):
  Tab                 focus the title field ("abcd")
  Right, Left, Left   put the caret at ab|cd, whatever Tab selected
  Cmd+N, Cmd+O, Cmd+S, Cmd+Shift+S
  x                   typed into the same field

Pass: exactly four ACTION lines, in order, with ids 40, 41, 42, 43 and
origin=local (Save As never also runs Save), then COMMIT text=abxcd, which
shows the field kept focus and its caret through all four commands.

Requires macOS, a logged-in desktop session, and permission for this
terminal to post events and script System Events.
"""

from __future__ import annotations

import argparse
import ctypes
import os
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = ROOT / "scripts" / "odin.sh"

KEY_TAB = 48
KEY_LEFT = 123
KEY_RIGHT = 124
KEY_N = 45
KEY_O = 31
KEY_S = 1
KEY_X = 7
KEY_COMMAND = 55
KEY_SHIFT = 56
FLAG_SHIFT = 1 << 17
FLAG_COMMAND = 1 << 20
EVENT_FLAGS_CHANGED = 12

EXPECTED_ACTIONS = [
    "ACTION new id=40 origin=local",
    "ACTION open id=41 origin=local",
    "ACTION save id=42 origin=local",
    "ACTION save_as id=43 origin=local",
]
EXPECTED_COMMIT = "COMMIT text=abxcd"


class Keyboard:
    """Native keyboard events for one process, via CGEventPostToPid."""

    def __init__(self, pid: int) -> None:
        cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        cg.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
        cg.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
        cg.CGEventSetFlags.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
        cg.CGEventSetFlags.restype = None
        cg.CGEventSetType.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
        cg.CGEventSetType.restype = None
        cg.CGEventPostToPid.argtypes = [ctypes.c_int, ctypes.c_void_p]
        cg.CGEventPostToPid.restype = None
        cg.CGPreflightPostEventAccess.argtypes = []
        cg.CGPreflightPostEventAccess.restype = ctypes.c_bool
        cf.CFRelease.argtypes = [ctypes.c_void_p]
        cf.CFRelease.restype = None
        self.cg, self.cf, self.pid = cg, cf, pid
        self.post_access = bool(cg.CGPreflightPostEventAccess())

    def _post(self, keycode: int, down: bool, flags: int, flags_changed: bool = False) -> None:
        ev = self.cg.CGEventCreateKeyboardEvent(None, keycode, down)
        if not ev:
            raise RuntimeError(f"CGEventCreateKeyboardEvent({keycode}, {down}) returned NULL")
        try:
            if flags_changed:
                self.cg.CGEventSetType(ev, EVENT_FLAGS_CHANGED)
            self.cg.CGEventSetFlags(ev, flags)
            self.cg.CGEventPostToPid(self.pid, ev)
        finally:
            self.cf.CFRelease(ev)

    def press(self, keycode: int, flags: int = 0) -> None:
        """Press a key the way a keyboard does: each modifier key goes down
        first as its own flags-changed event (SDL's Cocoa backend tracks
        modifier state from those, not from the flags on the letter key),
        then the key, then the modifiers come back up in reverse order."""
        modifiers = [(KEY_COMMAND, FLAG_COMMAND), (KEY_SHIFT, FLAG_SHIFT)]
        held = 0
        pressed = []
        for mod_key, mod_flag in modifiers:
            if flags & mod_flag:
                held |= mod_flag
                self._post(mod_key, True, held, flags_changed=True)
                pressed.append((mod_key, mod_flag))
                time.sleep(0.03)
        self._post(keycode, True, held)
        time.sleep(0.03)
        self._post(keycode, False, held)
        time.sleep(0.03)
        for mod_key, mod_flag in reversed(pressed):
            held &= ~mod_flag
            self._post(mod_key, False, held, flags_changed=True)
            time.sleep(0.03)
        time.sleep(0.15)


def osascript(script: str) -> str:
    out = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=20)
    if out.returncode != 0:
        raise RuntimeError(f"osascript failed: {out.stderr.strip()}")
    return out.stdout.strip()


def screen_locked() -> bool:
    """CGSSessionScreenIsLocked from the current login session."""
    quartz = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    quartz.CGSessionCopyCurrentDictionary.argtypes = []
    quartz.CGSessionCopyCurrentDictionary.restype = ctypes.c_void_p
    cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFStringCreateWithCString.restype = ctypes.c_void_p
    cf.CFDictionaryGetValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    cf.CFDictionaryGetValue.restype = ctypes.c_void_p
    cf.CFBooleanGetValue.argtypes = [ctypes.c_void_p]
    cf.CFBooleanGetValue.restype = ctypes.c_bool
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None
    session = quartz.CGSessionCopyCurrentDictionary()
    if not session:
        return True  # no console session: treat as unavailable
    key = cf.CFStringCreateWithCString(None, b"CGSSessionScreenIsLocked", 0x08000100)
    try:
        value = cf.CFDictionaryGetValue(session, key)
        return bool(value) and cf.CFBooleanGetValue(value)
    finally:
        cf.CFRelease(key)
        cf.CFRelease(session)


def frontmost_pid() -> int:
    return int(osascript('tell application "System Events" to get unix id of first process whose frontmost is true'))


def activate_pid(pid: int) -> None:
    osascript(f'tell application "System Events" to set frontmost of (first process whose unix id is {pid}) to true')


class Lines:
    def __init__(self, stream) -> None:
        self.fd = stream.fileno()
        self.buf = bytearray()
        self.seen: list[str] = []

    def drain(self, timeout: float) -> None:
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            ready, _, _ = select.select([self.fd], [], [], remaining)
            if not ready:
                return
            chunk = os.read(self.fd, 4096)
            if not chunk:
                return
            self.buf += chunk
            while (nl := self.buf.find(b"\n")) >= 0:
                self.seen.append(self.buf[:nl].decode("utf-8").rstrip("\r"))
                del self.buf[: nl + 1]

    def wait_for(self, text: str, timeout: float) -> bool:
        deadline = time.monotonic() + timeout
        while text not in self.seen and time.monotonic() < deadline:
            self.drain(0.1)
        return text in self.seen


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--trace", default="", help="write the trace to this file as well")
    args = parser.parse_args()
    if sys.platform != "darwin":
        print("SKIP: native Cocoa probe needs macOS")
        return 3

    trace: list[str] = []

    def log(line: str) -> None:
        print(line, flush=True)
        trace.append(line)

    build_dir = Path(tempfile.mkdtemp(prefix="dagda-file-shortcuts."))
    binary = build_dir / "file-shortcuts"
    subprocess.run(
        [str(ODIN), "build", "examples/file-shortcuts", "-collection:dagda=.", f"-out:{binary}"],
        cwd=ROOT, check=True,
    )
    env = dict(os.environ)
    for name in ("SDL_VIDEODRIVER", "SDL_VIDEO_DRIVER", "SDL_RENDER_DRIVER"):
        env.pop(name, None)

    if screen_locked():
        print("FAIL: the screen is locked; unlock the session and rerun. No keys posted.")
        return 2
    previous_front = frontmost_pid()
    proc = subprocess.Popen([str(binary)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, cwd=ROOT)
    assert proc.stdout is not None
    lines = Lines(proc.stdout)
    ok = False
    try:
        if not lines.wait_for("READY", 15):
            log(f"FAIL: fixture never printed READY; stdout={lines.seen}")
            return 1
        kb = Keyboard(proc.pid)
        log(f"fixture pid={proc.pid} driver=cocoa (SDL video env unset)")
        log(f"input provenance: native macOS keyboard events, CGEventCreateKeyboardEvent + CGEventPostToPid(pid={proc.pid}), modifier keys pressed as flags-changed events; CGPreflightPostEventAccess={kb.post_access}")

        activate_pid(proc.pid)
        deadline = time.monotonic() + 5
        while frontmost_pid() != proc.pid and time.monotonic() < deadline:
            time.sleep(0.1)
        if frontmost_pid() != proc.pid:
            log("FAIL: could not make the fixture frontmost; no keys posted")
            return 1
        log("activation: System Events set frontmost; fixture verified frontmost before every key")
        time.sleep(0.3)

        def press(label: str, keycode: int, flags: int = 0) -> None:
            if screen_locked() or frontmost_pid() != proc.pid:
                raise RuntimeError(f"fixture lost frontmost (or the screen locked) before {label}; refusing to post")
            kb.press(keycode, flags)
            lines.drain(0.2)
            log(f"key {label}")

        press("Tab", KEY_TAB)
        press("Right", KEY_RIGHT)
        press("Left", KEY_LEFT)
        press("Left", KEY_LEFT)
        press("Cmd+N", KEY_N, FLAG_COMMAND)
        press("Cmd+O", KEY_O, FLAG_COMMAND)
        press("Cmd+S", KEY_S, FLAG_COMMAND)
        press("Cmd+Shift+S", KEY_S, FLAG_COMMAND | FLAG_SHIFT)
        press("x", KEY_X)
        lines.wait_for(EXPECTED_COMMIT, 3)
        lines.drain(0.5)

        actions = [line for line in lines.seen if line.startswith("ACTION ")]
        commits = [line for line in lines.seen if line.startswith("COMMIT ")]
        for line in lines.seen:
            log(f"fixture: {line}")
        ok = actions == EXPECTED_ACTIONS and commits == [EXPECTED_COMMIT]
        if actions != EXPECTED_ACTIONS:
            log(f"FAIL: actions {actions!r}, want {EXPECTED_ACTIONS!r}")
        if commits != [EXPECTED_COMMIT]:
            log(f"FAIL: commits {commits!r}, want [{EXPECTED_COMMIT!r}]")
        log("cocoa_file_shortcuts_probe: PASS" if ok else "cocoa_file_shortcuts_probe: FAIL")
        return 0 if ok else 1
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
        try:
            activate_pid(previous_front)
        except RuntimeError:
            pass
        if args.trace:
            Path(args.trace).write_text("\n".join(trace) + "\n", encoding="utf-8")


if __name__ == "__main__":
    raise SystemExit(main())
