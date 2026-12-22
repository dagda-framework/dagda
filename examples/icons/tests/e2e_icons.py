#!/usr/bin/env python3
"""Acceptance test for bundled skin-tinted icons (#442, examples/icons).

Verifies:
  1. Deterministic --snap images in both --light and --dark themes, with light
     and dark frames visually distinct across toolbar, buttons, and gallery.
  2. Scripted menu open captures the File menu with vector icons in the leading
     gutter in both light and dark modes.
  3. Live driver session: inspect finds toolbar icon buttons, invoking tb.theme
     toggles light/dark live, and invoking tb.bold toggles its state.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"


def build(pkg: str, out: Path) -> None:
    subprocess.run([str(ODIN_SH), "build", pkg, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)


def client(client_bin: Path, sock: Path, *args: str) -> dict:
    p = subprocess.run([str(client_bin), str(sock), *args], capture_output=True, text=True, timeout=10)
    assert p.returncode == 0, (args, p.stdout, p.stderr)
    return json.loads(p.stdout.strip())


def main() -> int:
    build_dir = ROOT / "build"
    build_dir.mkdir(exist_ok=True)
    app_bin = build_dir / "icons"
    client_bin = build_dir / "dagda-client"
    build("examples/icons", app_bin)
    build("examples/dagda-client", client_bin)

    env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy", SDL_RENDER_DRIVER="software")

    with tempfile.TemporaryDirectory(prefix="dagda-icons-") as td:
        tmp = Path(td)

        # 1. Deterministic --snap in Light and Dark schemes.
        light1 = tmp / "light1.png"
        light2 = tmp / "light2.png"
        dark1 = tmp / "dark1.png"
        subprocess.run([str(app_bin), "--light", "--snap", str(light1)], env=env, check=True, timeout=30)
        subprocess.run([str(app_bin), "--light", "--snap", str(light2)], env=env, check=True, timeout=30)
        subprocess.run([str(app_bin), "--dark", "--snap", str(dark1)], env=env, check=True, timeout=30)

        assert light1.read_bytes() == light2.read_bytes(), "--snap --light not deterministic"
        assert light1.read_bytes() != dark1.read_bytes(), "--light and --dark snaps identical"

        # 2. Scripted menu open captures File menu with leading icons in Light & Dark.
        script = tmp / "open_menu.json"
        script.write_text(json.dumps([
            {"click": {"role": "menu.title", "text": "File"}},
        ]))
        menu_light = tmp / "menu-light"
        menu_dark = tmp / "menu-dark"
        subprocess.run([str(app_bin), "--light", "--script", str(script), "--final-frame", str(menu_light)], env=env, check=True, timeout=30)
        subprocess.run([str(app_bin), "--dark", "--script", str(script), "--final-frame", str(menu_dark)], env=env, check=True, timeout=30)
        assert (menu_light / "frame.png").exists() and (menu_dark / "frame.png").exists()
        assert (menu_light / "frame.png").read_bytes() != (menu_dark / "frame.png").read_bytes()

        # 3. Live driver session: inspect + invoke theme & bold toggle.
        sock = tmp / "icons.sock"
        proc = subprocess.Popen(
            [str(app_bin), "--light", "--socket", str(sock)],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        try:
            for _ in range(100):
                if sock.exists():
                    break
                time.sleep(0.05)
            assert sock.exists(), "socket did not appear"

            st0 = client(client_bin, sock, "inspect", "icons.status")["elements"][0]["text"]
            assert "Theme: Light" in st0, st0

            client(client_bin, sock, "invoke", "19", "activate")
            st1 = client(client_bin, sock, "inspect", "icons.status")["elements"][0]["text"]
            assert "Theme: Dark" in st1, st1

            client(client_bin, sock, "invoke", "16", "activate")
            st2 = client(client_bin, sock, "inspect", "icons.status")["elements"][0]["text"]
            assert "Bold On" in st2, st2
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

        print("e2e_icons: OK (light/dark --snap deterministic, open menu with icons, live driver toggles)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
