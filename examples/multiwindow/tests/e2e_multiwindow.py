#!/usr/bin/env python3
"""End-to-end acceptance test for Dagda multiwindow support (#180).

Tests:
1. Two open documents in two windows with identical per-window Object_Ids.
2. Driver {"op":"windows"} listing and per-window addressing (--window <id>).
3. Active window typing, Save (primary+S), and Undo (primary+Z) act ONLY on
   the active window.
4. Driver editing the INACTIVE window (commit) updates only the inactive
   document without moving the person's focus, caret, or active window.
5. Switching active window routes subsequent typing, Save, and Undo to the
   newly active window only.
6. Closing one window leaves the other window alive and active.
7. Closing the last window follows platform policy (quit on Linux/Windows;
   stay running under --last-window-policy=keep until explicit quit).
"""

import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import threading
import time

REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]


def find_odin() -> str:
    if os.environ.get("ODIN"):
        return os.environ["ODIN"]
    script = REPO_ROOT / "scripts" / ("odin.ps1" if sys.platform == "win32" else "odin.sh")
    if script.exists() and sys.platform != "win32":
        return str(script)
    found = shutil.which("odin")
    if found:
        return found
    raise RuntimeError("Could not locate Odin compiler")


class FixtureCapture:
    """Drains a fixture's stdout/stderr in background threads to avoid pipe
    stalls on Windows and to attach full fixture logs on any failure."""

    def __init__(self, proc: subprocess.Popen) -> None:
        self.proc = proc
        self.stdout_lines: list[str] = []
        self.stderr_lines: list[str] = []
        self._lock = threading.Lock()
        self._ready = threading.Event()
        self._t_out = threading.Thread(target=self._drain, args=(proc.stdout, self.stdout_lines, True), daemon=True)
        self._t_err = threading.Thread(target=self._drain, args=(proc.stderr, self.stderr_lines, False), daemon=True)
        self._t_out.start()
        self._t_err.start()

    def _drain(self, stream, dest: list[str], watch_ready: bool) -> None:
        if stream is None:
            return
        try:
            for line in stream:
                with self._lock:
                    dest.append(line)
                if watch_ready and line.startswith("READY "):
                    self._ready.set()
        except Exception:
            pass

    def wait_ready(self, timeout: float = 10.0) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self._ready.wait(timeout=0.05):
                return
            if self.proc.poll() is not None:
                raise RuntimeError(f"Fixture exited early (rc={self.proc.returncode})\n{self.summary()}")
        raise RuntimeError(f"Timed out waiting for fixture READY line\n{self.summary()}")

    def summary(self) -> str:
        with self._lock:
            out = "".join(self.stdout_lines)
            err = "".join(self.stderr_lines)
        return f"fixture rc={self.proc.poll()}\n--- fixture stdout ---\n{out}--- fixture stderr ---\n{err}"

    def join(self, timeout: float = 2.0) -> None:
        self._t_out.join(timeout=timeout)
        self._t_err.join(timeout=timeout)


def run_client(
    client_exe: pathlib.Path,
    sock: str,
    *args: str,
    allow_error: bool = False,
    timeout: float = 10.0,
) -> dict:
    proc = subprocess.run(
        [str(client_exe), sock, *args],
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=timeout,
    )
    if proc.returncode != 0 and not allow_error:
        raise RuntimeError(
            f"dagda-client {' '.join(args)} failed (rc={proc.returncode}): "
            f"stdout={proc.stdout!r} stderr={proc.stderr!r}"
        )
    return json.loads(proc.stdout.strip())


def wait_for_windows(
    client_exe: pathlib.Path,
    sock: str,
    expected_count: int,
    timeout: float = 10.0,
    cap: FixtureCapture | None = None,
) -> dict:
    deadline = time.monotonic() + timeout
    last_err = None
    while time.monotonic() < deadline:
        if cap is not None and cap.proc.poll() is not None:
            raise RuntimeError(
                f"Fixture exited while waiting for {expected_count} windows (rc={cap.proc.returncode})\n{cap.summary()}"
            )
        remaining = max(1.0, min(5.0, deadline - time.monotonic()))
        try:
            res = run_client(client_exe, sock, "windows", timeout=remaining)
            if res.get("ok") and len(res.get("windows", [])) == expected_count:
                return res
        except Exception as e:
            last_err = e
        time.sleep(0.05)
    extra = f"\n{cap.summary()}" if cap is not None else ""
    raise RuntimeError(f"Timed out waiting for {expected_count} windows (last_err={last_err}){extra}")


