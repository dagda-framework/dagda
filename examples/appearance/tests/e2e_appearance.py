#!/usr/bin/env python3
"""End-to-end acceptance test for examples/appearance (#170 + #161 reduced motion).

Verifies across Linux (dummy/offscreen), macOS (dummy), and Windows (dummy):
- Headless --tree defaults deterministically to dark/normal/reduced_motion=false/1.00.
- Environment overrides (DAGDA_APPEARANCE_*, DAGDA_REDUCED_MOTION) apply deterministically.
- Live host responds to {"op":"appearance"} via dagda-client with real loaded font_path.
- Live --control-stdin `appearance ...` updates color_scheme, contrast, reduced_motion,
  text_scale, and accent, fires App.on_appearance, rebuilds the frame, and rejects
  malformed commands atomically.
"""

import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"
EXAMPLE_DIR = ROOT / "examples" / "appearance"
CLIENT_DIR = ROOT / "examples" / "dagda-client"

APPEARANCE_ENV_KEYS = (
    "DAGDA_APPEARANCE_SCHEME",
    "DAGDA_APPEARANCE_ACCENT",
    "DAGDA_APPEARANCE_TEXT_SCALE",
    "DAGDA_APPEARANCE_CONTRAST",
    "DAGDA_REDUCED_MOTION",
    "DAGDA_FONT_SYSTEM",
)


def odin_cmd() -> list[str]:
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        return ["odin"]
    return [str(ODIN_SH)]


def clean_env() -> dict[str, str]:
    env = os.environ.copy()
    for k in APPEARANCE_ENV_KEYS:
        env.pop(k, None)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env.setdefault("NO_AT_BRIDGE", "1")
    return env


def driver_call(client_bin: Path, sock_path: str, req: dict) -> dict:
    proc = subprocess.run(
        [str(client_bin), sock_path, "raw", json.dumps(req)],
        capture_output=True,
        text=True,
        timeout=5.0,
    )
    if proc.returncode != 0:
        raise AssertionError(f"dagda-client failed ({proc.returncode}): {proc.stdout!r} {proc.stderr!r}")
    return json.loads(proc.stdout.strip())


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


def read_until(proc, q: queue.Queue, predicate, timeout=10.0):
    lines = []
    deadline = time.monotonic() + timeout
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise AssertionError(f"Timed out waiting for line; saw {lines}")
        try:
            line = q.get(timeout=min(0.1, rem))
        except queue.Empty:
            if proc.poll() is not None:
                raise AssertionError(f"Exited early ({proc.returncode}): {proc.stderr.read().decode(errors='replace')}")
            continue
        if line is None:
            raise AssertionError(f"EOF before match; saw {lines}")
        lines.append(line)
        if predicate(line):
            return lines


def check_headless_tree(bin_path: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="dagda-appearance-tree-") as td:
        t1 = Path(td) / "default.json"
        t2 = Path(td) / "override.json"

        # 1. Default headless --tree is deterministic.
        r1 = subprocess.run([str(bin_path), "--tree", str(t1)], env=clean_env(), capture_output=True, text=True, timeout=15.0)
        if r1.returncode != 0:
            raise AssertionError(f"headless --tree failed ({r1.returncode}): {r1.stderr}")
        text1 = t1.read_text(encoding="utf-8")
        assert "Scheme: dark  |  Contrast: normal  |  Text scale: 1.00" in text1, text1
        assert "Reduced motion: false" in text1, text1

        # 2. Explicit env overrides apply cleanly in headless mode.
        env2 = clean_env()
        env2["DAGDA_APPEARANCE_SCHEME"] = "light"
        env2["DAGDA_APPEARANCE_CONTRAST"] = "high"
        env2["DAGDA_REDUCED_MOTION"] = "1"
        env2["DAGDA_APPEARANCE_TEXT_SCALE"] = "1.25"
        env2["DAGDA_APPEARANCE_ACCENT"] = "#ff5500"
        r2 = subprocess.run([str(bin_path), "--tree", str(t2)], env=env2, capture_output=True, text=True, timeout=15.0)
        if r2.returncode != 0:
            raise AssertionError(f"headless override --tree failed ({r2.returncode}): {r2.stderr}")
        text2 = t2.read_text(encoding="utf-8")
        assert "Scheme: light  |  Contrast: high  |  Text scale: 1.25" in text2, text2
        assert "Reduced motion: true" in text2, text2
        assert "Accent: #ff5500ff (os=true)" in text2, text2


