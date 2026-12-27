#!/usr/bin/env python3
"""An idle app answers its driver socket at once (#487).

The host loop used to poll the driver sockets every 16 ms, so each request
waited for the next poll. Now a thread waits on the sockets and wakes the
loop. This starts the counter with DAGDA_IDLE_WAIT_MS=10000 and the
multiwindow example (whose idle wait is 1 s), lets each go idle, and
requires every reply within 250 ms: on a connection held open across idle
waits, on a connection opened while idle, and for a read straight after
an invoke. Without the wake a reply takes up to the whole idle wait. It
also sends 20 requests at random gaps and requires a median under 6 ms,
which a loop that polls the sockets every 16 ms (the Windows fallback,
or a waker that failed to start) does not meet.

    python3 dagda/sdlhost/tests/driver_wake_test.py

POSIX-only: Windows still polls the sockets. ODIN points at the pinned
compiler wrapper.
"""
import json
import os
import random
import socket
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
LIMIT_S = 0.25
MEDIAN_LIMIT_S = 0.006


class Conn:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(15)
        self.sock.connect(path)
        self.file = self.sock.makefile("rb")

    def call(self, request):
        t0 = time.monotonic()
        self.sock.sendall((json.dumps(request) + "\n").encode())
        line = self.file.readline()
        took = time.monotonic() - t0
        if not line:
            raise AssertionError(f"{request}: connection closed")
        reply = json.loads(line)
        if not reply.get("ok"):
            raise AssertionError(f"{request}: {reply}")
        return reply, took

    def close(self):
        self.sock.close()


def check(name, request, took):
    print(f"[driver-wake] {name}: {request['op']} answered in {took * 1000:.1f} ms")
    if took > LIMIT_S:
        raise AssertionError(f"{name}: {request} took {took:.2f} s, want under {LIMIT_S} s;"
                             " the request did not wake the idle loop")


def run_app(name, binary, read, press=None, extra_env=None):
    with tempfile.TemporaryDirectory(prefix="dagda-wake-") as tmp:
        path = os.path.join(tmp, "app.sock")
        env = dict(os.environ, SDL_VIDEODRIVER="dummy", DAGDA_CARET_BLINK="0", **(extra_env or {}))
        proc = subprocess.Popen([binary, "--socket", path], env=env,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.monotonic() + 30
            while not os.path.exists(path):
                if proc.poll() is not None:
                    raise AssertionError(f"{name}: exited with {proc.returncode} before its socket appeared")
                if time.monotonic() > deadline:
                    raise AssertionError(f"{name}: no socket within 30 s")
                time.sleep(0.05)
            held = Conn(path)
            held.call(read)
            for i in range(6):
                time.sleep(1.3 if i == 0 else 0.4)  # into an idle wait
                _, took = held.call(read)
                check(f"{name} held connection #{i + 1}", read, took)
            times = []
            for _ in range(20):
                time.sleep(random.uniform(0.05, 0.15))
                times.append(held.call(read)[1])
            median = statistics.median(times)
            print(f"[driver-wake] {name}: median of 20 {read['op']} replies {median * 1000:.1f} ms")
            if median > MEDIAN_LIMIT_S:
                raise AssertionError(f"{name}: median reply {median * 1000:.1f} ms, want under"
                                     f" {MEDIAN_LIMIT_S * 1000:.0f} ms; the loop is polling the sockets")
            time.sleep(1.3)
            fresh = Conn(path)
            _, took = fresh.call(read)
            check(f"{name} new connection", read, took)
            fresh.close()
            if press:
                before, _ = held.call(read)
                time.sleep(1.3)
                _, took = held.call(press)
                check(f"{name} invoke", press, took)
                after, took = held.call(read)
                check(f"{name} read after invoke", read, took)
                if after == before:
                    raise AssertionError(f"{name}: {read} unchanged after {press}")
            held.close()
            proc.terminate()
            code = proc.wait(timeout=10)
            if code != 0:
                raise AssertionError(f"{name}: exit code {code}, want 0")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


def build(tmp, example):
    binary = os.path.join(tmp, example)
    subprocess.run(
        [ODIN, "build", str(ROOT / "examples" / example), f"-collection:dagda={ROOT}", f"-out:{binary}"],
        cwd=ROOT, check=True,
    )
    return binary


def main():
    if os.name == "nt":
        print("[driver-wake] skipped: Windows still polls the driver sockets")
        return 0
    with tempfile.TemporaryDirectory(prefix="dagda-wake-build-") as tmp:
        run_app("counter", build(tmp, "counter"),
                {"op": "inspect", "role": "counter.value"},
                {"op": "invoke", "id": 2, "action": "activate"},
                {"DAGDA_IDLE_WAIT_MS": "10000"})
        run_app("multiwindow", build(tmp, "multiwindow"), {"op": "windows"})
    print("[driver-wake] PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
