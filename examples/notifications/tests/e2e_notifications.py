#!/usr/bin/env python3
"""Process acceptance test for #348 (examples/notifications):
post notifications (plain and with image), list them via the driver op,
simulate activation via the driver op and verify App.on_notification + window
raise, withdraw a notification, set/clear unread badge (count and dot), and
request/cancel window attention — all deterministically without a real desktop.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/notifications/tests/e2e_notifications.py
    SDL_VIDEODRIVER=offscreen python3 examples/notifications/tests/e2e_notifications.py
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
        return [
            "powershell",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(ROOT / "scripts" / "odin.ps1"),
        ]
    return [str(ROOT / "scripts" / "odin.sh")]


class App:
    def __init__(self, binary, client, tmp, env):
        self.client = client
        self.socket = Path(tmp) / "notifications.sock"
        self.err = open(Path(tmp) / "stderr.txt", "wb")
        self.proc = subprocess.Popen(
            [str(binary), "--control-stdin", "--socket", str(self.socket)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
            cwd=ROOT,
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

    def driver(self, *args, allow_error=False):
        out = subprocess.run(
            [str(self.client), str(self.socket), *args],
            capture_output=True,
            timeout=TIMEOUT,
            encoding="utf-8",
        )
        if not allow_error:
            assert out.returncode == 0, (args, out.stdout, out.stderr)
        return json.loads(out.stdout)

    def raw(self, payload, allow_error=False):
        return self.driver("raw", json.dumps(payload), allow_error=allow_error)

    def inspect_map(self):
        res = self.raw({"op": "inspect"})
        assert res["ok"], res
        return {el["role"]: el for el in res["elements"]}

    def invoke_role(self, role):
        els = self.inspect_map()
        assert role in els, els.keys()
        res = self.raw({"op": "invoke", "id": els[role]["id"], "action": "activate"})
        assert res["ok"], res
        return res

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

    with tempfile.TemporaryDirectory(prefix="dagda-notifications-") as tmp:
        binary = Path(tmp) / f"notifications{EXE}"
        client = Path(tmp) / f"dagda-client{EXE}"
        odin = odin_command()
        subprocess.run(
            odin + ["build", "examples/notifications", "-collection:dagda=.", f"-out:{binary}"],
            cwd=ROOT,
            check=True,
        )
        subprocess.run(
            odin + ["build", "examples/dagda-client", "-collection:dagda=.", f"-out:{client}"],
            cwd=ROOT,
            check=True,
        )

        app = App(binary, client, tmp, env)
        try:
            # 1. Initial empty notification / badge / attention state.
            st0 = app.raw({"op": "notifications"})
            assert st0["ok"], st0
            assert st0["notifications"] == [], st0
            assert st0["badge"] == {"kind": "none", "count": 0}, st0
            assert st0["attention"] == "none", st0
            assert st0["raise_count"] == 0, st0

            # 2. Post a plain notification and inspect it through the driver op.
            app.invoke_role("notifications.post")
            st1 = app.raw({"op": "notifications"})
            assert len(st1["notifications"]) == 1, st1
            n1 = st1["notifications"][0]
            assert n1["id"] == "alert-1", n1
            assert n1["title"] == "Build finished", n1
            assert n1["body"] == "Notification #1 from Dagda.", n1
            assert n1["image_path"] == "", n1

            # 3. Post a notification with an image path.
            app.invoke_role("notifications.post_image")
            st2 = app.raw({"op": "notifications"})
            assert len(st2["notifications"]) == 2, st2
            n2 = st2["notifications"][1]
            assert n2["id"] == "alert-2", n2
            assert n2["title"] == "Build finished (icon)", n2
            assert n2["image_path"].endswith("dagda-d-256.png"), n2

            # 4. Withdraw the latest notification ("alert-2").
            app.invoke_role("notifications.withdraw")
            st3 = app.raw({"op": "notifications"})
            assert [n["id"] for n in st3["notifications"]] == ["alert-1"], st3

            # 5. Simulate activating "alert-1" via the driver op.
            act = app.raw({"op": "notification-activate", "id": "alert-1"})
            assert act["ok"] and act["activated"] is True and act["raised"] is True, act
            app.wait(lambda l: l == "ACTIVATED alert-1")

            # Verify notification list is now empty, raise_count incremented, and UI rebuilt.
            st4 = app.raw({"op": "notifications"})
            assert st4["notifications"] == [], st4
            assert st4["raise_count"] == 1, st4
            els = app.inspect_map()
            assert els["notifications.activated"]["text"] == "Activated: alert-1 (1)", els["notifications.activated"]

            # Activating again returns Notification_Not_Found.
            act_again = app.raw({"op": "notification-activate", "id": "alert-1"}, allow_error=True)
            assert not act_again["ok"] and act_again["error"] == "Notification_Not_Found", act_again

            # 6. Badge: count -> count 2 -> dot -> clear.
            app.invoke_role("badge.increment")
            app.invoke_role("badge.increment")
            st_b1 = app.raw({"op": "notifications"})
            assert st_b1["badge"] == {"kind": "count", "count": 2}, st_b1
            assert app.inspect_map()["badge.status"]["text"] == "Badge: count 2"

            app.invoke_role("badge.dot")
            st_b2 = app.raw({"op": "notifications"})
            assert st_b2["badge"] == {"kind": "dot", "count": 0}, st_b2
            assert app.inspect_map()["badge.status"]["text"] == "Badge: dot"

            app.invoke_role("badge.clear")
            st_b3 = app.raw({"op": "notifications"})
            assert st_b3["badge"] == {"kind": "none", "count": 0}, st_b3
            assert app.inspect_map()["badge.status"]["text"] == "Badge: none"

            # 7. Attention: briefly -> until_focused -> cancel.
            app.invoke_role("attention.briefly")
            assert app.raw({"op": "notifications"})["attention"] == "briefly"
            app.invoke_role("attention.until_focused")
            assert app.raw({"op": "notifications"})["attention"] == "until_focused"
            app.invoke_role("attention.cancel")
            assert app.raw({"op": "notifications"})["attention"] == "none"
        finally:
            app.close()

    print(f"PASS e2e_notifications ({env['SDL_VIDEODRIVER']})")


if __name__ == "__main__":
    main()
