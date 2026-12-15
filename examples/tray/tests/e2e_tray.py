#!/usr/bin/env python3
"""End-to-end acceptance test for system tray icon and close-to-tray (#349).

Exercises:
1. Opt-in close-to-tray: with --no-close-to-tray, closing the window quits with exit code 0.
2. Tray driver model ({"op":"tray"}, inspect, invoke) with Open, Mute, separator, Quit,
   unread badge state, and alternate unread icon (--alt-icon).
3. Shared App.menus + App.tray deduplication and shared App.menu_checks.
4. Close-to-tray: closing the window hides it (windows=[]), keeps the process alive,
   inspect returns only tray items, invoke Mute updates checked state & tooltip while
   hidden, invoke Open reopens the window with the updated state, invoke Quit exits 0.
5. Deterministic headless --snap and --tree output.

Under headless video drivers (dummy, offscreen) SDL does not create a native OS tray;
the driver model is verified completely and only the real-tray assertion is skipped
with a clear message.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/tray/tests/e2e_tray.py
    SDL_VIDEODRIVER=offscreen python3 examples/tray/tests/e2e_tray.py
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


class TrayProcess:
    def __init__(self, binary: Path, client: Path, sock: Path, env: dict, extra_args: list[str] | None = None):
        self.client = client
        self.socket = sock
        self.err_path = sock.with_suffix(".stderr.txt")
        self.err = open(self.err_path, "wb")
        cmd = [str(binary), "--control-stdin", "--socket", str(sock)]
        if extra_args:
            cmd.extend(extra_args)
        self.proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines: list[str] = []
        self.buf = bytearray()
        self.eof = False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.ready_line = self.wait(lambda l: l.startswith("READY"))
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
                assert remaining > 0, f"timed out; lines={self.lines[-10:]}"
                assert not self.eof, f"app exited early rc={self.proc.poll()}; lines={self.lines[-10:]}"
                self.cond.wait(remaining)

    def wait_socket(self):
        deadline = time.monotonic() + TIMEOUT
        while time.monotonic() < deadline:
            if self.socket.exists():
                return
            assert self.proc.poll() is None, f"app exited before socket appeared rc={self.proc.poll()}"
            time.sleep(0.02)
        raise AssertionError("driver socket did not appear")

    def send(self, line: str):
        self.proc.stdin.write((line + "\n").encode("utf-8"))
        self.proc.stdin.flush()

    def driver(self, *args) -> dict:
        out = subprocess.run(
            [str(self.client), str(self.socket), *args],
            capture_output=True,
            timeout=TIMEOUT,
            encoding="utf-8",
        )
        assert out.returncode == 0, (args, out.stdout, out.stderr)
        return json.loads(out.stdout)

    def wait_windows_count(self, want: int) -> dict:
        deadline = time.monotonic() + TIMEOUT
        last = None
        while time.monotonic() < deadline:
            assert self.proc.poll() is None, f"app exited while waiting for {want} windows; lines={self.lines[-10:]}"
            last = self.driver("windows")
            if last.get("ok") and len(last.get("windows", [])) == want:
                return last
            time.sleep(0.02)
        raise AssertionError(f"timed out waiting for {want} windows; last={last}")

    def close(self):
        if self.proc.poll() is None:
            try:
                self.send("quit")
                self.proc.wait(timeout=5)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=5)
        self.err.close()


def test_opt_in_without_close_to_tray(binary: Path, client: Path, tmp: Path, env: dict):
    sock = tmp / "no-c2t.sock"
    app = TrayProcess(binary, client, sock, env, extra_args=["--no-close-to-tray"])
    try:
        tray = app.driver("tray")
        assert tray["ok"] and tray["enabled"] is True and tray["close_to_tray"] is False, tray
        wins = app.driver("windows")
        assert len(wins["windows"]) == 1, wins
        app.send("close")
        rc = app.proc.wait(timeout=TIMEOUT)
        assert rc == 0, f"expected clean exit 0 when close_to_tray=false, got {rc}"
    finally:
        app.close()


def test_tray_close_and_reopen(binary: Path, client: Path, tmp: Path, env: dict):
    sock = tmp / "tray.sock"
    app = TrayProcess(binary, client, sock, env)
    try:
        tray = app.driver("tray")
        assert tray["ok"] is True, tray
        assert tray["enabled"] is True, tray
        assert tray["close_to_tray"] is True, tray
        assert tray["window_visible"] is True, tray
        assert tray["unread"] is True, tray
        assert tray["icon"] == {"present": True, "width": 24, "height": 24, "source": "badge"}, tray
        assert "2 unread" in tray["tooltip"], tray

        vdrv = tray["video_driver"]
        if tray["native"]:
            print(f"real native tray active on video_driver={vdrv}")
        else:
            print(f"SKIP real-tray native check: video_driver={vdrv!r} does not create a native OS tray; verifying full driver model")

        # Verify structured items (Open, Mute, separator, Quit).
        items = tray["items"]
        assert len(items) == 4, items
        assert items[0]["role"] == "tray.open" and items[0]["text"] == "Open", items[0]
        assert items[1]["role"] == "tray.mute" and items[1]["kind"] == "checkbox" and items[1]["checked"] is False, items[1]
        assert items[2] == {"separator": True}, items[2]
        assert items[3]["role"] == "tray.quit" and items[3]["text"] == "Quit", items[3]

        open_id = str(items[0]["id"])
        mute_id = str(items[1]["id"])
        quit_id = str(items[3]["id"])

        # Inspect exposes window elements + tray items, deduplicating shared menu items.
        insp = app.driver("inspect")
        by_role: dict[str, list[dict]] = {}
        for el in insp["elements"]:
            by_role.setdefault(el["role"], []).append(el)
        assert len(by_role.get("tray.open", [])) == 1, by_role
        assert len(by_role.get("tray.mute", [])) == 1, by_role
        assert len(by_role.get("tray.quit", [])) == 1, by_role
        assert by_role["tray.mute"][0]["checked"] is False, by_role["tray.mute"]
        assert "Unread: 2 | Muted: no" in by_role["tray.status"][0]["text"], by_role["tray.status"]

        # Toggle unread via window button -> unread becomes False and icon switches from badge to icon.
        unread_btn_id = str(by_role["tray.toggle_unread"][0]["id"])
        res = app.driver("invoke", unread_btn_id, "activate")
        assert res["ok"], res
        tray_read = app.driver("tray")
        assert tray_read["unread"] is False, tray_read
        assert tray_read["icon"]["source"] == "icon", tray_read
        assert "Caught up" in tray_read["tooltip"], tray_read

        # Invoke Mute through the driver while window is open.
        res = app.driver("invoke", mute_id, "activate")
        assert res["ok"], res
        insp_mute = app.driver("inspect", "tray.mute")
        assert insp_mute["elements"][0]["checked"] is True, insp_mute
        insp_status = app.driver("inspect", "tray.status")
        assert "Muted: yes" in insp_status["elements"][0]["text"], insp_status

        # Close window -> must hide to tray and keep process running with 0 open windows.
        app.send("close")
        app.wait(lambda l: l == "WINDOW visible=false")
        wins_hidden = app.wait_windows_count(0)
        assert wins_hidden["active_window"] is None and wins_hidden["windows"] == [], wins_hidden
        assert app.proc.poll() is None, "app must keep running after close-to-tray"

        tray_hidden = app.driver("tray")
        assert tray_hidden["window_visible"] is False, tray_hidden

        # While closed to tray: inspect returns ONLY tray items (no hidden window elements).
        insp_hidden = app.driver("inspect")
        hidden_roles = {el["role"] for el in insp_hidden["elements"]}
        assert hidden_roles == {"tray.open", "tray.mute", "tray.quit"}, hidden_roles

        # Invoke Mute while closed to tray -> toggles checked back to False without reopening.
        res = app.driver("invoke", mute_id, "activate")
        assert res["ok"], res
        insp_mute2 = app.driver("inspect", "tray.mute")
        assert insp_mute2["elements"][0]["checked"] is False, insp_mute2
        assert app.driver("windows")["windows"] == []

        # Invoke Open while closed to tray -> reopens the window with updated state!
        res = app.driver("invoke", open_id, "activate")
        assert res["ok"], res
        app.wait(lambda l: l == "WINDOW visible=true")
        wins_reopened = app.wait_windows_count(1)
        assert wins_reopened["active_window"] == 1, wins_reopened

        insp_reopened = app.driver("inspect", "tray.status")
        assert "Muted: no" in insp_reopened["elements"][0]["text"], insp_reopened

        # Invoke Quit through the driver -> replies ok and exits cleanly with code 0.
        res = app.driver("invoke", quit_id, "activate")
        assert res["ok"], res
        rc = app.proc.wait(timeout=TIMEOUT)
        assert rc == 0, f"expected clean exit 0 after Quit invoke, got {rc}"
    finally:
        app.close()


def test_alt_icon_and_headless_snap(binary: Path, client: Path, tmp: Path, env: dict):
    # Alternate unread icon check via --alt-icon.
    sock = tmp / "alt.sock"
    app = TrayProcess(binary, client, sock, env, extra_args=["--alt-icon"])
    try:
        tray = app.driver("tray")
        assert tray["unread"] is True and tray["icon"]["source"] == "unread_icon", tray
    finally:
        app.close()

    # Deterministic headless --snap and --tree check.
    snap1 = tmp / "snap1.png"
    snap2 = tmp / "snap2.png"
    tree1 = tmp / "tree1.json"
    subprocess.run([str(binary), "--snap", str(snap1), "--tree", str(tree1)], env=env, check=True, timeout=TIMEOUT)
    subprocess.run([str(binary), "--snap", str(snap2)], env=env, check=True, timeout=TIMEOUT)
    assert snap1.read_bytes() == snap2.read_bytes(), "--snap output must be byte-identical"
    tree_data = json.loads(tree1.read_text(encoding="utf-8"))
    roles = {el["role"] for el in tree_data["elements"]}
    assert {"tray.open", "tray.mute", "tray.quit", "tray.status"}.issubset(roles), roles


def main():
    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-tray-e2e-") as tmp_str:
        tmp = Path(tmp_str)
        binary = tmp / f"tray{EXE}"
        client = tmp / f"dagda-client{EXE}"
        odin = odin_command()
        subprocess.run(odin + ["build", "examples/tray", "-collection:dagda=.", f"-out:{binary}"], cwd=ROOT, check=True)
        subprocess.run(odin + ["build", "examples/dagda-client", "-collection:dagda=.", f"-out:{client}"], cwd=ROOT, check=True)

        test_opt_in_without_close_to_tray(binary, client, tmp, env)
        test_tray_close_and_reopen(binary, client, tmp, env)
        test_alt_icon_and_headless_snap(binary, client, tmp, env)
        print(f"PASS e2e_tray (SDL_VIDEODRIVER={env['SDL_VIDEODRIVER']})")


if __name__ == "__main__":
    main()
