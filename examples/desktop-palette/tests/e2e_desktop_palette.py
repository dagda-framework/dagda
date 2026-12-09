#!/usr/bin/env python3
"""Acceptance test for examples/desktop-palette (#308).

Two runs, both with a temporary directory as the state root:

- A driver run simulates a theme switch with {"op":"prefer"} and a
  desktop_palette. The appearance callback must fire exactly once per
  switch, and a capture of the opted-in menu must show the simulated
  pane (background) and text colours.
- A file run points DAGDA_OMARCHY_STATE_HOME at a temporary Omarchy
  theme, rewrites it, and bumps theme.generation. The watcher must fire
  the callback once, without any driver palette simulation.

No run touches the real desktop or the real ~/.local/state.
"""

import json
import os
import queue
import runpy
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
EXAMPLE_DIR = ROOT / "examples" / "desktop-palette"
CLIENT_DIR = ROOT / "examples" / "dagda-client"
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]

PALETTE_A = {
    "window": "#f0e2c8ff", "pane": "#f8ecd8ff", "hover": "#e8d0a8ff",
    "border": "#a08050ff", "text": "#301c08ff", "dim_text": "#7a6248ff",
    "accent": "#b06018ff", "selection": "#e0c898ff", "danger": "#c62828ff",
}
PANE_A = (0xF8, 0xEC, 0xD8)
TEXT_A = (0x30, 0x1C, 0x08)

COLORS_A = 'mode = "dark"\nbackground = "#142620"\nforeground = "#dfede5"\naccent = "#8bcbb1"\nred = "#d88d91"\n'
COLORS_B = 'mode = "light"\nbackground = "#f4f6fa"\nforeground = "#141820"\naccent = "#2050c8"\nred = "#c82828"\n'


def odin_cmd():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        return ["odin"]
    return [str(ROOT / "scripts" / "odin.sh")]


