#!/usr/bin/env python3
"""End-to-end consumer acceptance test for GH #214 (MIME clipboard & control-stdin file drop).

Exercises a separate consumer process on both SDL_VIDEODRIVER=dummy and
SDL_VIDEODRIVER=offscreen (dummy on macOS/Windows):
  1. Seeds exact PNG bytes (including NULs) via `clipboard-file image/png <path>`,
     triggers primary+V with no field focused, verifies exact bytes & missing MIME=false.
  2. Seeds exact JPEG bytes via `clipboard-file image/jpeg <path>`, invokes the
     Paste button (id=2) through dagda-client, verifies exact JPEG bytes & PNG=false.
  3. Focuses the editable text field (id=1), seeds UTF-8 text via `clipboard`,
     triggers primary+V, verifies text pastes into the field and image paste does not fire.
  4. Injects `drop 200 150 <path with spaces>` through --control-stdin, verifies
     hover + drop callback hit target=10 at exact canvas point (200.00, 150.00) and
     updates inspected status.
  5. Clean quit (exit 0) and temp/socket cleanup.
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
EXE = ".exe" if os.name == "nt" else ""

PNG_BYTES = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\xde\xad\xbe\xef"
JPEG_BYTES = b"\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\xff\xd9"


def odin_cmd() -> list[str]:
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        return ["odin"]
    return [str(ODIN_SH)]


def start_reader(stream) -> queue.Queue:
    q: queue.Queue = queue.Queue()

    def _pump() -> None:
        try:
            for raw in iter(stream.readline, b""):
                q.put(raw.decode("utf-8", errors="replace").strip())
        finally:
            q.put(None)

    threading.Thread(target=_pump, daemon=True).start()
    return q


def read_until(proc, q: queue.Queue, predicate, timeout: float = 10.0) -> list[str]:
    lines = []
    deadline = time.monotonic() + timeout
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise AssertionError(f"Timed out waiting for output; saw {lines}")
        try:
            line = q.get(timeout=min(0.1, rem))
        except queue.Empty:
            if proc.poll() is not None:
                err = proc.stderr.read().decode("utf-8", errors="replace")
                raise AssertionError(f"Exited early ({proc.returncode}): {err}")
            continue
        if line is None:
            raise AssertionError(f"EOF before match; saw {lines}")
        lines.append(line)
        if predicate(line):
            return lines


def client(client_bin: Path, sock_path: str, *args: str) -> dict:
    p = subprocess.run([str(client_bin), sock_path, *args], capture_output=True, text=True, encoding="utf-8", timeout=10.0)
    assert p.returncode == 0, (args, p.stdout, p.stderr)
    return json.loads(p.stdout.strip())


def run_backend(app_bin: Path, client_bin: Path, video_driver: str) -> None:
    paste_key = "cmd+v" if sys.platform == "darwin" else "ctrl+v"
    with tempfile.TemporaryDirectory(prefix=f"dagda-cb-{video_driver}-") as td:
        td_path = Path(td)
        sock_path = str(td_path / "cb.sock")
        png_file = td_path / "sample.png"
        jpg_file = td_path / "sample.jpg"
        drop_dir = td_path / "my drops"
        drop_dir.mkdir()
        drop_file = drop_dir / "slide image 1.png"

        png_file.write_bytes(PNG_BYTES)
        jpg_file.write_bytes(JPEG_BYTES)
        drop_file.write_bytes(PNG_BYTES)

        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = video_driver
        env["SDL_AUDIODRIVER"] = "dummy"
        env["NO_AT_BRIDGE"] = "1"

        proc = subprocess.Popen(
            [str(app_bin), "--socket", sock_path, "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        q = start_reader(proc.stdout)
        try:
            read_until(proc, q, lambda l: l == "READY")

            def send(cmd: str, expect_prefix: str = "CONTROL_OK") -> list[str]:
                proc.stdin.write((cmd + "\n").encode("utf-8"))
                proc.stdin.flush()
                return read_until(proc, q, lambda l: l.startswith(expect_prefix))

            # 1. Seed PNG via clipboard-file and paste via primary+V (no field focused).
            send(f"clipboard-file image/png {png_file}", f"CONTROL_OK clipboard-file image/png {len(PNG_BYTES)}")
            send(f"key {paste_key}", f"CONTROL_OK key {paste_key}")
            paste1 = read_until(proc, q, lambda l: l.startswith("PASTE "))
            p1 = next(l for l in paste1 if l.startswith("PASTE "))
            assert f"mime=image/png len={len(PNG_BYTES)} hex={PNG_BYTES.hex()} has_png=true has_jpeg=false has_missing=false" in p1, p1
            st1 = client(client_bin, sock_path, "inspect", "status.text")["elements"][0]["text"]
            assert st1 == f"Pasted image/png ({len(PNG_BYTES)} bytes)", st1

            # 2. Seed JPEG via clipboard-file and invoke Paste button via driver.
            send(f"clipboard-file image/jpeg {jpg_file}", f"CONTROL_OK clipboard-file image/jpeg {len(JPEG_BYTES)}")
            inv = client(client_bin, sock_path, "invoke", "2", "activate")
            assert inv.get("ok") is True, inv
            paste2 = read_until(proc, q, lambda l: l.startswith("PASTE "))
            p2 = next(l for l in paste2 if l.startswith("PASTE "))
            assert f"mime=image/jpeg len={len(JPEG_BYTES)} hex={JPEG_BYTES.hex()} has_png=false has_jpeg=true has_missing=false" in p2, p2

            # 3. Focus editable field, seed UTF-8 text, paste via primary+V -> text field updated.
            send("click 40 40", "CONTROL_OK click")
            send("clipboard  UTF-8", "CONTROL_OK clipboard")
            send(f"key {paste_key}", f"CONTROL_OK key {paste_key}")
            commit_lines = read_until(proc, q, lambda l: l.startswith("TEXT_COMMIT "))
            assert any("UTF-8" in l for l in commit_lines), commit_lines
            assert not any(l.startswith("PASTE ") for l in commit_lines), commit_lines
            title = client(client_bin, sock_path, "inspect", "editor.title")["elements"][0]["text"]
            assert "UTF-8" in title, title

            # 4. Inject file drop with spaces in path onto drop.zone (id=10) at (200, 150).
            send(f"drop 200 150 {drop_file}", "CONTROL_OK drop 200.00 150.00")
            drop_lines = read_until(proc, q, lambda l: l.startswith("DROP "))
            assert any("HOVER phase=Enter target=10 has_target=true in_canvas=true point=200.00,150.00" in l for l in drop_lines), drop_lines
            dline = next(l for l in drop_lines if l.startswith("DROP "))
            expected_drop = f"DROP count=1 target=10 has_target=true in_canvas=true point=200.00,150.00 path={drop_file}"
            assert dline == expected_drop, (dline, expected_drop)
            st_drop = client(client_bin, sock_path, "inspect", "status.text")["elements"][0]["text"]
            assert st_drop == f"Dropped on 10: {drop_file}", st_drop

            # 5. Clean quit and socket cleanup.
            send("quit", "CONTROL_OK quit")
            rc = proc.wait(timeout=5.0)
            assert rc == 0, f"expected exit 0, got {rc}"
            assert not os.path.exists(sock_path), f"socket not cleaned up: {sock_path}"
            print(f"PASS [{video_driver}] png={len(PNG_BYTES)}B jpeg={len(JPEG_BYTES)}B text={title!r} drop_target=10")
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3.0)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3.0)


def main() -> int:
    backends = ["dummy", "offscreen"] if sys.platform.startswith("linux") else ["dummy"]
    with tempfile.TemporaryDirectory(prefix="dagda-cb-bin-") as td:
        app_bin = Path(td) / f"clipboard-drop{EXE}"
        client_bin = Path(td) / f"dagda-client{EXE}"
        for pkg, out in (("examples/clipboard-drop", app_bin), ("examples/dagda-client", client_bin)):
            subprocess.check_call([*odin_cmd(), "build", pkg, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT)
        for drv in backends:
            run_backend(app_bin, client_bin, drv)
    return 0


if __name__ == "__main__":
    sys.exit(main())
