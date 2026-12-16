#!/usr/bin/env python3
"""Independent native OS file-panel smoke test for macOS (NSOpenPanel) and Windows (IFileDialog).

Separate from headless dummy/offscreen driver automation:
- Launches examples/file-shortcuts on the real desktop video driver (cocoa / windows).
- Triggers Open... over --socket and confirms native_open=true.
- Confirms the desktop safety policy refuses driver dialog-answer with Native_Dialog_Open.
- Observes the native OS panel (macOS AX/System Events or Windows UI Automation) and cancels it.
- Confirms the host receives the real native cancellation (DIALOG open status=cancelled)
  and prints exact evidence of what ran.
"""

import json
import os
import platform
import queue
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"
EXAMPLE_DIR = ROOT / "examples" / "file-shortcuts"
CLIENT_DIR = ROOT / "examples" / "dagda-client"


def odin_cmd() -> list[str]:
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        return ["odin"]
    return [str(ODIN_SH)]


def driver_call(client_bin: Path, sock_path: str, req: dict, allow_error: bool = False) -> dict:
    proc = subprocess.run(
        [str(client_bin), sock_path, "raw", json.dumps(req)],
        capture_output=True,
        text=True,
        timeout=5.0,
    )
    out = proc.stdout.strip()
    if proc.returncode == 0:
        if not out:
            raise AssertionError(f"dagda-client returned empty stdout (stderr={proc.stderr.strip()!r})")
        return json.loads(out)
    if allow_error and proc.returncode == 1 and out:
        data = json.loads(out)
        if isinstance(data, dict) and data.get("ok") is False:
            return data
    raise AssertionError(
        f"dagda-client failed (rc={proc.returncode}, stdout={out!r}, stderr={proc.stderr.strip()!r})"
    )


def start_reader(stream):
    q: queue.Queue = queue.Queue()

    def _pump():
        try:
            for raw in iter(stream.readline, b""):
                q.put(raw.decode("utf-8", errors="replace").strip())
        finally:
            q.put(None)

    threading.Thread(target=_pump, daemon=True).start()
    return q


def read_until(proc, q: queue.Queue, predicate, timeout=10.0):
    lines = []
    deadline = time.monotonic() + timeout
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise AssertionError(f"Timed out waiting for line; saw {lines}")
        try:
            line = q.get(timeout=min(0.1, rem))
        except queue.Empty:
            if proc.poll() is not None:
                raise AssertionError(f"Exited early ({proc.returncode}): {proc.stderr.read().decode(errors='replace')}")
            continue
        if line is None:
            raise AssertionError(f"EOF before match; saw {lines}")
        lines.append(line)
        if predicate(line):
            return lines


def observe_and_cancel_macos(pid: int) -> str:
    # Where the Cancel button sits differs by macOS version: directly in the
    # sheet or window (macOS 15), or inside the panel's split view (macOS 26,
    # #379: there the sheet's only child is a splitter group, so
    # `button "Cancel" of sh` does not exist). Clicking the button through
    # AX needs no keyboard focus; Escape is only the last resort, since it
    # reaches the panel only when the app really is frontmost.
    script = f"""
    on clickCancel(c)
      tell application "System Events"
        try
          click button "Cancel" of c
          return "direct"
        end try
        try
          click button "Cancel" of splitter group 1 of c
          return "splitter-group"
        end try
        try
          click button "Cancel" of group 1 of c
          return "group"
        end try
      end tell
      return ""
    end clickCancel

    tell application "System Events"
      set targetProc to first process whose unix id is {pid}
      try
        set frontmost of targetProc to true
      end try
      delay 0.5
      set info to "no-panel"
      repeat 20 times
        try
          if (count of windows of targetProc) > 1 then
            set w to window 1 of targetProc
            set info to "window:" & (name of w as text)
            set how to my clickCancel(w)
            if how is not "" then return "ax-clicked-cancel:" & info & ":" & how
          end if
          if (count of sheets of window 1 of targetProc) > 0 then
            set sh to sheet 1 of window 1 of targetProc
            set info to "sheet"
            set how to my clickCancel(sh)
            if how is not "" then return "ax-clicked-cancel:" & info & ":" & how
          end if
        end try
        delay 0.2
      end repeat
      try
        set frontmost of targetProc to true
      end try
      key code 53
      return "escape-sent:" & info
    end tell
    """
    res = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=15)
    return (res.stdout.strip() or res.stderr.strip() or f"osascript-rc={res.returncode}")


