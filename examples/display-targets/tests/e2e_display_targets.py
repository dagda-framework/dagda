#!/usr/bin/env python3
"""Process acceptance for #297 (examples/display-targets):
display listing, per-window observed display, chosen-display placement and
desktop fullscreen, DPI rescale, hot-unplug fallback preserving slide state,
and simulated compositor refusal — all verified deterministically without
changing real user display settings.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/display-targets/tests/e2e_display_targets.py
    SDL_VIDEODRIVER=offscreen python3 examples/display-targets/tests/e2e_display_targets.py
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


class App:
    def __init__(self, binary, client, tmp, env):
        self.client = client
        self.socket = Path(tmp) / "display-targets.sock"
        self.err = open(Path(tmp) / "stderr.txt", "wb")
        self.proc = subprocess.Popen(
            [str(binary), "--driven-clock", "--control-stdin", "--socket", str(self.socket)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l == "READY")
        self.wait_socket()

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
                remaining = deadline - time.monotonic()
                assert remaining > 0, f"timed out; last lines {self.lines[-5:]}"
                assert not self.eof, "the app exited"
                self.cond.wait(remaining)

    def wait_socket(self):
        deadline = time.monotonic() + TIMEOUT
        while time.monotonic() < deadline:
            if self.socket.exists():
                return
            time.sleep(0.02)
        raise AssertionError("driver socket did not appear")

    def driver(self, *args):
        out = subprocess.run(
            [str(self.client), str(self.socket), *args],
            capture_output=True,
            timeout=TIMEOUT,
            encoding="utf-8",
        )
        assert out.returncode == 0, (args, out.stdout, out.stderr)
        return json.loads(out.stdout)

    def raw(self, payload):
        return self.driver("raw", json.dumps(payload))

    def wait_for_display_state(self, pred):
        deadline = time.monotonic() + TIMEOUT
        last = None
        while time.monotonic() < deadline:
            last = self.raw({"op": "displays"})
            if pred(last):
                return last
            time.sleep(0.02)
        raise AssertionError(f"condition not met; last displays={last}")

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
    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-display-targets-") as tmp:
        binary = Path(tmp) / f"display-targets{EXE}"
        client = Path(tmp) / f"dagda-client{EXE}"
        odin = odin_command()
        subprocess.run(odin + ["build", "examples/display-targets", "-collection:dagda=.", f"-out:{binary}"], cwd=ROOT, check=True)
        subprocess.run(odin + ["build", "examples/dagda-client", "-collection:dagda=.", f"-out:{client}"], cwd=ROOT, check=True)

        app = App(binary, client, tmp, env)
        try:
            # 1. Live displays query (no OS display mutation).
            live = app.raw({"op": "displays"})
            assert live["ok"] and live["simulated"] is False, live
            assert len(live["windows"]) == 1, live

            # 2. Add simulated secondary Projector display (id=20).
            r = app.raw({"op": "display-sim", "action": "add", "id": 20, "name": "Projector", "x": 1920, "y": 0, "width": 1920, "height": 1080, "scale": 1.0})
            assert r["ok"], r

            # 3. Open Audience on secondary display and enter desktop fullscreen there.
            inv = app.raw({"op": "invoke", "window": 1, "id": 2, "action": "activate"})
            assert inv["ok"], inv
            st = app.wait_for_display_state(lambda d: len(d["windows"]) == 2 and d["windows"][1]["display"] == 20 and d["windows"][1]["fullscreen"] is True)
            assert st["windows"][0]["display"] != 20, st

            # 4. Advance slide once; verify both windows advance and notes stay off Audience.
            inv_next = app.raw({"op": "invoke", "window": 1, "id": 1, "action": "activate"})
            assert inv_next["ok"], inv_next
            aud_frame = app.raw({"op": "inspect", "window": 2})
            aud_texts = {el["role"]: el.get("text", "") for el in aud_frame["elements"]}
            assert aud_texts["audience.slide"] == "Audience Slide 2", aud_texts
            assert "presenter.notes" not in aud_texts, aud_texts

            # 5. Simulate DPI/scale change on Projector (1.0 -> 2.0).
            r_scale = app.raw({"op": "display-sim", "action": "rescale", "id": 20, "scale": 2.0})
            assert r_scale["ok"], r_scale
            st_scaled = app.raw({"op": "displays"})
            proj = [d for d in st_scaled["displays"] if d["id"] == 20][0]
            assert proj["pixel_bounds"]["width"] == 3840 and proj["pixel_bounds"]["height"] == 2160, proj

            # 6. Hot-unplug Projector mid-show: Audience falls back to primary, leaves fullscreen, slide stays 2.
            r_rem = app.raw({"op": "display-sim", "action": "remove", "id": 20})
            assert r_rem["ok"], r_rem
            st_after = app.wait_for_display_state(lambda d: len(d["windows"]) == 2 and d["windows"][1]["display"] != 20 and d["windows"][1]["fullscreen"] is False)
            assert all(d["id"] != 20 for d in st_after["displays"]), st_after
            aud_after = app.raw({"op": "inspect", "window": 2})
            aud_after_texts = {el["role"]: el.get("text", "") for el in aud_after["elements"]}
            assert aud_after_texts["audience.slide"] == "Audience Slide 2", aud_after_texts

            # 7. Compositor refusal policy: add display 30, refuse fullscreen, toggle fullscreen -> stays false.
            assert app.raw({"op": "display-sim", "action": "add", "id": 30, "name": "HDMI-2", "x": 1920, "y": 0, "width": 1920, "height": 1080, "scale": 1.0})["ok"]
            assert app.raw({"op": "display-sim", "action": "policy", "refuse_placement": True, "refuse_fullscreen": True})["ok"]
            assert app.raw({"op": "invoke", "window": 1, "id": 3, "action": "activate"})["ok"]
            time.sleep(0.05)
            st_refused = app.raw({"op": "displays"})
            assert st_refused["windows"][1]["fullscreen"] is False, st_refused
            assert st_refused["windows"][1]["display"] != 30, st_refused

            # 8. Reset simulation back to live mode.
            assert app.raw({"op": "display-sim", "action": "reset"})["ok"]
            st_reset = app.raw({"op": "displays"})
            assert st_reset["simulated"] is False, st_reset
        finally:
            app.close()
    print(f"PASS e2e_display_targets ({env['SDL_VIDEODRIVER']})")


if __name__ == "__main__":
    main()
