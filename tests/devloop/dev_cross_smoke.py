#!/usr/bin/env python3
"""Portable cross-desktop (Windows / macOS / Linux) smoke test for `dagda new` + `dagda dev` (#152).

Exercises the generated-app dev restart loop without any POSIX-only primitives
(no symlinks, no shell wrappers, no Python AF_UNIX, no POSIX-only signals):
  1. `new` scaffolds a fresh project in a clean temp directory outside the repo.
  2. `dev` builds and starts the generated app with `--control-stdin --socket`.
  3. Drives user state: moves/resizes the window, clicks the name field, types
     "Ada" and presses Enter -> verifies "Hello, Ada!".
  4. Edits `GREETING` in `src/main.odin` -> `dev` rebuilds and restarts.
  5. Verifies updated label ("Howdy, Ada!"), restored user name ("Ada"), and
     restored window & element bounds via `dagda-client`.
  6. Cleanly terminates and reaps all owned processes on Windows, macOS, and Linux.

Usage:
  # Auto-build tools/dagda and dagda-client from a Dagda repo checkout:
  python3 dev_cross_smoke.py --repo /path/to/dagda

  # Or pass prebuilt CLI and dagda-client binaries directly:
  python3 dev_cross_smoke.py --repo /path/to/dagda --cli path/to/dagda --client path/to/dagda-client
"""

import argparse
import json
import os
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path


def fail(msg: str) -> None:
    print(f"FAIL: {msg}", flush=True)
    raise SystemExit(1)


def odin_cmd(repo: Path) -> list[str]:
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        lock_path = repo / "dagda.lock"
        if lock_path.is_file():
            lock = json.loads(lock_path.read_text(encoding="utf-8"))
            ver = lock["platforms"]["windows-amd64"]["version"]
            cand = repo / ".tools" / f"odin-{ver}" / "odin.exe"
            if cand.is_file():
                return [str(cand)]
        return ["odin"]
    return [str(repo / "scripts" / "odin.sh")]