def observe_and_cancel_windows(pid: int) -> str:
    import ctypes
    from ctypes import wintypes

    user32 = ctypes.windll.user32
    WM_COMMAND = 0x0111
    WM_CLOSE = 0x0010
    BM_CLICK = 0x00F5
    IDCANCEL = 2

    def get_window_text(hwnd) -> str:
        buf = ctypes.create_unicode_buffer(256)
        user32.GetWindowTextW(hwnd, buf, 256)
        return buf.value

    def get_class_name(hwnd) -> str:
        buf = ctypes.create_unicode_buffer(256)
        user32.GetClassNameW(hwnd, buf, 256)
        return buf.value

    def enum_pid_windows() -> list[tuple[int, str, str, bool]]:
        found: list[tuple[int, str, str, bool]] = []

        @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
        def cb(hwnd, _lparam):
            wpid = wintypes.DWORD(0)
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(wpid))
            if wpid.value == pid:
                found.append((
                    int(hwnd),
                    get_class_name(hwnd),
                    get_window_text(hwnd),
                    bool(user32.IsWindowVisible(hwnd)),
                ))
            return True

        user32.EnumWindows(cb, 0)
        return found

    def find_cancel_button(dlg_hwnd: int) -> tuple[int, str]:
        # Standard IFileDialog / #32770 Cancel button has dialog control ID IDCANCEL (2).
        btn = user32.GetDlgItem(dlg_hwnd, IDCANCEL)
        if btn:
            return int(btn), get_window_text(btn)

        found_btn = [0, ""]

        @ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
        def child_cb(ch, _lparam):
            cls = get_class_name(ch)
            txt = get_window_text(ch)
            if cls.lower() == "button" and ("cancel" in txt.lower() or user32.GetDlgCtrlID(ch) == IDCANCEL):
                found_btn[0] = int(ch)
                found_btn[1] = txt
                return False
            return True

        user32.EnumChildWindows(dlg_hwnd, child_cb, 0)
        return found_btn[0], found_btn[1]

    deadline = time.monotonic() + 10.0
    last_wins: list[tuple[int, str, str, bool]] = []
    while time.monotonic() < deadline:
        wins = enum_pid_windows()
        last_wins = wins
        for hwnd, cls, title, vis in wins:
            if cls == "#32770" and vis:
                btn_hwnd, btn_text = find_cancel_button(hwnd)
                if btn_hwnd:
                    user32.PostMessageW(btn_hwnd, BM_CLICK, 0, 0)
                    time.sleep(0.3)
                    if user32.IsWindowVisible(hwnd):
                        user32.PostMessageW(hwnd, WM_COMMAND, IDCANCEL, btn_hwnd)
                    return f"win32-dialog:class={cls},title={title!r},cancel_btn={btn_text!r},hwnd={hwnd}"
                user32.PostMessageW(hwnd, WM_CLOSE, 0, 0)
                return f"win32-dialog-close:class={cls},title={title!r},hwnd={hwnd}"
        time.sleep(0.1)

    return f"win32-panel-not-found:windows={last_wins!r}"


def main() -> int:
    sys_name = platform.system()
    if sys_name == "Darwin":
        video_driver = "cocoa"
    elif sys_name == "Windows":
        video_driver = "windows"
    else:
        print(f"SKIP: native_panel_smoke.py targets macOS/Windows (got {sys_name})")
        return 0

    with tempfile.TemporaryDirectory(prefix="dagda-native-panel-") as td:
        exe_ext = ".exe" if os.name == "nt" else ""
        bin_path = Path(td) / f"file-shortcuts{exe_ext}"
        client_bin = Path(td) / f"dagda-client{exe_ext}"
        sock_path = os.path.join(td, "x.sock")

        subprocess.run(
            odin_cmd() + ["build", str(EXAMPLE_DIR), f"-collection:dagda={ROOT}", f"-out:{bin_path}"],
            check=True,
            cwd=ROOT,
        )
        subprocess.run(
            odin_cmd() + ["build", str(CLIENT_DIR), f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
            cwd=ROOT,
        )

        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = video_driver
        env["SDL_AUDIODRIVER"] = "dummy"
        proc = subprocess.Popen(
            [str(bin_path), "--socket", sock_path, "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        q = start_reader(proc.stdout)
        try:
            read_until(proc, q, lambda l: l == "READY", timeout=10.0)

            evidences = {}
            for kind, cmd_id in (("open", 41), ("save", 43)):
                inv = driver_call(client_bin, sock_path, {"op": "invoke", "id": cmd_id, "action": "activate"})
                assert inv.get("ok"), (kind, inv)

                st = driver_call(client_bin, sock_path, {"op": "dialog"})
                assert st["ok"] and st["pending"] and st["native_open"] and st["kind"] == kind, (kind, st)

                # Desktop policy: driver cannot bypass a genuinely open native OS panel.
                refused = driver_call(client_bin, sock_path, {"op": "dialog-answer", "cancel": True}, allow_error=True)
                assert not refused.get("ok") and refused.get("error") == "Native_Dialog_Open", (kind, refused)

                if sys_name == "Darwin":
                    evidence = observe_and_cancel_macos(proc.pid)
                else:
                    evidence = observe_and_cancel_windows(proc.pid)
                evidences[kind] = evidence
                print(f"NATIVE_SMOKE_OBSERVED platform={sys_name} kind={kind} evidence={evidence}", flush=True)

                lines = read_until(proc, q, lambda l, k=kind: l.startswith(f"DIALOG {k} "), timeout=10.0)
                assert any(f"DIALOG {kind} status=cancelled" in l for l in lines), f"kind={kind} evidence={evidence} lines={lines}"

            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            rc = proc.wait(timeout=5)
            assert rc == 0, f"exit {rc}: {proc.stderr.read().decode(errors='replace')}"

            print(
                f"PASS NATIVE_SMOKE platform={sys_name} video_driver={video_driver} "
                f"native_open=true driver_refused=Native_Dialog_Open "
                f"open_observed={evidences['open']} save_observed={evidences['save']} "
                f"cancel_status=cancelled"
            )
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
