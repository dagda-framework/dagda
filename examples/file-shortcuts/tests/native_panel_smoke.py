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
    script = f"""
    tell application "System Events"
      set targetProc to first process whose unix id is {pid}
      set frontmost of targetProc to true
      delay 0.5
      set info to "no-panel"
      repeat 20 times
        try
          if (count of windows of targetProc) > 1 then
            set w to window 1 of targetProc
            set info to "window:" & (name of w as text)
            try
              click button "Cancel" of w
              return "ax-clicked-cancel:" & info
            end try
          end if
          if (count of sheets of window 1 of targetProc) > 0 then
            set sh to sheet 1 of window 1 of targetProc
            set info to "sheet"
            try
              click button "Cancel" of sh
              return "ax-clicked-cancel:" & info
            end try
          end if
        end try
        delay 0.2
      end repeat
      key code 53
      return "escape-sent:" & info
    end tell
    """
    res = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=15)
    return (res.stdout.strip() or res.stderr.strip() or f"osascript-rc={res.returncode}")


def observe_and_cancel_windows(pid: int) -> str:
    ps = f"""
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    $deadline = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $deadline) {{
      $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, {pid}
      )
      $wins = [System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children, $cond
      )
      foreach ($w in $wins) {{
        $cancelCond = New-Object System.Windows.Automation.AndCondition(
          (New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Button
          )),
          (New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::NameProperty, "Cancel"
          ))
        )
        $btn = $w.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cancelCond)
        if ($btn -ne $null) {{
          $name = $w.Current.Name
          $pat = $btn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
          $pat.Invoke()
          Write-Output "uia-clicked-cancel:window=$name"
          exit 0
        }}
      }}
      Start-Sleep -Milliseconds 200
    }}
    Write-Output "uia-panel-not-found"
    exit 1
    """
    res = subprocess.run(["powershell", "-NoProfile", "-Command", ps], capture_output=True, text=True, timeout=15)
    return (res.stdout.strip() or res.stderr.strip() or f"ps-rc={res.returncode}")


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

            inv = driver_call(client_bin, sock_path, {"op": "invoke", "id": 41, "action": "activate"})
            assert inv.get("ok"), inv

            st = driver_call(client_bin, sock_path, {"op": "dialog"})
            assert st["ok"] and st["pending"] and st["native_open"] and st["kind"] == "open", st

            # Desktop policy: driver cannot bypass a genuinely open native OS panel.
            refused = driver_call(client_bin, sock_path, {"op": "dialog-answer", "cancel": True}, allow_error=True)
            assert not refused.get("ok") and refused.get("error") == "Native_Dialog_Open", refused

            if sys_name == "Darwin":
                evidence = observe_and_cancel_macos(proc.pid)
            else:
                evidence = observe_and_cancel_windows(proc.pid)

            lines = read_until(proc, q, lambda l: l.startswith("DIALOG open "), timeout=10.0)
            assert any("DIALOG open status=cancelled" in l for l in lines), f"evidence={evidence} lines={lines}"

            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            rc = proc.wait(timeout=5)
            assert rc == 0, f"exit {rc}: {proc.stderr.read().decode(errors='replace')}"

            print(
                f"PASS NATIVE_SMOKE platform={sys_name} video_driver={video_driver} "
                f"native_open=true driver_refused=Native_Dialog_Open panel_observed={evidence} "
                f"cancel_status=cancelled"
            )
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