def check_live_control_and_driver(bin_path: Path, client_bin: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="dagda-appearance-") as td:
        sock_path = str(Path(td) / "app.sock")
        env = clean_env()
        env["DAGDA_APPEARANCE_SCHEME"] = "dark"
        env["DAGDA_APPEARANCE_CONTRAST"] = "normal"
        env["DAGDA_REDUCED_MOTION"] = "0"
        env["DAGDA_APPEARANCE_TEXT_SCALE"] = "1.0"

        proc = subprocess.Popen(
            [str(bin_path), "--socket", sock_path, "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        try:
            q = start_reader(proc.stdout)
            boot_lines = read_until(proc, q, lambda l: l.startswith("Listening "))
            assert any(
                l.startswith("APPEARANCE event=initial scheme=dark contrast=normal reduced_motion=0 text_scale=1.00 pid=")
                for l in boot_lines
            ), boot_lines
            assert any(
                l.startswith("FONT path=") and "face_index=" in l and "family=" in l and "style=" in l and "postscript=" in l
                for l in boot_lines
            ), boot_lines

            # Initial driver appearance query
            ap0 = driver_call(client_bin, sock_path, {"op": "appearance"})
            assert ap0.get("ok") is True, ap0
            assert ap0["color_scheme"] == "dark", ap0
            assert ap0["contrast"] == "normal", ap0
            assert ap0["reduced_motion"] is False, ap0
            # The bundled Inter has a pseudo path; any other face is a real file.
            assert ap0["font_path"] == "dagda:bundled/InterVariable.ttf" or Path(ap0["font_path"]).exists(), ap0
            # The loaded face is named, and its source agrees with the path.
            assert ap0["font_family"] and ap0["font_style"], ap0
            assert ap0["font_source"] in ("bundled", "system", "default_paths", "env"), ap0
            assert (ap0["font_source"] == "bundled") == ap0["font_path"].startswith("dagda:bundled/"), ap0
            if ap0["font_source"] == "bundled":
                assert ap0["font_family"].startswith("Inter"), ap0

            # Live appearance update via --control-stdin
            proc.stdin.write(b"appearance scheme=light contrast=high reduced_motion=1 text_scale=1.5 accent=#22aa44\n")
            proc.stdin.flush()
            lines = read_until(proc, q, lambda l: l == "CONTROL_OK appearance")
            assert any("APPEARANCE event=changed scheme=light contrast=high reduced_motion=1 text_scale=1.50 pid=" in l for l in lines), lines

            ap1 = driver_call(client_bin, sock_path, {"op": "appearance"})
            assert ap1["color_scheme"] == "light", ap1
            assert ap1["contrast"] == "high", ap1
            assert ap1["reduced_motion"] is True, ap1
            assert abs(ap1["text_scale"] - 1.5) < 1e-4, ap1
            assert ap1["has_accent"] is True and ap1["accent"] == "#22aa44ff", ap1

            tree = driver_call(client_bin, sock_path, {"op": "tree"})
            tree_str = json.dumps(tree)
            assert "Scheme: light  |  Contrast: high  |  Text scale: 1.50" in tree_str, tree_str
            assert "Reduced motion: true" in tree_str, tree_str
            assert "Appearance changes: 1" in tree_str, tree_str

            # Toggle reduced_motion back off
            proc.stdin.write(b"appearance reduced_motion=0\n")
            proc.stdin.flush()
            lines2 = read_until(proc, q, lambda l: l == "CONTROL_OK appearance")
            assert any("APPEARANCE event=changed scheme=light contrast=high reduced_motion=0 text_scale=1.50 pid=" in l for l in lines2), lines2

            ap2 = driver_call(client_bin, sock_path, {"op": "appearance"})
            assert ap2["reduced_motion"] is False, ap2

            # Malformed command is rejected without mutating state
            proc.stdin.write(b"appearance scheme=dark bogus=1\n")
            proc.stdin.flush()
            read_until(proc, q, lambda l: l == "CONTROL_ERR invalid appearance")
            ap3 = driver_call(client_bin, sock_path, {"op": "appearance"})
            assert ap3["color_scheme"] == "light", ap3

            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            proc.wait(timeout=5.0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5.0)


def main() -> int:
    exe_suffix = ".exe" if os.name == "nt" else ""
    with tempfile.TemporaryDirectory(prefix="dagda-appearance-build-") as bd:
        bin_path = Path(bd) / f"appearance{exe_suffix}"
        client_bin = Path(bd) / f"dagda-client{exe_suffix}"

        subprocess.run(
            odin_cmd() + ["build", str(EXAMPLE_DIR), f"-collection:dagda={ROOT}", f"-out:{bin_path}"],
            check=True,
        )
        subprocess.run(
            odin_cmd() + ["build", str(CLIENT_DIR), f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
        )

        check_headless_tree(bin_path)
        check_live_control_and_driver(bin_path, client_bin)
        print(f"OK appearance e2e ({os.environ.get('SDL_VIDEODRIVER', 'dummy')})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
