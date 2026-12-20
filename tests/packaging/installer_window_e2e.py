#!/usr/bin/env python3
"""Install the packaged counter through the real Dagda installer window (#427).

Runs on a clean Windows host with the counter not installed. The window runs
from the folder setup.exe would unpack it to (dagda-setup-ui.exe, its own
SDL3 and FreeType, icon.png) with --payload <setup.exe>, and a separate
dagda-client process drives it, as a person clicking would:

  1. the window shows the app's name and version and, for an unsigned
     setup.exe, "Unverified publisher" rather than the manifest's publisher;
  2. activating Install installs the app (files and uninstall entry) and
     reaches the Done state with an Open button; Close exits 0;
  3. run again, the window offers Reinstall, and closing it from the title
     bar without installing exits non-zero;
  4. the app's own uninstall.exe --silent removes it again.

  installer_window_e2e.py --ui-dir DIR --payload SETUP.EXE --client DAGDA-CLIENT.EXE
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

INSTALL_ID, OPEN_ID, CLOSE_ID = 5, 8, 9
APP_DIR = Path(os.environ.get("LOCALAPPDATA", "")) / "Programs" / "Dagda Counter"


def client(binary: str, sock: str, *args: str) -> dict:
    p = subprocess.run([binary, sock, *args], capture_output=True, text=True, timeout=15)
    out = p.stdout.strip()
    assert out, f"dagda-client {args}: no output (exit {p.returncode}, stderr {p.stderr!r})"
    return json.loads(out.splitlines()[-1])


def text_of(binary: str, sock: str, role: str) -> str | None:
    r = client(binary, sock, "inspect", role)
    els = r.get("elements") or []
    return els[0].get("text") if r.get("ok") and els else None


def wait_for(what: str, check, timeout: float):
    end, last = time.monotonic() + timeout, None
    while time.monotonic() < end:
        last = check()
        if last:
            return last
        time.sleep(0.1)
    raise AssertionError(f"timed out waiting for {what}; last {last!r}")


class Window:
    def __init__(self, ui_exe: Path, payload: str, sock_dir: Path, client_exe: str):
        self.sock = str(sock_dir / "setup.sock")
        self.client = client_exe
        env = dict(os.environ, SDL_VIDEODRIVER="dummy")
        # --control-stdin lets the test close the window the way its title
        # bar button does ("quit"), for states that show no Close button.
        self.proc = subprocess.Popen([str(ui_exe), "--payload", payload, "--socket", self.sock, "--control-stdin"],
                                     cwd=str(ui_exe.parent), env=env, stdin=subprocess.PIPE, text=True)
        wait_for("the window's socket", lambda: os.path.exists(self.sock) or self.proc.poll() is not None, 20)
        assert self.proc.poll() is None, f"window exited early with {self.proc.returncode}"

    def text(self, role: str) -> str | None:
        return text_of(self.client, self.sock, role)

    def invoke(self, id_: int) -> dict:
        return client(self.client, self.sock, "invoke", str(id_), "activate")

    def quit(self) -> None:
        self.proc.stdin.write("quit\n")
        self.proc.stdin.flush()

    def wait_exit(self, timeout: float = 30) -> int:
        return self.proc.wait(timeout=timeout)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--ui-dir", required=True)
    ap.add_argument("--payload", required=True)
    ap.add_argument("--client", required=True)
    args = ap.parse_args()

    ui_exe = Path(args.ui_dir).resolve() / "dagda-setup-ui.exe"
    payload = str(Path(args.payload).resolve())
    client_exe = str(Path(args.client).resolve())
    assert ui_exe.is_file(), f"no window at {ui_exe}"
    assert (ui_exe.parent / "SDL3.dll").is_file(), "the window folder must carry its own SDL3.dll"
    assert not (APP_DIR / "counter.exe").exists(), f"counter is already installed at {APP_DIR}"

    sock_dir = Path(tempfile.mkdtemp(prefix="dagda-setup-sock-"))
    try:
        print("== first run: install through the window")
        w = Window(ui_exe, payload, sock_dir, client_exe)
        title = w.text("installer.title")
        assert title == "Dagda Counter", f"title {title!r}"
        version = w.text("installer.version") or ""
        assert "0.5.0" in version, f"version line {version!r}"
        publisher = w.text("installer.publisher")
        assert publisher == "Unverified publisher", f"unsigned setup.exe shows publisher {publisher!r}"
        button = w.text("installer.install")
        assert button == "Install", f"install button {button!r}"
        print(f"  shows {title!r}, {version!r}, {publisher!r}, button {button!r}")

        r = w.invoke(INSTALL_ID)
        assert r.get("ok"), f"invoke install: {r}"
        wait_for("the Done state", lambda: w.text("installer.open"), 120)
        status = w.text("installer.status")
        print(f"  done: {status!r}")
        assert (APP_DIR / "counter.exe").is_file(), f"counter.exe not installed in {APP_DIR}"
        assert (APP_DIR / "uninstall.exe").is_file(), "uninstall.exe not installed"
        r = w.invoke(CLOSE_ID)
        assert r.get("ok"), f"invoke close: {r}"
        code = w.wait_exit()
        assert code == 0, f"window exited {code} after a successful install"
        print("  installed; window exited 0")

        print("== second run: the window offers Reinstall; closing it is not success")
        w = Window(ui_exe, payload, sock_dir, client_exe)
        button = w.text("installer.install")
        assert button == "Reinstall", f"install button on the second run {button!r}"
        w.quit()
        code = w.wait_exit()
        assert code != 0, "closing without installing must not report success"
        print(f"  button {button!r}; closed without installing, exit {code}")
    finally:
        shutil.rmtree(sock_dir, ignore_errors=True)
        uninst = APP_DIR / "uninstall.exe"
        if uninst.is_file():
            print("== uninstall")
            subprocess.run([str(uninst), "--silent"], timeout=60)
            wait_for("the app folder to go", lambda: not (APP_DIR / "counter.exe").exists(), 60)
            print("  removed")

    print("INSTALLER WINDOW E2E: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
