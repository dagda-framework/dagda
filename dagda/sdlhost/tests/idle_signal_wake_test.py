#!/usr/bin/env python3
"""An idle window exits promptly on SIGTERM and SIGINT (#487).

The host waits up to a second between passes when nothing is happening,
so a signal has to wake that wait itself. This starts the counter with
no driver socket (which would shorten the wait to 16 ms) and with
DAGDA_IDLE_WAIT_MS=10000, waits for its first present, sends the signal
and requires exit 0 within 2 s. Without the wake the exit takes up to
10 s.

    python3 dagda/sdlhost/tests/idle_signal_wake_test.py

POSIX-only. ODIN points at the pinned compiler wrapper.
"""
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
LIMIT_S = 2.0


def run_once(binary, sig):
    env = dict(os.environ, SDL_VIDEODRIVER="dummy", DAGDA_IDLE_WAIT_MS="10000", DAGDA_CARET_BLINK="0")
    proc = subprocess.Popen([binary, "--timing"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 30
        while True:
            line = proc.stderr.readline().decode(errors="replace")
            if not line:
                raise AssertionError(f"{sig.name}: app exited before its first present (code {proc.wait()})")
            if line.startswith("DAGDA_TIMING "):
                break
            if time.monotonic() > deadline:
                raise AssertionError(f"{sig.name}: no first present within 30 s")
        time.sleep(1.5)  # well into an idle wait
        t0 = time.monotonic()
        proc.send_signal(sig)
        try:
            code = proc.wait(timeout=12)
        except subprocess.TimeoutExpired:
            raise AssertionError(f"{sig.name}: app still running 12 s after the signal")
        took = time.monotonic() - t0
        print(f"[idle-signal-wake] {sig.name}: exit {code} after {took * 1000:.0f} ms")
        if code != 0:
            raise AssertionError(f"{sig.name}: exit code {code}, want 0")
        if took > LIMIT_S:
            raise AssertionError(f"{sig.name}: exit took {took:.2f} s, want under {LIMIT_S} s; the signal did not wake the idle wait")
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()


def main():
    if os.name == "nt":
        print("[idle-signal-wake] skipped: POSIX signals only")
        return 0
    with tempfile.TemporaryDirectory(prefix="dagda-idle-signal-") as tmp:
        binary = os.path.join(tmp, "counter")
        subprocess.run(
            [ODIN, "build", str(ROOT / "examples" / "counter"), f"-collection:dagda={ROOT}", f"-out:{binary}"],
            cwd=ROOT, check=True,
        )
        for sig in (signal.SIGTERM, signal.SIGINT):
            run_once(binary, sig)
    print("[idle-signal-wake] PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
