#!/usr/bin/env python3
"""Driver-scripted acceptance test for examples/file-shortcuts Open... and Save As... dialogs.

Exercises both SDL_VIDEODRIVER=dummy and SDL_VIDEODRIVER=offscreen on Linux (and
default headless driver where applicable), answering pending dialogs over the
--socket driver with multi-select paths, single path, cancel, and error.
"""

import json
import os
import select
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"
EXAMPLE_DIR = ROOT / "examples" / "file-shortcuts"


def driver_call(sock_path: str, req: dict) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(3.0)
        s.connect(sock_path)
        s.sendall((json.dumps(req) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode("utf-8").strip())


def read_until(proc, buf: bytearray, predicate, timeout=3.0):
    lines = []
    fd = proc.stdout.fileno()
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        while b"\n" in buf:
            idx = buf.index(b"\n")
            line = buf[:idx].decode("utf-8", errors="replace").strip()
            del buf[:idx + 1]
            lines.append(line)
            if predicate(line):
                return lines
        r, _, _ = select.select([fd], [], [], 0.05)
        if not r:
            if proc.poll() is not None:
                raise AssertionError(f"Exited early ({proc.returncode}): {proc.stderr.read().decode()}")
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        buf.extend(chunk)
    raise AssertionError(f"Timed out waiting for line; saw {lines}")


def run_driver_scenario(bin_path: Path, video_driver: str) -> None:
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
        out_buf = bytearray()
        try:
            read_until(proc, out_buf, lambda l: l == "READY")

            # Initially no dialog pending.
            st0 = driver_call(sock_path, {"op": "dialog"})
            assert st0 == {"ok": True, "pending": False}, f"[{video_driver}] {st0}"

            # 1. Invoke Open... (id=41), verify pending open multi-select, answer with 2 paths.
            inv = driver_call(sock_path, {"op": "invoke", "id": 41, "action": "activate"})
            assert inv.get("ok"), inv
            st1 = driver_call(sock_path, {"op": "dialog"})
            assert st1["ok"] and st1["pending"] and st1["kind"] == "open" and st1["allow_many"], st1

            ans1 = driver_call(
                sock_path,
                {"op": "dialog-answer", "paths": ["/tmp/first.md", "/tmp/second.txt"]},
            )
            assert ans1 == {"ok": True, "status": "ok"}, ans1
            lines = read_until(proc, out_buf, lambda l: l.startswith("DIALOG open "))
            assert "DIALOG open status=ok paths=/tmp/first.md,/tmp/second.txt" in lines, lines

            # 2. Invoke Save As... (id=43), verify pending save, answer with single path.
            inv2 = driver_call(sock_path, {"op": "invoke", "id": 43, "action": "activate"})
            assert inv2.get("ok"), inv2
            st2 = driver_call(sock_path, {"op": "dialog"})
            assert st2["ok"] and st2["pending"] and st2["kind"] == "save" and not st2["allow_many"], st2

            ans2 = driver_call(sock_path, {"op": "dialog-answer", "path": "/tmp/out.vdeck"})
            assert ans2 == {"ok": True, "status": "ok"}, ans2
            lines2 = read_until(proc, out_buf, lambda l: l.startswith("DIALOG save "))
            assert "DIALOG save status=ok paths=/tmp/out.vdeck" in lines2, lines2

            # 3. Invoke Open... again and Cancel -> distinct from Error.
            assert driver_call(sock_path, {"op": "invoke", "id": 41, "action": "activate"}).get("ok")
            ans3 = driver_call(sock_path, {"op": "dialog-answer", "cancel": True})
            assert ans3 == {"ok": True, "status": "cancelled"}, ans3
            lines3 = read_until(proc, out_buf, lambda l: l.startswith("DIALOG open "))
            assert "DIALOG open status=cancelled paths=" in lines3, lines3

            # 4. Invoke Save As... again and Error -> distinct from Cancel.
            assert driver_call(sock_path, {"op": "invoke", "id": 43, "action": "activate"}).get("ok")
            ans4 = driver_call(sock_path, {"op": "dialog-answer", "error": "portal failed"})
            assert ans4 == {"ok": True, "status": "error"}, ans4
            lines4 = read_until(proc, out_buf, lambda l: l.startswith("DIALOG save "))
            assert "DIALOG save status=error error=portal failed" in lines4, lines4

            # Verify status label reflects counts & latest dialog status via driver inspect.
            insp = driver_call(sock_path, {"op": "inspect", "role": "doc.status"})
            assert insp["ok"] and "open=2 save=0 save_as=2 | save:error" in insp["elements"][0]["text"], insp

            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            rc = proc.wait(timeout=5)
            assert rc == 0, f"[{video_driver}] exit {rc}: {proc.stderr.read().decode()}"
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
    print(f"PASS: file-shortcuts dialog e2e ({video_driver})")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="dagda-fs-bin-") as td:
        bin_path = Path(td) / "file-shortcuts"
        subprocess.run(
            [str(ODIN_SH), "build", str(EXAMPLE_DIR), f"-collection:dagda={ROOT}", f"-out:{bin_path}"],
            check=True,
            cwd=ROOT,
        )
        run_driver_scenario(bin_path, "dummy")
        run_driver_scenario(bin_path, "offscreen")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