def stop_process_tree(proc: subprocess.Popen) -> None:
    if proc is None:
        return
    if proc.poll() is not None:
        proc.wait(timeout=3)
        return

    # 1. Try graceful termination first.
    try:
        if os.name == "nt":
            try:
                proc.send_signal(signal.CTRL_BREAK_EVENT)
            except Exception:
                proc.terminate()
        else:
            try:
                os.killpg(proc.pid, signal.SIGINT)
            except Exception:
                proc.terminate()
        proc.wait(timeout=8)
        return
    except subprocess.TimeoutExpired:
        pass

    # 2. Force-kill entire process tree if graceful shutdown timed out.
    if os.name == "nt":
        subprocess.run(
            ["taskkill", "/T", "/F", "/PID", str(proc.pid)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=10,
        )
    else:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except Exception:
            proc.kill()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        pass


class DevRunner:
    def __init__(self, cli: Path, project: Path, sock: Path):
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env.setdefault("NO_AT_BRIDGE", "1")
        kwargs = {}
        if os.name == "nt":
            kwargs["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP
        else:
            kwargs["start_new_session"] = True
        self.proc = subprocess.Popen(
            [str(cli), "dev", str(project), "--poll", "100", "--", "--control-stdin", "--socket", str(sock)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
            env=env,
            **kwargs,
        )
        self.lines: queue.Queue = queue.Queue()
        self.log: list[str] = []
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self) -> None:
        assert self.proc.stdout is not None
        try:
            for raw in self.proc.stdout:
                line = raw.rstrip("\r\n")
                self.log.append(line)
                print(f"  | {line}", flush=True)
                self.lines.put(line)
        finally:
            self.lines.put(None)

    def expect(self, pred, what: str, timeout: float = 120.0) -> str:
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                tail = "\n".join(self.log[-20:])
                fail(f"timed out after {timeout:.0f}s waiting for {what}\n--- log tail ---\n{tail}")
            try:
                line = self.lines.get(timeout=min(0.25, rem))
            except queue.Empty:
                continue
            if line is None:
                tail = "\n".join(self.log[-20:])
                fail(f"dev exited (rc={self.proc.poll()}) while waiting for {what}\n--- log tail ---\n{tail}")
            if pred(line):
                return line

    def send(self, cmd: str, ok_prefix: str, timeout: float = 30.0) -> str:
        assert self.proc.stdin is not None
        self.proc.stdin.write(cmd + "\n")
        self.proc.stdin.flush()
        reply = self.expect(
            lambda l: l.startswith("CONTROL_OK " + ok_prefix) or l.startswith("CONTROL_ERR"),
            f"reply to {cmd!r}",
            timeout=timeout,
        )
        if reply.startswith("CONTROL_ERR"):
            fail(f"control command {cmd!r} failed: {reply}")
        return reply

    def close(self) -> None:
        stop_process_tree(self.proc)


def driver_inspect(client_bin: Path, sock: Path, role: str) -> dict:
    proc = subprocess.run(
        [str(client_bin), str(sock), "inspect", role],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=15,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"dagda-client inspect {role} failed ({proc.returncode}): {proc.stderr or proc.stdout}")
    lines = [l for l in proc.stdout.strip().splitlines() if l.strip()]
    data = json.loads(lines[-1])
    els = data.get("elements") or []
    if len(els) != 1:
        raise RuntimeError(f"expected 1 element for role {role!r}, got: {data}")
    return els[0]


def wait_text(client_bin: Path, sock: Path, role: str, want: str, timeout: float = 30.0) -> dict:
    deadline = time.monotonic() + timeout
    last_err = ""
    last_text = None
    while time.monotonic() < deadline:
        if sock.exists():
            try:
                el = driver_inspect(client_bin, sock, role)
                last_text = el.get("text")
                if last_text == want:
                    return el
            except Exception as e:
                last_err = str(e)
        time.sleep(0.1)
    fail(f"{role} never showed {want!r} (last_text={last_text!r}, last_err={last_err!r})")


def window_info(dev: DevRunner) -> dict[str, str]:
    line = dev.send("window-info", "window-info")
    return dict(p.split("=", 1) for p in line.split()[2:] if "=" in p)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--repo", default=".", help="Path to Dagda repository root containing #152")
    ap.add_argument("--cli", default="", help="Optional prebuilt dagda binary")
    ap.add_argument("--client", default="", help="Optional prebuilt dagda-client binary")
    args = ap.parse_args()

    repo = Path(args.repo).resolve()
    exe_ext = ".exe" if os.name == "nt" else ""

    with tempfile.TemporaryDirectory(prefix="dagda-dev-xsmoke-") as td:
        work = Path(td)
        bin_dir = work / "bin"
        bin_dir.mkdir()

        if args.cli:
            cli_bin = Path(args.cli).resolve()
        else:
            cli_pkg = repo / "tools" / "dagda"
            cli_bin = bin_dir / f"dagda{exe_ext}"
            print(f"== building CLI from {cli_pkg}", flush=True)
            subprocess.run(
                odin_cmd(repo) + ["build", str(cli_pkg), f"-collection:dagda={repo}", f"-out:{cli_bin}"],
                check=True,
                cwd=repo,
            )

        if args.client:
            client_bin = Path(args.client).resolve()
        else:
            client_bin = bin_dir / f"dagda-client{exe_ext}"
            print(f"== building dagda-client from {repo / 'examples' / 'dagda-client'}", flush=True)
            subprocess.run(
                odin_cmd(repo) + ["build", str(repo / "examples" / "dagda-client"), f"-collection:dagda={repo}", f"-out:{client_bin}"],
                check=True,
                cwd=repo,
            )

        project = work / "cross-demo"
        sock = work / "app.sock"

        # 1. `dagda new` in a clean directory outside the repo.
        print(f"== new {project}", flush=True)
        r_new = subprocess.run(
            [str(cli_bin), "new", str(project), "--dagda", str(repo)],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=30,
        )
        print(r_new.stdout + r_new.stderr, flush=True)
        if r_new.returncode != 0:
            fail(f"new failed with exit {r_new.returncode}")
        for rel in ("dagda.json", "src/main.odin", "src/app_test.odin", ".github/workflows/ci.yml", "README.md"):
            if not (project / rel).is_file():
                fail(f"new did not create {rel}")

        # 2. `dagda dev` builds and starts the generated app.
        print("== dev: initial build and start", flush=True)
        dev = DevRunner(cli_bin, project, sock)
        try:
            dev.expect(lambda l: "dagda dev: built in" in l and "started" in l, "initial build/start", timeout=300)
            dev.expect(lambda l: l == f"Listening {sock}", "app socket", timeout=30)
            wait_text(client_bin, sock, "cross_demo.greeting", "Hello, world!")

            # 3. Mutate user state: move/resize window, enter name "Ada".
            print("== set window bounds and user state (Ada)", flush=True)
            dev.send("move-window 140 90", "move-window")
            dev.send("resize 700x420", "resize")
            before_win = window_info(dev)
            field_before = driver_inspect(client_bin, sock, "cross_demo.name")
            fb = field_before["bounds"]
            assert fb["width"] > 0 and fb["height"] > 0, field_before
            dev.send(f"click {fb['x'] + fb['width'] / 2} {fb['y'] + fb['height'] / 2}", "click")
            dev.send("text Ada", "text")
            dev.send("key enter", "key")
            wait_text(client_bin, sock, "cross_demo.greeting", "Hello, Ada!")

            # 4. Edit GREETING in src/main.odin to trigger automatic rebuild + restart.
            print("== edit GREETING -> Howdy and wait for restart", flush=True)
            main_odin = project / "src" / "main.odin"
            src = main_odin.read_text(encoding="utf-8")
            if 'GREETING :: "Hello"' not in src:
                fail(f'expected GREETING :: "Hello" in {main_odin}')
            t0 = time.monotonic()
            main_odin.write_text(src.replace('GREETING :: "Hello"', 'GREETING :: "Howdy"', 1), encoding="utf-8", newline="\n")

            dev.expect(lambda l: "restarted in" in l, "dev restart", timeout=180)
            dev.expect(lambda l: l == f"Listening {sock}", "app socket after restart", timeout=30)

            # 5. Verify updated label content, restored user state, and restored bounds.
            greeting_after = wait_text(client_bin, sock, "cross_demo.greeting", "Howdy, Ada!")
            took = time.monotonic() - t0
            after_win = window_info(dev)
            field_after = driver_inspect(client_bin, sock, "cross_demo.name")

            if after_win.get("win") != before_win.get("win"):
                fail(f"window size changed across restart: {before_win.get('win')} -> {after_win.get('win')}")
            if before_win.get("pos") and after_win.get("pos") != before_win.get("pos"):
                fail(f"window position changed across restart: {before_win.get('pos')} -> {after_win.get('pos')}")
            if field_after["bounds"] != field_before["bounds"]:
                fail(f"field bounds changed across restart: {field_before['bounds']} -> {field_after['bounds']}")
            if greeting_after["bounds"]["width"] <= 0 or greeting_after["bounds"]["height"] <= 0:
                fail(f"invalid greeting bounds after restart: {greeting_after['bounds']}")

            print(
                f"PASS: cross-desktop dev restart smoke "
                f"(platform={sys.platform}, restart={took:.2f}s, "
                f"win={after_win.get('win')}, pos={after_win.get('pos')}, "
                f"greeting={greeting_after['text']!r})",
                flush=True,
            )
        finally:
            dev.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
