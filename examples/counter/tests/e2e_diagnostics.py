#!/usr/bin/env python3
"""End-to-end acceptance test for issue #169 (driver logs, perf, and prefer).

Exercises examples/counter through a real separate dagda-client process on
Linux (dummy + offscreen), macOS (dummy), and Windows (dummy):
  1. Focuses counter.increment via keyboard (Tab), invokes it, and verifies
     counter.value == "1" and focus is on counter.increment.
  2. Reads logs through `dagda-client logs`, confirming the app's core:log
     entry ("counter incremented to 1") and incremental cursor pagination.
  3. Reads per-phase frame timings through `dagda-client perf`, confirming
     build/layout/resolve/draw/present fields and changed-element attribution
     for counter.value (reason="text").
  4. Switches counter to light appearance (with text_scale, reduced_motion,
     high_contrast, locale) and then to dark appearance via `dagda-client
     prefer`, confirming live repaint (distinct light vs dark captures),
     host log entry, and retained count ("2") and keyboard focus.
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
TIMEOUT = 10.0


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


class CounterApp:
    def __init__(self, binary, client, tmp, env):
        self.client = client
        self.tmp = Path(tmp)
        self.sock = self.tmp / "counter.sock"
        self.err = open(self.tmp / "stderr.txt", "wb")
        self.proc = subprocess.Popen(
            [str(binary), "--socket", str(self.sock), "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        # window-info runs in the event loop after server_start binds the socket.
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
                    raise EOFError(f"counter exited; lines={self.lines[-5:]}")
                self.cond.wait(rem)

    def send(self, cmd):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        # Flush one more control turn so any SDL event queued by cmd is dispatched.
        if cmd != "window-info":
            with self.cond:
                start2 = len(self.lines)
            self.proc.stdin.write(b"window-info\n")
            self.proc.stdin.flush()
            self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start2)

    def call(self, *args):
        p = subprocess.run(
            [str(self.client), str(self.sock), *args],
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=TIMEOUT,
        )
        assert p.returncode == 0, (args, p.stdout, p.stderr)
        resp = json.loads(p.stdout)
        assert resp.get("ok") is True, (args, resp)
        return resp

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=5)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=5)
        self.err.close()


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "dummy")
    env = dict(os.environ)
    env["SDL_VIDEODRIVER"] = driver
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env["NO_AT_BRIDGE"] = "1"

    with tempfile.TemporaryDirectory(prefix="dagda-diag-") as tmp:
        tmp_path = Path(tmp)
        binary = tmp_path / f"counter{EXE}"
        client = tmp_path / f"dagda-client{EXE}"
        for pkg, out in (("examples/counter", binary), ("examples/dagda-client", client)):
            subprocess.run([*odin_command(), "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"], cwd=ROOT, check=True)

        app = CounterApp(binary, client, tmp, env)
        try:
            # 1. Focus counter.increment via keyboard and invoke it.
            app.send("key tab")
            foc0 = app.call("raw", '{"op":"focus"}')
            assert foc0["focused"] is True and foc0["path"][0]["id"] == 2, foc0

            app.call("invoke", "2", "activate")
            val1 = app.call("inspect", "counter.value")
            assert val1["elements"][0]["text"] == "1", val1

            # 2. Read app logs and verify incremental cursor.
            logs1 = app.call("logs")
            msgs1 = [e["message"] for e in logs1["entries"]]
            assert any("counter incremented to 1" in m for m in msgs1), logs1
            cur1 = logs1["cursor"]
            assert cur1 >= 1, logs1

            logs_empty = app.call("logs", "--cursor", str(cur1))
            assert logs_empty["entries"] == [], logs_empty

            app.call("invoke", "2", "activate")
            val2 = app.call("inspect", "counter.value")
            assert val2["elements"][0]["text"] == "2", val2

            logs2 = app.call("logs", "--cursor", str(cur1))
            msgs2 = [e["message"] for e in logs2["entries"]]
            assert msgs2 == ["counter incremented to 2"], logs2
            assert logs2["entries"][0]["level"] == "info", logs2
            assert logs2["entries"][0]["source"] == "app", logs2
            cur2 = logs2["cursor"]

            # 3. Verify per-phase perf timings and changed-element attribution.
            perf = app.call("perf", "--limit", "2")
            last = perf["last"]
            assert last is not None, perf
            for field in ("build_us", "layout_us", "resolve_us", "draw_us", "present_us", "total_us"):
                assert isinstance(last[field], int) and last[field] >= 0, (field, last)
            assert last["total_us"] == (
                last["build_us"] + last["layout_us"] + last["resolve_us"] + last["draw_us"] + last["present_us"]
            ), last
            assert any(c["role"] == "counter.value" and c["reason"] == "text" for c in last["changed"]), last

            # 4. Switch to light appearance with full preference overrides, then dark;
            #    verify distinct captures and retained count + keyboard focus.
            p_light = app.call(
                "prefer",
                "--appearance", "light",
                "--text-scale", "1.25",
                "--reduced-motion", "on",
                "--high-contrast", "on",
                "--locale", "fr-FR",
            )
            assert p_light["color_scheme"] == "light", p_light
            assert p_light["contrast"] == "high", p_light
            assert p_light["reduced_motion"] is True, p_light
            assert p_light["locale"] == "fr-FR", p_light
            light_png = tmp_path / "light.png"
            app.call("capture", "--out", str(light_png))

            p_dark = app.call("prefer", "--appearance", "dark")
            assert p_dark["color_scheme"] == "dark", p_dark
            dark_png = tmp_path / "dark.png"
            app.call("capture", "--out", str(dark_png))
            if driver == "offscreen":
                assert light_png.read_bytes() != dark_png.read_bytes(), "light vs dark captures must differ"

            # Count and keyboard focus are preserved across preference changes,
            # and pressing Space activates the focused button again (-> 3).
            val_after = app.call("inspect", "counter.value")
            assert val_after["elements"][0]["text"] == "2", val_after
            foc_after = app.call("raw", '{"op":"focus"}')
            assert foc_after["focused"] is True and foc_after["path"][0]["id"] == 2, foc_after
            app.send("key space")
            val3 = app.call("inspect", "counter.value")
            assert val3["elements"][0]["text"] == "3", val3

            # Host prefer log entries are visible incrementally after cur2.
            logs3 = app.call("logs", "--cursor", str(cur2))
            assert any(e["source"] == "host" and "prefer applied" in e["message"] for e in logs3["entries"]), logs3
        finally:
            app.close()

    print(f"PASS {driver} counter logs/perf/prefer e2e")
    return 0


if __name__ == "__main__":
    sys.exit(main())
