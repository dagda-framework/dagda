#!/usr/bin/env python3
"""End-to-end acceptance test for issue #242 (sdlhost host CLI flag filtering).

Exercises examples/app-args on Linux (dummy + offscreen), macOS (dummy), and
Windows (dummy):
  1. Runs real `dagda verify` on examples/app-args, proving host-injected
     `--size` and `--final-frame` flags are stripped cleanly.
  2. Runs examples/app-args with a positional deck path (`deck.vdeck`)
     interleaved before and after verify-style `--size` / `--final-frame`
     flags and app-owned `--label`, confirming `tree.json` reports `deck.vdeck`
     (never the `--final-frame` directory).
  3. Runs examples/app-args with `-- --final-frame` and confirms `--` forwards
     `--final-frame` verbatim as the positional deck path.
  4. Runs examples/app-args with a real separate `dagda-client` over `--socket`
     interleaved with `deck.vdeck` and `--label`, confirming `inspect` sees
     both app arguments.
  5. Confirms a trailing value-taking host flag (`--final-frame` with no value)
     exits non-zero (code 2).
"""

import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 15.0


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


def build_bin(pkg, out_path):
    cmd = [*odin_command(), "build", pkg, "-collection:dagda=.", f"-out:{out_path}"]
    p = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, encoding="utf-8", timeout=120)
    assert p.returncode == 0, f"build {pkg} failed:\n{p.stdout}\n{p.stderr}"


def element_text(tree, role):
    for el in tree.get("elements", []):
        if el.get("role") == role:
            return el.get("text")
    raise AssertionError(f"role {role!r} not found in elements: {tree.get('elements')}")


def run_final_frame(app_bin, args, final_dir, env):
    p = subprocess.run(
        [str(app_bin), *args],
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=TIMEOUT,
    )
    assert p.returncode == 0, f"app exited {p.returncode} for {args}:\nstdout={p.stdout}\nstderr={p.stderr}"
    tree_path = final_dir / "tree.json"
    audit_path = final_dir / "audit.json"
    frame_path = final_dir / "frame.png"
    for path in (tree_path, audit_path, frame_path):
        assert path.is_file() and path.stat().st_size > 0, f"missing or empty {path}"
    tree = json.loads(tree_path.read_text(encoding="utf-8"))
    audit = json.loads(audit_path.read_text(encoding="utf-8"))
    assert "elements" in tree and "elements" in audit
    return tree


class LiveApp:
    def __init__(self, app_bin, client_bin, sock_path, extra_args, tmp, env):
        self.client = client_bin
        self.sock = sock_path
        self.err = open(tmp / "live-stderr.txt", "wb")
        self.proc = subprocess.Popen(
            [str(app_bin), *extra_args],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.send("window-info")

    def _pump(self):
        fd = self.proc.stdout.fileno()
        while True:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                chunk = b""
            with self.cond:
                if not chunk:
                    self.eof = True
                    self.cond.notify_all()
                    return
                self.buf.extend(chunk)
                while (nl := self.buf.find(b"\n")) >= 0:
                    self.lines.append(bytes(self.buf[:nl]).decode("utf-8").rstrip("\r"))
                    del self.buf[: nl + 1]
                self.cond.notify_all()

    def wait(self, pred, start=0):
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise TimeoutError(f"timed out; lines={self.lines[-5:]}")
                if self.eof:
                    raise EOFError(f"app exited; lines={self.lines[-5:]}")
                self.cond.wait(rem)

    def send(self, cmd):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)

    def inspect(self):
        p = subprocess.run(
            [str(self.client), str(self.sock), "inspect"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=TIMEOUT,
        )
        assert p.returncode == 0, (p.stdout, p.stderr)
        resp = json.loads(p.stdout)
        assert resp.get("ok") is True, resp
        return resp

    def close(self):
        try:
            if self.proc.poll() is None:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=TIMEOUT)
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
                self.proc.wait(timeout=TIMEOUT)
            self.err.close()


def main():
    backend = os.environ.get("SDL_VIDEODRIVER", "dummy")
    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", backend)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    if backend == "offscreen":
        env.setdefault("SDL_RENDER_DRIVER", "software")

    with tempfile.TemporaryDirectory(prefix="dagda-app-args-") as td:
        tmp = Path(td)
        app_bin = tmp / f"app-args{EXE}"
        client_bin = tmp / f"dagda-client{EXE}"
        dagda_bin = tmp / f"dagda{EXE}"

        build_bin("examples/app-args", app_bin)
        build_bin("examples/dagda-client", client_bin)
        build_bin("tools/dagda", dagda_bin)

        # 1. Real `dagda verify` run on examples/app-args.
        verify_out = tmp / "verify-out"
        vp = subprocess.run(
            [
                str(dagda_bin), "verify", "examples/app-args",
                "--dagda", str(ROOT),
                "--out", str(verify_out),
                "--widths", "app",
                "--schemes", "light",
                "--text-scales", "1",
                "--no-source-locations",
                "--json",
            ],
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=120,
        )
        assert vp.returncode == 0, f"dagda verify failed ({vp.returncode}):\n{vp.stdout}\n{vp.stderr}"
        vresp = json.loads(vp.stdout)
        assert vresp.get("ok") is True, vresp

        # 2a. Verify-style flags BEFORE positional deck path and app flag.
        dir_a = tmp / "final-a"
        tree_a = run_final_frame(
            app_bin,
            ["--size", "480x240", "--final-frame", str(dir_a), "deck.vdeck", "--label", "Q4 Review"],
            dir_a,
            env,
        )
        assert element_text(tree_a, "app.deck") == "deck.vdeck", tree_a
        assert element_text(tree_a, "app.label") == "Q4 Review", tree_a

        # 2b. Positional deck path BEFORE verify-style flags.
        dir_b = tmp / "final-b"
        tree_b = run_final_frame(
            app_bin,
            ["deck.vdeck", "--size", "480x240", "--final-frame", str(dir_b)],
            dir_b,
            env,
        )
        assert element_text(tree_b, "app.deck") == "deck.vdeck", tree_b
        assert element_text(tree_b, "app.label") == "default", tree_b

        # 3. `--` separator forwards host-flag-shaped literal to the app.
        dir_sep = tmp / "final-sep"
        tree_sep = run_final_frame(
            app_bin,
            ["--size", "480x240", "--final-frame", str(dir_sep), "--", "--final-frame"],
            dir_sep,
            env,
        )
        assert element_text(tree_sep, "app.deck") == "--final-frame", tree_sep

        # 4. Real separate dagda-client over live socket with interleaved app args.
        sock_path = tmp / "app-args.sock"
        live = LiveApp(
            app_bin,
            client_bin,
            sock_path,
            ["deck.vdeck", "--socket", str(sock_path), "--control-stdin", "--driven-clock", "--label", "Live"],
            tmp,
            env,
        )
        try:
            resp = live.inspect()
            assert element_text(resp, "app.deck") == "deck.vdeck", resp
            assert element_text(resp, "app.label") == "Live", resp
        finally:
            live.close()

        # 5. Missing value on a host flag fails with exit code 2.
        bad = subprocess.run(
            [str(app_bin), "deck.vdeck", "--final-frame"],
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=TIMEOUT,
        )
        assert bad.returncode == 2, f"expected exit 2 for missing value, got {bad.returncode}: {bad.stderr}"

    print(f"e2e_app_args PASSED (backend={backend})")


if __name__ == "__main__":
    main()
