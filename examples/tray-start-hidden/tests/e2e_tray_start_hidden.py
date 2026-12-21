#!/usr/bin/env python3
"""End-to-end acceptance test for start-hidden tray and launch at login (#432).

Exercises:
1. Start hidden: window is hidden at launch (windows=[], tray.window_visible=false,
   inspect returns only tray items Open, Launch at login, Quit).
2. Invoke Open -> window becomes visible (windows=[1], tray.window_visible=true,
   inspect exposes window elements).
3. Close to tray -> hidden again; launching a second instance forwards via
   single-instance and calls show_window() to reopen the window.
4. Launch at login toggle:
   - Linux: isolated temporary XDG_CONFIG_HOME; toggling On creates
     <XDG_CONFIG_HOME>/autostart/<app_id>.desktop with quoted Exec and --hidden,
     reads back checked=true; toggling Off deletes it and reads back checked=false.
   - Windows: isolated HKCU test root via DAGDA_LAUNCH_AT_LOGIN_REG_ROOT;
     toggling On writes Run value, reads back checked=true; toggling Off removes it.
   - macOS (unbundled binary): Launch at login reports unavailable and is disabled.
5. Deterministic headless --snap and --tree output (unaffected by start_hidden).

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/tray-start-hidden/tests/e2e_tray_start_hidden.py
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
LINUX = sys.platform.startswith("linux")
DARWIN = sys.platform == "darwin"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 10.0
APP_ID = "dev.dagda.TrayStartHiddenTest"


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        # The pinned compiler itself: `powershell -File odin.ps1` splits
        # -define:NAME=value at the colon. odin.ps1 would also build the
        # imgdec library first, so do that here.
        subprocess.run(
            ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
             str(ROOT / "dagda" / "sdlhost" / "imgdec" / "build_windows.ps1")],
            cwd=ROOT, check=True)
        version = json.loads((ROOT / "dagda.lock").read_text())["platforms"]["windows-amd64"]["version"]
        return [str(ROOT / ".tools" / f"odin-{version}" / "odin.exe")]
    return [str(ROOT / "scripts" / "odin.sh")]


class AppProcess:
    def __init__(self, binary: Path, client: Path, sock: Path, env: dict, extra_args: list[str] | None = None):
        self.client = client
        self.socket = sock
        self.err_path = sock.with_suffix(".stderr.txt")
        self.err = open(self.err_path, "wb")
        cmd = [str(binary), "--control-stdin", "--socket", str(sock), "--app-id", APP_ID]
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
                if self.eof:
                    self.err.flush()
                    stderr_txt = self.err_path.read_text(encoding="utf-8", errors="replace") if self.err_path.exists() else ""
                    raise AssertionError(f"app exited early rc={self.proc.poll()}; lines={self.lines[-10:]}; stderr={stderr_txt!r}")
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


def cleanup_windows_reg_root(root: str):
    if not WINDOWS or not root:
        return
    import winreg

    def delete_tree(key_path: str):
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, key_path, 0, winreg.KEY_ALL_ACCESS) as k:
                subkeys = []
                i = 0
                while True:
                    try:
                        subkeys.append(winreg.EnumKey(k, i))
                        i += 1
                    except OSError:
                        break
                for sub in subkeys:
                    delete_tree(f"{key_path}\\{sub}")
            winreg.DeleteKey(winreg.HKEY_CURRENT_USER, key_path)
        except FileNotFoundError:
            pass

    delete_tree(root)
    try:
        # Only succeeds once empty, so another run's root is left alone.
        winreg.DeleteKey(winreg.HKEY_CURRENT_USER, root.rsplit("\\", 1)[0])
    except OSError:
        pass


def test_start_hidden_open_second_instance_and_login(binary: Path, client: Path, tmp: Path, base_env: dict):
    env = base_env.copy()
    runtime_dir = tmp / "rt"
    env["DAGDA_RUNTIME_DIR"] = str(runtime_dir)

    xdg_config = tmp / "xdg-config"
    win_reg_root = ""
    if LINUX:
        env.pop("APPIMAGE", None)
        env.pop("FLATPAK_ID", None)
        env["XDG_CONFIG_HOME"] = str(xdg_config)
    elif WINDOWS:
        win_reg_root = f"Software\\DagdaTest\\e2e-start-hidden-{os.getpid()}"
        env["DAGDA_LAUNCH_AT_LOGIN_REG_ROOT"] = win_reg_root

    sock = tmp / "app.sock"
    app = AppProcess(binary, client, sock, env)
    try:
        # 1. Started hidden: no visible window yet.
        assert "visible=false" in app.ready_line, app.ready_line
        tray = app.driver("tray")
        assert tray["ok"] is True, tray
        assert tray["enabled"] is True, tray
        assert tray["start_hidden"] is True, tray
        assert tray["window_visible"] is False, tray

        wins = app.driver("windows")
        assert wins["active_window"] is None and wins["windows"] == [], wins

        items = tray["items"]
        assert len(items) == 4, items
        assert items[0]["role"] == "tray.open", items[0]
        assert items[1]["role"] == "tray.launch_at_login" and items[1]["kind"] == "checkbox", items[1]
        assert items[2] == {"separator": True}, items[2]
        assert items[3]["role"] == "tray.quit", items[3]

        open_id = str(items[0]["id"])
        login_id = str(items[1]["id"])
        quit_id = str(items[3]["id"])

        # Inspect while hidden returns ONLY tray items.
        insp_hidden = app.driver("inspect")
        hidden_roles = {el["role"] for el in insp_hidden["elements"]}
        assert hidden_roles == {"tray.open", "tray.launch_at_login", "tray.quit"}, hidden_roles

        # 2. Invoke Open -> window becomes visible.
        res = app.driver("invoke", open_id, "activate")
        assert res["ok"], res
        app.wait(lambda l: l == "WINDOW visible=true")
        wins_open = app.wait_windows_count(1)
        assert wins_open["active_window"] == 1, wins_open
        assert app.driver("tray")["window_visible"] is True

        insp_open = app.driver("inspect")
        open_roles = {el["role"] for el in insp_open["elements"]}
        assert {"tray.status", "tray.hint", "tray.toggle_login", "tray.hide"}.issubset(open_roles), open_roles

        # 3. Close to tray -> hidden again, then second launch calls show_window().
        line_mark = len(app.lines)
        app.send("close")
        app.wait(lambda l: l == "WINDOW visible=false", start=line_mark)
        app.wait_windows_count(0)

        line_mark = len(app.lines)
        second = subprocess.run(
            [str(binary), "--app-id", APP_ID],
            env=env,
            capture_output=True,
            timeout=TIMEOUT,
            encoding="utf-8",
        )
        assert second.returncode == 0, (second.returncode, second.stdout, second.stderr)
        app.wait(lambda l: l.startswith("SECOND_INSTANCE"), start=line_mark)
        app.wait(lambda l: l == "WINDOW visible=true", start=line_mark)
        app.wait_windows_count(1)

        # 4. Launch at login toggle.
        if LINUX:
            desktop = xdg_config / "autostart" / f"{APP_ID}.desktop"
            assert not desktop.exists(), desktop
            assert app.driver("inspect", "tray.launch_at_login")["elements"][0]["checked"] is False

            # Toggle ON.
            res = app.driver("invoke", login_id, "activate")
            assert res["ok"], res
            assert desktop.exists(), f"expected autostart file at {desktop}"
            content = desktop.read_text(encoding="utf-8")
            assert "[Desktop Entry]" in content, content
            assert "Name=Tray Start Hidden" in content, content
            assert "--hidden" in content, content
            assert app.driver("inspect", "tray.launch_at_login")["elements"][0]["checked"] is True
            assert "Launch at login: on" in app.driver("inspect", "tray.status")["elements"][0]["text"]

            # Toggle OFF.
            res = app.driver("invoke", login_id, "activate")
            assert res["ok"], res
            assert not desktop.exists(), f"expected autostart file removed: {desktop}"
            assert app.driver("inspect", "tray.launch_at_login")["elements"][0]["checked"] is False
            assert "Launch at login: off" in app.driver("inspect", "tray.status")["elements"][0]["text"]
        elif WINDOWS:
            import winreg

            assert app.driver("inspect", "tray.launch_at_login")["elements"][0]["checked"] is False

            # Toggle ON.
            res = app.driver("invoke", login_id, "activate")
            assert res["ok"], res
            assert app.driver("inspect", "tray.launch_at_login")["elements"][0]["checked"] is True
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, f"{win_reg_root}\\Run") as k:
                val, reg_type = winreg.QueryValueEx(k, APP_ID)
                assert reg_type == winreg.REG_SZ, reg_type
                assert "--hidden" in val, val

            # Toggle OFF.
            res = app.driver("invoke", login_id, "activate")
            assert res["ok"], res
            assert app.driver("inspect", "tray.launch_at_login")["elements"][0]["checked"] is False
            try:
                with winreg.OpenKey(winreg.HKEY_CURRENT_USER, f"{win_reg_root}\\Run") as k:
                    winreg.QueryValueEx(k, APP_ID)
                raise AssertionError("expected Run value to be removed")
            except FileNotFoundError:
                pass
        elif DARWIN:
            # Unbundled binary reports Unavailable and disables the Launch at login item.
            assert items[1]["enabled"] is False, items[1]
            assert "Launch at login: unavailable" in app.driver("inspect", "tray.status")["elements"][0]["text"]

        # Quit cleanly via tray menu.
        res = app.driver("invoke", quit_id, "activate")
        assert res["ok"], res
        rc = app.proc.wait(timeout=TIMEOUT)
        assert rc == 0, f"expected exit 0 after Quit, got {rc}"
    finally:
        app.close()
        cleanup_windows_reg_root(win_reg_root)


def test_headless_snap(binary: Path, tmp: Path, env: dict):
    snap1 = tmp / "snap1.png"
    snap2 = tmp / "snap2.png"
    tree1 = tmp / "tree1.json"
    subprocess.run([str(binary), "--snap", str(snap1), "--tree", str(tree1)], env=env, check=True, timeout=TIMEOUT)
    subprocess.run([str(binary), "--snap", str(snap2)], env=env, check=True, timeout=TIMEOUT)
    assert snap1.read_bytes() == snap2.read_bytes(), "--snap output must be byte-identical"
    tree_data = json.loads(tree1.read_text(encoding="utf-8"))
    roles = {el["role"] for el in tree_data["elements"]}
    assert {"tray.open", "tray.launch_at_login", "tray.quit", "tray.status"}.issubset(roles), roles


def main():
    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dsh-") as tmp_str:
        tmp = Path(tmp_str)
        binary = tmp / f"tray-start-hidden{EXE}"
        client = tmp / f"dagda-client{EXE}"
        odin = odin_command()
        # The define lets the Windows run read DAGDA_LAUNCH_AT_LOGIN_REG_ROOT, so it
        # never touches the real HKCU Run key. Shipped apps are built without it.
        subprocess.run(
            odin + ["build", "examples/tray-start-hidden", "-collection:dagda=.",
                    "-define:DAGDA_LAUNCH_AT_LOGIN_TEST_ROOT=true", f"-out:{binary}"],
            cwd=ROOT, check=True)
        subprocess.run(odin + ["build", "examples/dagda-client", "-collection:dagda=.", f"-out:{client}"], cwd=ROOT, check=True)

        test_start_hidden_open_second_instance_and_login(binary, client, tmp, env)
        test_headless_snap(binary, tmp, env)
        print(f"PASS e2e_tray_start_hidden (SDL_VIDEODRIVER={env['SDL_VIDEODRIVER']})")


if __name__ == "__main__":
    main()
