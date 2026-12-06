#!/usr/bin/env python3
"""Driver-scripted acceptance test for examples/file-shortcuts Open... and Save As... dialogs.

Works on Linux, macOS, and Windows: exercises headless driver dialog inspection,
multi-select paths, single path, cancel, error, explicit automated mode, and
pre-armed dialog answers over the --socket driver.
"""

import json
import os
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


def driver_call(client_bin: Path, sock_path: str, req: dict) -> dict:
    proc = subprocess.run(
        [str(client_bin), sock_path, "raw", json.dumps(req)],
        capture_output=True,
        text=True,
        timeout=5.0,
    )
    if proc.returncode != 0:
        raise AssertionError(f"dagda-client failed ({proc.returncode}): {proc.stderr.strip()}")
    return json.loads(proc.stdout.strip())


def start_reader(stream):
    q: queue.Queue = queue.Queue()

    def _pump():
        try:
            for raw in iter(stream.readline, b""):
                q.put(raw.decode("utf-8", errors="replace").strip())
        finally:
            q.put(None)

    t = threading.Thread(target=_pump, daemon=True)
    t.start()
    return q


def read_until(proc, q: queue.Queue, predicate, timeout=5.0):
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


def run_driver_scenario(bin_path: Path, client_bin: Path, video_driver: str) -> None:
    with tempfile.TemporaryDirectory(prefix="dagda-fs-dlg-") as td:
        sock_path = os.path.join(td, "x.sock")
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
        out_q = start_reader(proc.stdout)
        try:
            read_until(proc, out_q, lambda l: l == "READY")

            # Initially no dialog pending.
            st0 = driver_call(client_bin, sock_path, {"op": "dialog"})
            assert st0["ok"] and not st0["pending"] and not st0["armed"], f"[{video_driver}] {st0}"

            # 1. Invoke Open... (id=41), verify pending open multi-select, answer with 2 paths.
            inv = driver_call(client_bin, sock_path, {"op": "invoke", "id": 41, "action": "activate"})
            assert inv.get("ok"), inv
            st1 = driver_call(client_bin, sock_path, {"op": "dialog"})
            assert st1["ok"] and st1["pending"] and not st1["native_open"] and st1["kind"] == "open" and st1["allow_many"], st1

            ans1 = driver_call(
                client_bin,
                sock_path,
                {"op": "dialog-answer", "paths": ["/tmp/first.md", "/tmp/second.txt"]},
            )
            assert ans1 == {"ok": True, "status": "ok"}, ans1
            lines = read_until(proc, out_q, lambda l: l.startswith("DIALOG open "))
            assert "DIALOG open status=ok paths=/tmp/first.md,/tmp/second.txt" in lines, lines

            # 2. Invoke Save As... (id=43), verify pending save, answer with single path.
            inv2 = driver_call(client_bin, sock_path, {"op": "invoke", "id": 43, "action": "activate"})
            assert inv2.get("ok"), inv2
            st2 = driver_call(client_bin, sock_path, {"op": "dialog"})
            assert st2["ok"] and st2["pending"] and st2["kind"] == "save" and not st2["allow_many"], st2

            ans2 = driver_call(client_bin, sock_path, {"op": "dialog-answer", "path": "/tmp/out.vdeck"})
            assert ans2 == {"ok": True, "status": "ok"}, ans2
            lines2 = read_until(proc, out_q, lambda l: l.startswith("DIALOG save "))
            assert "DIALOG save status=ok paths=/tmp/out.vdeck" in lines2, lines2

            # 3. Invoke Open... again and Cancel -> distinct from Error.
            assert driver_call(client_bin, sock_path, {"op": "invoke", "id": 41, "action": "activate"}).get("ok")
            ans3 = driver_call(client_bin, sock_path, {"op": "dialog-answer", "cancel": True})
            assert ans3 == {"ok": True, "status": "cancelled"}, ans3
            lines3 = read_until(proc, out_q, lambda l: l.startswith("DIALOG open "))
            assert "DIALOG open status=cancelled paths=" in lines3, lines3

            # 4. Invoke Save As... again and Error -> distinct from Cancel.
            assert driver_call(client_bin, sock_path, {"op": "invoke", "id": 43, "action": "activate"}).get("ok")
            ans4 = driver_call(client_bin, sock_path, {"op": "dialog-answer", "error": "portal failed"})
            assert ans4 == {"ok": True, "status": "error"}, ans4
            lines4 = read_until(proc, out_q, lambda l: l.startswith("DIALOG save "))
            assert "DIALOG save status=error error=portal failed" in lines4, lines4

            # 5. Pre-armed desktop-safe answer: arm before invoking Open... -> completes without OS panel.
            dm = driver_call(client_bin, sock_path, {"op": "dialog-mode", "automated": True})
            assert dm == {"ok": True, "automated": True}, dm
            arm = driver_call(client_bin, sock_path, {"op": "dialog-answer", "arm": True, "path": "/tmp/prearmed.vdeck"})
            assert arm == {"ok": True, "armed": True, "status": "ok"}, arm
            assert driver_call(client_bin, sock_path, {"op": "invoke", "id": 41, "action": "activate"}).get("ok")
            lines5 = read_until(proc, out_q, lambda l: l.startswith("DIALOG open "))
            assert "DIALOG open status=ok paths=/tmp/prearmed.vdeck" in lines5, lines5

            # Verify status label reflects counts & latest dialog status via driver inspect.
            insp = driver_call(client_bin, sock_path, {"op": "inspect", "role": "doc.status"})
            assert insp["ok"] and "open=3 save=0 save_as=2 | open:ok" in insp["elements"][0]["text"], insp

            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            rc = proc.wait(timeout=5)
            assert rc == 0, f"[{video_driver}] exit {rc}: {proc.stderr.read().decode(errors='replace')}"
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
    print(f"PASS: file-shortcuts dialog e2e ({video_driver})")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="dagda-fs-bin-") as td:
        exe_ext = ".exe" if os.name == "nt" else ""
        bin_path = Path(td) / f"file-shortcuts{exe_ext}"
        client_bin = Path(td) / f"dagda-client{exe_ext}"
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
        drivers = [os.environ["SDL_VIDEODRIVER"]] if os.environ.get("SDL_VIDEODRIVER") else (
            ["dummy", "offscreen"] if sys.platform.startswith("linux") else ["dummy"]
        )
        for drv in drivers:
            run_driver_scenario(bin_path, client_bin, drv)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