def clean_env(state_root: Path) -> dict:
    env = os.environ.copy()
    for k in list(env):
        if k.startswith("DAGDA_"):
            env.pop(k, None)
    env["SDL_VIDEODRIVER"] = os.environ.get("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env.setdefault("NO_AT_BRIDGE", "1")
    # The temporary state root is the only Omarchy state this run can see.
    env["DAGDA_OMARCHY_STATE_HOME"] = str(state_root)
    env["XDG_STATE_HOME"] = str(state_root)
    return env


def start_reader(stream):
    q: queue.Queue = queue.Queue()

    def _pump():
        try:
            for raw in iter(stream.readline, b""):
                q.put(raw.decode("utf-8", errors="replace").strip())
        finally:
            q.put(None)

    threading.Thread(target=_pump, daemon=True).start()
    return q


class App:
    def __init__(self, binary: Path, client: Path, env: dict, tmp: Path, name: str):
        self.client = client
        self.tmp = tmp
        self.sock = str(tmp / f"{name}.sock")
        self.proc = subprocess.Popen(
            [str(binary), "--socket", self.sock, "--control-stdin"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.q = start_reader(self.proc.stdout)
        self.lines: list[str] = []
        self.cursor = 0
        self.read_until(lambda l: l == "READY")
        deadline = time.monotonic() + 10.0
        while not Path(self.sock).exists():
            assert time.monotonic() < deadline, "no socket"
            time.sleep(0.05)

    def read_until(self, predicate, timeout=15.0):
        deadline = time.monotonic() + timeout
        while True:
            for i in range(self.cursor, len(self.lines)):
                if predicate(self.lines[i]):
                    self.cursor = i + 1
                    return self.lines[i]
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"timed out; saw {self.lines}")
            try:
                line = self.q.get(timeout=min(0.2, remaining))
            except queue.Empty:
                if self.proc.poll() is not None:
                    raise AssertionError(f"app exited: {self.proc.stderr.read().decode(errors='replace')}")
                continue
            if line is None:
                raise AssertionError(f"EOF; saw {self.lines}")
            self.lines.append(line)

    def count(self, prefix: str) -> int:
        # Drain whatever has arrived so far without blocking long.
        while True:
            try:
                line = self.q.get(timeout=0.05)
            except queue.Empty:
                break
            if line is None:
                break
            self.lines.append(line)
        return sum(1 for l in self.lines if l.startswith(prefix))

    def driver(self, req: dict) -> dict:
        proc = subprocess.run(
            [str(self.client), self.sock, "raw", json.dumps(req)],
            capture_output=True, text=True, timeout=10.0)
        if proc.returncode != 0:
            raise AssertionError(f"dagda-client failed: {proc.stdout!r} {proc.stderr!r}")
        return json.loads(proc.stdout.strip())

    def inspect(self) -> list:
        proc = subprocess.run(
            [str(self.client), self.sock, "inspect"],
            capture_output=True, text=True, timeout=10.0)
        resp = json.loads(proc.stdout)
        assert resp.get("ok") is True, resp
        return resp["elements"]

    def bounds(self, role=None, text=None):
        for e in self.inspect():
            if (role and e["role"] == role) or (text and e.get("text") == text):
                if e["bounds"]["width"] > 0:
                    return e["bounds"]
        raise AssertionError(f"no element role={role} text={text}")

    def control(self, cmd: str) -> None:
        self.proc.stdin.write((cmd + "\n").encode())
        self.proc.stdin.flush()
        line = self.read_until(lambda l: l.startswith("CONTROL_"), timeout=10.0)
        assert line.startswith("CONTROL_OK"), (cmd, line, self.lines)

    def close(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
            self.proc.wait(timeout=10.0)
        except Exception:
            self.proc.kill()
            self.proc.wait()


def check_driver_switch(binary: Path, client: Path, tmp: Path) -> None:
    state = tmp / "state-driver"
    state.mkdir()
    app = App(binary, client, clean_env(state), tmp, "driver")
    try:
        ap0 = app.driver({"op": "appearance"})
        assert ap0["palette_source"] == "none" and ap0["desktop_palette"] is None, ap0

        reply = app.driver({"op": "prefer", "desktop_palette": PALETTE_A})
        assert reply["changed"] is True and reply["palette_source"] == "omarchy", reply
        assert reply["desktop_palette"]["pane"] == "#f8ecd8ff", reply
        app.read_until(lambda l: l.startswith("APPEARANCE changed source=omarchy"))
        time.sleep(0.3)
        assert app.count("APPEARANCE changed") == 1, app.lines

        # The same switch again is not a second switch.
        reply2 = app.driver({"op": "prefer", "desktop_palette": PALETTE_A})
        assert reply2["changed"] is False, reply2
        time.sleep(0.3)
        assert app.count("APPEARANCE changed") == 1, app.lines

        # Open the menu and capture it: the popup paints the palette's
        # pane colour and its items the palette's text colour.
        title = app.bounds(text="Theme")
        app.control(f"click {title['x'] + title['width'] / 2} {title['y'] + title['height'] / 2}")
        shot = tmp / "menu.png"
        app.control(f"screenshot {shot}")
        w, h, px = decode_png_rgb(shot)

        def at(x, y):
            i = (int(y) * w + int(x)) * 3
            return tuple(px[i:i + 3])

        item = app.bounds(role="theme.ping")
        bg = at(item["x"] + item["width"] - 4, item["y"] + 2)
        assert bg == PANE_A, f"menu background {bg} != pane {PANE_A}"
        found_text = False
        for y in range(int(item["y"]) + 1, int(item["y"] + item["height"]) - 1):
            for x in range(int(item["x"]) + 1, int(item["x"] + item["width"]) - 1):
                if at(x, y) == TEXT_A:
                    found_text = True
                    break
            if found_text:
                break
        assert found_text, "menu item text colour not found in capture"
        app.control("key escape")
    finally:
        app.close()


def write_theme(state: Path, colors: str, generation: int) -> None:
    theme_dir = state / "omarchy" / "current" / "theme"
    theme_dir.mkdir(parents=True, exist_ok=True)
    (theme_dir / "colors.toml").write_text(colors, encoding="utf-8")
    (state / "omarchy" / "current" / "theme.generation").write_text(f"{generation}\n", encoding="utf-8")


def check_file_switch(binary: Path, client: Path, tmp: Path) -> None:
    state = tmp / "state-file"
    write_theme(state, COLORS_A, 1)
    app = App(binary, client, clean_env(state), tmp, "file")
    try:
        ap0 = app.driver({"op": "appearance"})
        assert ap0["palette_source"] == "omarchy", ap0
        assert ap0["desktop_palette"]["window"] == "#142620ff", ap0
        assert ap0["color_scheme"] == "dark", ap0

        write_theme(state, COLORS_B, 2)
        app.read_until(lambda l: l.startswith("APPEARANCE changed source=omarchy window=#f4f6faff"), timeout=20.0)
        time.sleep(0.5)
        assert app.count("APPEARANCE changed") == 1, app.lines
        ap1 = app.driver({"op": "appearance"})
        assert ap1["color_scheme"] == "light" and ap1["desktop_palette"]["window"] == "#f4f6faff", ap1
    finally:
        app.close()


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="dagda-desktop-palette-") as td:
        tmp = Path(td)
        binary = tmp / "desktop-palette"
        client = tmp / "dagda-client"
        subprocess.run(odin_cmd() + ["build", str(EXAMPLE_DIR), f"-collection:dagda={ROOT}", f"-out:{binary}"], check=True)
        subprocess.run(odin_cmd() + ["build", str(CLIENT_DIR), f"-collection:dagda={ROOT}", f"-out:{client}"], check=True)
        check_driver_switch(binary, client, tmp)
        check_file_switch(binary, client, tmp)
        print(f"OK desktop-palette e2e ({os.environ.get('SDL_VIDEODRIVER', 'dummy')})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
