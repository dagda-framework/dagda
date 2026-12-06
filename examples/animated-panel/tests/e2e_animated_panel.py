#!/usr/bin/env python3
"""End-to-end acceptance test for GH #161 (examples/animated-panel).

Verifies on both SDL_VIDEODRIVER=dummy and SDL_VIDEODRIVER=offscreen (dummy on
macOS/Windows):
  1. Two headless `--open --virtual-time 120 --snap ...` runs write
     byte-identical PNGs.
  2. Headless captures at virtual times 0ms, 120ms, and 600ms are all distinct
     (proving mid-transition geometry/opacity/colour state).
  3. With `--reduced-motion`, headless capture at 0ms equals the settled 600ms
     capture byte-for-byte.
  4. Live `--socket --control-stdin` window: invoking panel.toggle opens the
     panel, `advance 120` captures a mid-transition PNG distinct from `advance 600`
     (settled open), toggling closes it, and `reduced-motion on` snaps immediately
     without advancing.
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


def client(client_bin: Path, sock: str, *args: str) -> dict:
    p = subprocess.run([str(client_bin), sock, *args], capture_output=True, text=True, encoding="utf-8", timeout=10.0)
    assert p.returncode == 0, (args, p.stdout, p.stderr)
    return json.loads(p.stdout.strip())


def run_headless(app_bin: Path, td: Path, name: str, extra_args: list[str], env: dict) -> bytes:
    out = td / f"{name}.png"
    p = subprocess.run([str(app_bin), *extra_args, "--snap", str(out)], env=env, capture_output=True, timeout=30.0)
    assert p.returncode == 0, (name, p.stderr.decode(errors="replace"))
    data = out.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", name
    return data


def run_live(app_bin: Path, client_bin: Path, video_driver: str) -> None:
    with tempfile.TemporaryDirectory(prefix=f"dagda-anim-{video_driver}-") as td:
        td_path = Path(td)
        sock = str(td_path / "anim.sock")
        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = video_driver
        env["SDL_AUDIODRIVER"] = "dummy"
        env["SDL_RENDER_DRIVER"] = "software"
        env["NO_AT_BRIDGE"] = "1"
        env.pop("DAGDA_REDUCED_MOTION", None)

        proc = subprocess.Popen(
            [str(app_bin), "--socket", sock, "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        q = start_reader(proc.stdout)
        try:
            read_until(proc, q, lambda l: l == "READY")

            def send(cmd: str, expect: str = "CONTROL_OK") -> None:
                proc.stdin.write((cmd + "\n").encode("utf-8"))
                proc.stdin.flush()
                read_until(proc, q, lambda l: l.startswith(expect))

            def cap(name: str) -> bytes:
                out = td_path / f"{name}.png"
                r = client(client_bin, sock, "capture", "--out", str(out))
                assert r.get("ok") is True, r
                return out.read_bytes()

            closed_png = cap("01-closed")
            assert client(client_bin, sock, "invoke", "1", "activate").get("ok") is True
            send("advance 120", "CONTROL_OK advance")
            mid_open_png = cap("02-mid-open")
            send("advance 1500", "CONTROL_OK advance")
            settled_open_png = cap("03-settled-open")
            assert closed_png != mid_open_png != settled_open_png and closed_png != settled_open_png

            # Close with reduced motion enabled -> snaps immediately without advance.
            send("reduced-motion on", "CONTROL_OK reduced-motion on")
            assert client(client_bin, sock, "invoke", "1", "activate").get("ok") is True
            snapped_closed_png = cap("04-snapped-closed")
            assert snapped_closed_png != settled_open_png

            send("quit", "CONTROL_OK quit")
            assert proc.wait(timeout=5.0) == 0
            print(f"PASS live [{video_driver}] closed/mid/settled distinct + reduced-motion snap")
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
    with tempfile.TemporaryDirectory(prefix="dagda-anim-bin-") as td:
        td_path = Path(td)
        app_bin = td_path / f"animated-panel{EXE}"
        client_bin = td_path / f"dagda-client{EXE}"
        for pkg, out in (("examples/animated-panel", app_bin), ("examples/dagda-client", client_bin)):
            subprocess.check_call([*odin_cmd(), "build", pkg, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT)

        # 1. Headless virtual-clock determinism & reduced motion.
        henv = {k: v for k, v in os.environ.items() if k not in ("SDL_VIDEODRIVER", "SDL_RENDER_DRIVER", "DAGDA_REDUCED_MOTION")}
        henv["SDL_AUDIODRIVER"] = "dummy"
        t0 = run_headless(app_bin, td_path, "t0", ["--open", "--virtual-time", "0"], henv)
        t120_a = run_headless(app_bin, td_path, "t120-a", ["--open", "--virtual-time", "120"], henv)
        t120_b = run_headless(app_bin, td_path, "t120-b", ["--open", "--virtual-time", "120"], henv)
        t1500 = run_headless(app_bin, td_path, "t1500", ["--open", "--virtual-time", "1500"], henv)
        rm_t0 = run_headless(app_bin, td_path, "rm-t0", ["--open", "--reduced-motion", "--virtual-time", "0"], henv)
        rm_t1500 = run_headless(app_bin, td_path, "rm-t1500", ["--open", "--reduced-motion", "--virtual-time", "1500"], henv)
        rm_env = run_headless(app_bin, td_path, "rm-env", ["--open", "--virtual-time", "0"], dict(henv, DAGDA_REDUCED_MOTION="1"))

        assert t120_a == t120_b, "headless captures at identical virtual time must be byte-identical"
        assert t0 != t120_a and t120_a != t1500 and t0 != t1500, "t=0, t=120, and t=1500 must be distinct"
        assert rm_t0 == rm_t1500, "reduced-motion t=0 capture must match reduced-motion t=1500 byte-for-byte (no animation)"
        assert rm_env == rm_t0, "DAGDA_REDUCED_MOTION=1 must match --reduced-motion byte-for-byte"
        print("PASS headless virtual-clock determinism (t=120 byte-identical, t=0/120/1500 distinct, reduced-motion t=0==t=1500)")

        # 2. Live window tests on headless backends.
        for drv in backends:
            run_live(app_bin, client_bin, drv)
    return 0


if __name__ == "__main__":
    sys.exit(main())
