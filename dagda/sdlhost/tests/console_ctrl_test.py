#!/usr/bin/env python3
"""Independent Windows regression: an embedding app's own
console handler must still receive Ctrl+Break after
sdlhost.run returns — after an ordinary host exit and after
a failed host startup.

An isolated child installs its handler before calling
sdlhost.run. This parent starts it in its own process group,
waits (bounded) for HOST_EXITED, delivers Ctrl+Break to the
group, and requires APP_HANDLER_RECEIVED.

    python3 dagda/sdlhost/tests/console_ctrl_test.py

Windows-only. ODIN points at odin.exe on Windows.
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
    """Threaded bounded line reader (no select on pipes)."""

    def __init__(self, stream):
        self.lines = []
        self.cond = threading.Condition()
        self.thread = threading.Thread(target=self._pump, args=(stream,), daemon=True)
        self.thread.start()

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
                        raise AssertionError(f"child exited while waiting for {prefix!r}; lines={self.lines}")
                    if line.startswith(prefix):
                        return line
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(f"timed out after {timeout}s waiting for {prefix!r}; lines={self.lines}")
                self.cond.wait(remaining)


def proc_diag(proc):
    if proc is None:
        return ""
    rc = proc.poll()
    if rc is None:
        try:
            proc.kill()
            rc = proc.wait(timeout=5)
        except Exception:
            rc = proc.poll()
    err = ""
    if proc.stderr is not None:
        try:
            err = proc.stderr.read().decode(errors="replace").strip()
        except Exception:
            pass
    return f" (exit_code={rc}, stderr={err!r})"


def stop(proc):
    if proc is not None and proc.poll() is None:
        proc.kill()
        proc.wait(timeout=5)


def run_case(child_bin, tmp, name, args, deliver_quit):
    sock_dir = tmp / name
    sock_dir.mkdir()
    sock = sock_dir / "app.sock"
    creationflags = subprocess.CREATE_NEW_PROCESS_GROUP if os.name == "nt" else 0
    env = {**os.environ, "SDL_VIDEODRIVER": "dummy", "SDL_AUDIODRIVER": "dummy"}
    proc = subprocess.Popen([str(child_bin), *args, "--socket", str(sock), "--control-stdin"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            bufsize=0, env=env, cwd=ROOT, creationflags=creationflags)
    try:
        reader = LineReader(proc.stdout)
        if deliver_quit:
            line = reader.wait_for("Listening")
            assert line == f"Listening {sock}", line
            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
        exited = reader.wait_for("HOST_EXITED")
        expected = "code=0" if deliver_quit else "code=1"
        assert expected in exited, f"{name}: expected {expected}, got {exited!r}"
        if os.name == "nt":
            proc.send_signal(signal.CTRL_BREAK_EVENT)
        else:
            proc.send_signal(signal.SIGBREAK)
        received = reader.wait_for("APP_HANDLER", timeout=20.0)
        rc = proc.wait(timeout=10)
        assert received.startswith("APP_HANDLER_RECEIVED"), f"{name}: embedding handler did not receive Ctrl+Break after host exit ({received!r})"
        assert rc == 0, f"{name}: child exited {rc}"
        print(f"[{name}] embedding handler received Ctrl+Break after host exit: PASS")
    except Exception as exc:
        raise AssertionError(f"{exc}{proc_diag(proc)}") from exc
    finally:
        stop(proc)


def main():
    if os.name != "nt":
        print("console_ctrl_test is Windows-only")
        return 0
    tmp = Path(tempfile.mkdtemp(prefix="dagda-console-ctrl."))
    try:
        child_bin = tmp / f"console-ctrl-child{EXE}"
        subprocess.check_call([ODIN, "build", "dagda/sdlhost/tests/console_ctrl_child",
                               "-collection:dagda=.", f"-out:{child_bin}"], cwd=ROOT)
        errors = []
        try:
            run_case(child_bin, tmp, "ordinary-exit", [], deliver_quit=True)
        except Exception as exc:
            errors.append(f"ordinary-exit: {exc}")
            print(f"[ordinary-exit] FAIL: {exc}")
        # Failed startup: pre-create the socket path as a
        # regular file so the host cannot bind it.
        sock_dir = tmp / "failed-startup"
        sock_dir.mkdir()
        (sock_dir / "app.sock").write_text("occupied")
        creationflags = subprocess.CREATE_NEW_PROCESS_GROUP if os.name == 'nt' else 0
        env = {**os.environ, "SDL_VIDEODRIVER": "dummy", "SDL_AUDIODRIVER": "dummy"}
        proc = None
        try:
            proc = subprocess.Popen([str(child_bin), "--socket", str(sock_dir / "app.sock"), "--control-stdin"],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    bufsize=0, env=env, cwd=ROOT, creationflags=creationflags)
            reader = LineReader(proc.stdout)
            exited = reader.wait_for("HOST_EXITED")
            assert "code=1" in exited, exited
            proc.send_signal(signal.CTRL_BREAK_EVENT)
            received = reader.wait_for("APP_HANDLER", timeout=20.0)
            assert received.startswith("APP_HANDLER_RECEIVED"), f"failed-startup: {received!r}"
            assert proc.wait(timeout=10) == 0
            print("[failed-startup] embedding handler received Ctrl+Break after failed host startup: PASS")
        except Exception as exc:
            diag = proc_diag(proc)
            errors.append(f"failed-startup: {exc}{diag}")
            print(f"[failed-startup] FAIL: {exc}{diag}")
        finally:
            stop(proc)
        if errors:
            raise AssertionError("; ".join(errors))
        print("console ctrl regression passed")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
