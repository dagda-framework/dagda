#!/usr/bin/env python3
"""Capture Dagda's menu-bar example with its File menu open (#171).

    dagda_menu_capture.py <menu-bar-binary> <dagda-client> <out.png>

Starts the stock menu-bar example (dummy video, control stdin + driver
socket), clicks the File menu title a person would click, and writes the
running window's capture through dagda-client — the Dagda half of the
native-menu side-by-side in the Native visual references workflow.
"""

import json
import os
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path


BUF = bytearray()


def read_line(proc: subprocess.Popen, timeout: float = 15.0) -> str:
    fd = proc.stdout.fileno()
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        nl = BUF.find(b"\n")
        if nl >= 0:
            line = bytes(BUF[:nl]).decode()
            del BUF[:nl + 1]
            return line
        if select.select([fd], [], [], deadline - time.monotonic())[0]:
            chunk = os.read(fd, 4096)
            assert chunk, "menu-bar exited early"
            BUF.extend(chunk)
    raise AssertionError("timed out waiting for menu-bar output")


def read_until(proc: subprocess.Popen, prefix: str, timeout: float = 15.0) -> str:
    # The app prints its own lines (READY) beside the control replies.
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        line = read_line(proc, deadline - time.monotonic())
        if line.startswith(prefix):
            return line
    raise AssertionError(f"timed out waiting for a {prefix!r} line")


def client(client_bin: Path, sock: Path, *args: str) -> dict:
    done = subprocess.run([str(client_bin), str(sock), *args],
                          capture_output=True, text=True, timeout=15)
    assert done.returncode == 0, (args, done.returncode, done.stdout, done.stderr)
    return json.loads(done.stdout)


def main() -> int:
    binary, client_bin, out = (Path(p) for p in sys.argv[1:4])
    tmp = Path(tempfile.mkdtemp(prefix="dagda-menu-capture."))
    sock = tmp / "menu.sock"
    proc = subprocess.Popen(
        [str(binary), "--socket", str(sock), "--control-stdin"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0,
        env={**os.environ, "SDL_VIDEODRIVER": "dummy", "SDL_RENDER_DRIVER": "software"},
    )
    try:
        ready = read_until(proc, "Listening")
        assert ready == f"Listening {sock}", ready

        def control(command: str) -> str:
            proc.stdin.write((command + "\n").encode())
            proc.stdin.flush()
            reply = read_until(proc, "CONTROL")
            assert reply.startswith("CONTROL_OK"), (command, reply)
            return reply

        # Find the File menu title the way an agent would, then click it
        # the way a person would (through the control channel).
        elements = client(client_bin, sock, "inspect")["elements"]
        titles = [e for e in elements if e.get("role") == "menu.title" and e.get("text") == "File"]
        assert len(titles) == 1, titles
        b = titles[0]["bounds"]
        control(f"click {b['x'] + b['width'] / 2:.2f} {b['y'] + b['height'] / 2:.2f}")
        time.sleep(0.4)

        # The File menu must actually be open in the capture: its first
        # item (Stamp) becomes visible as a button-like element.
        elements = client(client_bin, sock, "inspect")["elements"]
        assert any(e.get("text") == "Stamp" for e in elements), \
            [e.get("text") for e in elements]
        client(client_bin, sock, "capture", "--out", str(out))
        control("quit")
        assert proc.wait(timeout=10) == 0
        print(f"dagda menu capture written: {out}")
        return 0
    finally:
        if proc.poll() is None:
            proc.kill()


if __name__ == "__main__":
    raise SystemExit(main())
