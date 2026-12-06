#!/usr/bin/env python3
"""End-to-end process fixture for GH #187: native click count & unconsumed Enter."""

import json
import os
import pathlib
import socket
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[3]
ODIN = str(ROOT / "scripts" / "odin.sh")
EXAMPLE = ROOT / "examples" / "slide-sorter-input"


def send_driver(sock_path: str, req: dict) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5.0)
        s.connect(sock_path)
        s.sendall((json.dumps(req) + "\n").encode("utf-8"))
        data = b""
        while not data.endswith(b"\n"):
            chunk = s.recv(4096)
            if not chunk:
                break
            data += chunk
        return json.loads(data.decode("utf-8"))


def wait_socket(sock_path: str, proc: subprocess.Popen, timeout: float = 10.0) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"app exited early with {proc.returncode}")
        if os.path.exists(sock_path):
            try:
                resp = send_driver(sock_path, {"op": "inspect"})
                if resp.get("ok"):
                    return
            except OSError:
                pass
        time.sleep(0.05)
    raise TimeoutError(f"driver socket {sock_path} never came up")


def send_control(proc: subprocess.Popen, cmd: str) -> str:
    assert proc.stdin is not None and proc.stdout is not None
    proc.stdin.write(cmd + "\n")
    proc.stdin.flush()
    while True:
        line = proc.stdout.readline()
        if not line:
            raise AssertionError(f"control command {cmd!r} hit EOF")
        line = line.strip()
        if line.startswith("CONTROL_OK"):
            return line
        if line.startswith("CONTROL_ERR"):
            raise AssertionError(f"control command {cmd!r} failed: {line!r}")


def status_text(sock_path: str) -> str:
    resp = send_driver(sock_path, {"op": "inspect"})
    assert resp.get("ok"), resp
    for el in resp["elements"]:
        if el.get("role") == "status":
            return el.get("text", "")
    raise AssertionError("status element not found")


def wait_status(sock_path: str, substr: str, timeout: float = 3.0) -> str:
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        last = status_text(sock_path)
        if substr in last:
            return last
        time.sleep(0.03)
    raise AssertionError(f"expected {substr!r} in status, got {last!r}")


def element_center(sock_path: str, role: str) -> tuple[float, float]:
    resp = send_driver(sock_path, {"op": "inspect"})
    for el in resp["elements"]:
        if el.get("role") == role:
            b = el["bounds"]
            return b["x"] + b["width"] / 2.0, b["y"] + b["height"] / 2.0
    raise AssertionError(f"role {role!r} not found")


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="dagda-sorter-") as tmp:
        binary = os.path.join(tmp, "slide-sorter")
        subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"])

        sock_path = os.path.join(tmp, "driver.sock")
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        proc = subprocess.Popen(
            [binary, "--socket", sock_path, "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            wait_socket(sock_path, proc)

            ax, ay = element_center(sock_path, "thumb.a")
            bx, by = element_center(sock_path, "thumb.b")

            # 1. Single click A -> selects A, does not open.
            send_control(proc, f"click {ax:.1f} {ay:.1f}")
            st = wait_status(sock_path, "selected=A")
            assert "opened=none opens=0" in st, st

            # 2. Right arrow selects B; Return opens B once.
            send_control(proc, "key right")
            wait_status(sock_path, "selected=B")
            send_control(proc, "key enter")
            st = wait_status(sock_path, "opened=B opens=1")
            assert "selected=B" in st, st

            # 3. Left arrow selects A; keypad Enter opens A.
            send_control(proc, "key left")
            wait_status(sock_path, "selected=A")
            send_control(proc, "key kp_enter")
            st = wait_status(sock_path, "opened=A opens=2")
            assert "selected=A" in st, st

            # 4. Native double-click on B -> selects B and opens B once (opens=3).
            send_control(proc, f"double-click {bx:.1f} {by:.1f}")
            st = wait_status(sock_path, "opened=B opens=3")
            assert "selected=B" in st, st

            # 5. Drag A -> moves A without opening, keeps A selected.
            send_control(proc, f"down {ax:.1f} {ay:.1f}")
            send_control(proc, f"move {ax + 30:.1f} {ay + 15:.1f}")
            send_control(proc, f"up {ax + 30:.1f} {ay + 15:.1f}")
            st = wait_status(sock_path, "a=70,55")
            assert "selected=A" in st and "opens=3" in st, st

            # 6. Click editable notes field: Return and keypad Enter are consumed by field.
            nx, ny = element_center(sock_path, "notes")
            send_control(proc, f"click {nx:.1f} {ny:.1f}")
            send_control(proc, "key enter")
            send_control(proc, "key kp_enter")
            time.sleep(0.1)
            st = status_text(sock_path)
            assert "opens=3" in st and "btn=0" in st, st

            # 7. Tab to Action button: Enter activates button, does not call on_key.
            send_control(proc, "key tab")
            send_control(proc, "key enter")
            st = wait_status(sock_path, "btn=1")
            assert "opens=3" in st, st

            print(f"ALL SLIDE-SORTER SCENARIOS PASSED ({env['SDL_VIDEODRIVER']})")
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    main()