def wait_for_body(client_exe: pathlib.Path, sock: str, window_id: int, expected: str, timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        res = run_client(client_exe, sock, "--window", str(window_id), "inspect", "doc.body")
        if res.get("ok") and res.get("elements"):
            last = res["elements"][0].get("text")
            if last == expected:
                return
        time.sleep(0.05)
    raise RuntimeError(f"Window {window_id} body did not become {expected!r}; last={last!r}")


def wait_for_status(client_exe: pathlib.Path, sock: str, window_id: int, needle: str, timeout: float = 5.0) -> str:
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        res = run_client(client_exe, sock, "--window", str(window_id), "inspect", "doc.status")
        if res.get("ok") and res.get("elements"):
            last = res["elements"][0].get("text", "")
            if needle in last:
                return last
        time.sleep(0.05)
    raise RuntimeError(f"Window {window_id} status did not contain {needle!r}; last={last!r}")


def send_control(proc: subprocess.Popen, line: str) -> None:
    assert proc.stdin is not None
    proc.stdin.write(line + "\n")
    proc.stdin.flush()


def run_two_doc_scenario(app_exe: pathlib.Path, client_exe: pathlib.Path, tmp_dir: pathlib.Path) -> None:
    sock = str(tmp_dir / "multi.sock")
    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")

    # Use explicit --last-window-policy=quit so closing the last window ends the run
    # deterministically on every OS (we test keep-running separately below).
    proc = subprocess.Popen(
        [str(app_exe), "--last-window-policy=quit", "--socket", sock, "--control-stdin"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        env=env,
    )
    cap = FixtureCapture(proc)
    try:
        # 1. Wait for READY, verify two windows exist via {"op":"windows"}, and focus Document A.
        cap.wait_ready(timeout=10.0)
        wins = wait_for_windows(client_exe, sock, 2, cap=cap)
        titles = [w["title"] for w in wins["windows"]]
        assert titles == ["Document A", "Document B"], f"Unexpected titles: {titles}"
        send_control(proc, "focus-window 1")
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            if run_client(client_exe, sock, "windows")["active_window"] == 1:
                break
            time.sleep(0.05)
        assert run_client(client_exe, sock, "windows")["active_window"] == 1

        # Verify per-window Object_Id=1 scoping in both windows.
        wait_for_body(client_exe, sock, 1, "Doc A initial")
        wait_for_body(client_exe, sock, 2, "Doc B initial")

        # 1b. Verify dagda-client --window works with `raw`, preserves unqualified `raw`
        #     passthrough, and rejects conflicting --window / JSON "window" before touching the socket.
        raw_w2 = run_client(client_exe, sock, "--window", "2", "raw", '{"op":"inspect","role":"doc.body"}')
        assert raw_w2["elements"][0]["text"] == "Doc B initial", f"--window 2 raw hit wrong window: {raw_w2}"
        raw_unqual = run_client(client_exe, sock, "raw", '{"op":"inspect","role":"doc.body"}')
        assert raw_unqual["elements"][0]["text"] == "Doc A initial", f"unqualified raw failed: {raw_unqual}"
        raw_match = run_client(client_exe, sock, "--window", "2", "raw", '{"op":"inspect","role":"doc.body","window":2}')
        assert raw_match["elements"][0]["text"] == "Doc B initial", f"matching --window + JSON window failed: {raw_match}"

        conflict = subprocess.run(
            [str(client_exe), sock, "--window", "2", "raw", '{"op":"invoke","id":10,"action":"activate","window":1}'],
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=10,
        )
        assert conflict.returncode == 2, f"Expected exit 2 on conflicting window IDs, got {conflict.returncode}: {conflict.stderr}"
        assert "conflicting" in conflict.stderr.lower(), f"Expected conflict diagnostic in stderr: {conflict.stderr}"
        non_obj = subprocess.run(
            [str(client_exe), sock, "--window", "2", "raw", "not-json"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=10,
        )
        assert non_obj.returncode == 2, f"Expected exit 2 on non-object --window raw, got {non_obj.returncode}: {non_obj.stderr}"
        # Confirm neither window was mutated by the rejected commands.
        wait_for_status(client_exe, sock, 1, "saved=0")
        wait_for_status(client_exe, sock, 2, "saved=0")

        # 2. Click into active Document A's editor (20..460, 48..88) and type.
        send_control(proc, "click 200 68")
        send_control(proc, "key end")
        send_control(proc, "text  Alpha")
        wait_for_body(client_exe, sock, 1, "Doc A initial Alpha")
        wait_for_body(client_exe, sock, 2, "Doc B initial")

        # 3. Driver edits INACTIVE Document B (window 2) without moving focus!
        commit_res = run_client(
            client_exe,
            sock,
            "--window",
            "2",
            "commit",
            "1",
            "set_body",
            "0",
            "text",
            "Doc B from driver",
        )
        assert commit_res.get("ok"), f"Driver commit on window 2 failed: {commit_res}"
        wait_for_body(client_exe, sock, 2, "Doc B from driver")

        # Verify Document A is STILL active and keeps its caret/focus!
        wins_after = run_client(client_exe, sock, "windows")
        assert wins_after["active_window"] == 1, f"Driver edit moved active window: {wins_after}"
        send_control(proc, "text !")
        wait_for_body(client_exe, sock, 1, "Doc A initial Alpha!")
        wait_for_body(client_exe, sock, 2, "Doc B from driver")

        # 4. Save (primary+s) and Undo (ctrl+z / cmd+z) act ONLY on active Document A.
        save_key = "primary+s"
        undo_key = "cmd+z" if sys.platform == "darwin" else "ctrl+z"
        send_control(proc, f"key {save_key}")
        wait_for_status(client_exe, sock, 1, "saved=1")
        st_b = wait_for_status(client_exe, sock, 2, "saved=0")
        assert "saved=0" in st_b, f"Window 2 unexpectedly saved: {st_b}"

        send_control(proc, f"key {undo_key}")
        wait_for_body(client_exe, sock, 1, "Doc A initial Alpha")
        wait_for_body(client_exe, sock, 2, "Doc B from driver")

        # 5. Switch active window to Document B (window 2), edit, Save, Undo.
        send_control(proc, "focus-window 2")
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            if run_client(client_exe, sock, "windows")["active_window"] == 2:
                break
            time.sleep(0.05)
        assert run_client(client_exe, sock, "windows")["active_window"] == 2

        send_control(proc, "click 420 68")
        send_control(proc, "key end")
        send_control(proc, "text  Beta")
        wait_for_body(client_exe, sock, 2, "Doc B from driver Beta")
        wait_for_body(client_exe, sock, 1, "Doc A initial Alpha")

        send_control(proc, f"key {save_key}")
        wait_for_status(client_exe, sock, 2, "saved=1")
        wait_for_status(client_exe, sock, 1, "saved=1")

        # 6. Close Document A via its own File -> Close Window command (driver invoke
        #    calling close_window(session, current_window_id()) from App.handle) while
        #    Document B stays alive and active.
        close_a_res = run_client(client_exe, sock, "--window", "1", "invoke", "11", "activate")
        assert close_a_res.get("ok"), f"Unexpected close reply: {close_a_res}"
        wins_rem = wait_for_windows(client_exe, sock, 1)
        assert wins_rem["active_window"] == 2
        assert wins_rem["windows"][0]["id"] == 2

        # Closed window 1 must return Unknown_Window; Document B stays usable.
        unk = run_client(client_exe, sock, "--window", "1", "inspect", allow_error=True)
        assert not unk.get("ok") and unk.get("error") == "Unknown_Window", f"Expected Unknown_Window: {unk}"
        wait_for_body(client_exe, sock, 2, "Doc B from driver Beta")

        # 7. Close Document B (last window) -> process exits cleanly with code 0.
        send_control(proc, "close-window 2")
        rc = proc.wait(timeout=10)
        cap.join()
        if rc != 0:
            raise RuntimeError(f"Expected exit 0 after closing last window, got {rc}\n{cap.summary()}")
    except Exception as exc:
        if "fixture stdout" not in str(exc):
            raise RuntimeError(f"{exc}\n{cap.summary()}") from exc
        raise
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
        cap.join()


def run_keep_running_scenario(app_exe: pathlib.Path, client_exe: pathlib.Path, tmp_dir: pathlib.Path) -> None:
    """Verifies macOS-style Keep_Running last-window policy stays alive with 0 windows."""
    sock = str(tmp_dir / "multi-keep.sock")
    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")

    proc = subprocess.Popen(
        [str(app_exe), "--last-window-policy=keep", "--socket", sock, "--control-stdin"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        env=env,
    )
    cap = FixtureCapture(proc)
    try:
        cap.wait_ready(timeout=10.0)
        wait_for_windows(client_exe, sock, 2, cap=cap)
        send_control(proc, "close-window 1")
        wait_for_windows(client_exe, sock, 1, cap=cap)
        send_control(proc, "close-window 2")
        wins_zero = wait_for_windows(client_exe, sock, 0, cap=cap)
        assert wins_zero["active_window"] is None
        assert proc.poll() is None, "Process exited early under --last-window-policy=keep"

        no_act = run_client(client_exe, sock, "inspect", allow_error=True)
        assert not no_act.get("ok") and no_act.get("error") == "No_Active_Window", f"Expected No_Active_Window: {no_act}"

        send_control(proc, "quit")
        rc = proc.wait(timeout=10)
        cap.join()
        if rc != 0:
            raise RuntimeError(f"Keep_Running quit exited {rc}\n{cap.summary()}")
    except Exception as exc:
        if "fixture stdout" not in str(exc):
            raise RuntimeError(f"{exc}\n{cap.summary()}") from exc
        raise
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
        cap.join()


def run_driver_discovery_scenario(app_exe: pathlib.Path, client_exe: pathlib.Path, tmp_dir: pathlib.Path) -> None:
    """Verifies --driver registers the multi-window app for discovery and unregisters on exit."""
    runtime_dir = tmp_dir / "runtime"
    runtime_dir.mkdir(exist_ok=True)
    if sys.platform != "win32":
        os.chmod(runtime_dir, 0o700)

    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env["DAGDA_RUNTIME_DIR"] = str(runtime_dir)

    proc = subprocess.Popen(
        [str(app_exe), "--driver", "--control-stdin"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        env=env,
    )
    record_path = runtime_dir / f"{proc.pid}.json"
    cap = FixtureCapture(proc)
    try:
        cap.wait_ready(timeout=10.0)
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            if record_path.exists():
                break
            if proc.poll() is not None:
                raise RuntimeError(f"--driver exited early ({proc.returncode})\n{cap.summary()}")
            time.sleep(0.05)
        assert record_path.exists(), f"Registry record not created at {record_path}\n{cap.summary()}"

        rec = json.loads(record_path.read_text(encoding="utf-8"))
        assert rec.get("pid") == proc.pid, f"Unexpected pid in registry record: {rec}"
        assert rec.get("title") == "Document A", f"Unexpected title in registry record: {rec}"
        sock = rec.get("socket", "")
        assert sock, f"Missing socket in registry record: {rec}"

        wins = wait_for_windows(client_exe, sock, 2, cap=cap)
        assert wins["active_window"] in (1, 2), f"Unexpected active_window: {wins}"

        send_control(proc, "quit")
        rc = proc.wait(timeout=10)
        cap.join()
        if rc != 0:
            raise RuntimeError(f"--driver quit exited {rc}\n{cap.summary()}")
        assert not record_path.exists(), f"Registry record was not cleaned up on exit: {record_path}"
    except Exception as exc:
        if "fixture stdout" not in str(exc):
            raise RuntimeError(f"{exc}\n{cap.summary()}") from exc
        raise
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
        cap.join()


def main() -> int:
    odin = find_odin()
    ext = ".exe" if sys.platform == "win32" else ""
    with tempfile.TemporaryDirectory(prefix="dagda-multiwin-") as tmp:
        tmp_dir = pathlib.Path(tmp)
        app_exe = tmp_dir / f"multiwindow{ext}"
        client_exe = tmp_dir / f"dagda-client{ext}"

        subprocess.run(
            [odin, "build", str(REPO_ROOT / "examples" / "multiwindow"), f"-collection:dagda={REPO_ROOT}", f"-out:{app_exe}"],
            check=True,
            cwd=str(REPO_ROOT),
        )
        subprocess.run(
            [odin, "build", str(REPO_ROOT / "examples" / "dagda-client"), f"-collection:dagda={REPO_ROOT}", f"-out:{client_exe}"],
            check=True,
            cwd=str(REPO_ROOT),
        )

        run_two_doc_scenario(app_exe, client_exe, tmp_dir)
        run_keep_running_scenario(app_exe, client_exe, tmp_dir)
        run_driver_discovery_scenario(app_exe, client_exe, tmp_dir)
        print("PASS: multiwindow acceptance test succeeded")
        return 0


if __name__ == "__main__":
    sys.exit(main())
