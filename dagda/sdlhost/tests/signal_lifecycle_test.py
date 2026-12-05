#!/usr/bin/env python3
"""POSIX signal-lifecycle regression, in an isolated child
so the test runner's own dispositions stay intact.

The child installs recognizable prior dispositions for
SIGINT/SIGTERM/SIGPIPE, calls sdlhost.run, and must get all
three back — after an ordinary window exit and after a
failed host startup. It then proves its restored custom
SIGINT handler actually receives the signal.

    python3 dagda/sdlhost/tests/signal_lifecycle_test.py

POSIX-only. ODIN points at the pinned compiler wrapper.
"""
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
EXE = ".exe" if os.name == "nt" else ""


class LineReader:
    def __init__(self, stream):
        self.lines = []
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, args=(stream,), daemon=True).start()

    def _pump(self, stream):
        try:
            for raw in iter(stream.readline, b""):
                with self.cond:
                    self.lines.append(raw.decode(errors="replace").rstrip("\r\n"))
                    self.cond.notify_all()
        except Exception:
            pass
        with self.cond:
            self.lines.append(None)
            self.cond.notify_all()

    def wait_for(self, prefix, timeout=15.0):
        deadline = time.monotonic() + timeout
        with self.cond:
            seen = 0
            while True:
                while seen < len(self.lines):
                    line = self.lines[seen]
                    seen += 1
                    if line is None:
                        raise AssertionError(f"child exited waiting for {prefix!r}; lines={self.lines}")
                    if line.startswith(prefix):
                        return line
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(f"timed out after {timeout}s waiting for {prefix!r}; lines={self.lines}")
                self.cond.wait(remaining)


def stop(proc):
    if proc is not None and proc.poll() is None:
        proc.kill()
        proc.wait(timeout=5)


def exercise(child_bin, sock, deliver_quit, expected_code):
    env = {**os.environ, "SDL_VIDEODRIVER": "dummy", "SDL_AUDIODRIVER": "dummy"}
    proc = subprocess.Popen([str(child_bin), "--socket", str(sock), "--control-stdin"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            bufsize=0, env=env, cwd=ROOT)
    try:
        reader = LineReader(proc.stdout)
        if deliver_quit:
            assert reader.wait_for("Listening") == f"Listening {sock}"
            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
        exited = reader.wait_for("HOST_EXITED")
        assert f"code={expected_code}" in exited, exited
        restored = reader.wait_for("PRIOR_", timeout=10.0)
        assert restored == "PRIOR_RESTORED", restored
        os.kill(proc.pid, signal.SIGINT)
        received = reader.wait_for("PRIOR_HANDLER_", timeout=20.0)
        assert received == "PRIOR_HANDLER_RECEIVED", received
        rc = proc.wait(timeout=10)
        assert rc == 0, f"child exit {rc}"
    except BaseException as exc:
        rc = proc.poll()
        stop(proc)
        stderr = ""
        try:
            stderr = proc.stderr.read().decode(errors="replace")
        except Exception:
            pass
        raise AssertionError(f"{exc}; child_exit={rc} stderr={stderr!r}") from exc
    finally:
        stop(proc)


def main():
    if os.name == "nt":
        print("signal_lifecycle_test is POSIX-only")
        return 0
    tmp = Path(tempfile.mkdtemp(prefix="dagda-signal-lifecycle."))
    try:
        child_bin = tmp / f"signal-child{EXE}"
        subprocess.check_call([ODIN, "build", "dagda/sdlhost/tests/signal_child",
                               "-collection:dagda=.", f"-out:{child_bin}"], cwd=ROOT)
        errors = []
        for name, deliver_quit, expected in [("ordinary-exit", True, 0), ("failed-startup", False, 1)]:
            d = tmp / name
            d.mkdir()
            sock = d / "app.sock"
            if not deliver_quit:
                sock.write_text("occupied")  # server_start fails inside run
            try:
                exercise(child_bin, sock, deliver_quit, expected)
                print(f"[{name}] prior dispositions restored and custom SIGINT handler received its signal: PASS")
            except Exception as exc:
                errors.append(f"{name}: {exc}")
                print(f"[{name}] FAIL: {exc}")
        if errors:
            raise AssertionError("; ".join(errors))
        print("signal lifecycle regression passed")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
