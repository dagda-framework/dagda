#!/usr/bin/env python3
"""End-to-end acceptance test for examples/window-materials (#439).

Verifies:
- Deterministic --snap PNGs in both dark and light schemes (byte-identical across repeats).
- Headless --snap / --tree falls back cleanly to opaque tokens (alpha 255, active=none).
- Live driver `window-info` and `appearance` ops report `material_requested`,
  `material_active`, `transparent`, `reduce_transparency`, and `material_regions`.
- Live material switching through the UI updates `material_requested` in `window-info`.
- Driver `prefer {"reduce_transparency": true/false}` toggles reduce_transparency live
  and updates both `window-info` and `appearance` (and UI status text).
"""

import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"
EXAMPLE_DIR = ROOT / "examples" / "window-materials"
CLIENT_DIR = ROOT / "examples" / "dagda-client"

ENV_KEYS = (
    "DAGDA_APPEARANCE_SCHEME",
    "DAGDA_APPEARANCE_CONTRAST",
    "DAGDA_REDUCE_TRANSPARENCY",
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
    for k in ENV_KEYS:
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


def wait_for_socket(sock_path: Path, proc: subprocess.Popen, timeout: float = 10.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if sock_path.exists():
            return
        if proc.poll() is not None:
            out, err = proc.communicate(timeout=2.0)
            raise AssertionError(f"App exited early ({proc.returncode}): stdout={out!r} stderr={err!r}")
        time.sleep(0.05)
    raise AssertionError(f"Timed out waiting for socket {sock_path}")


def check_deterministic_snaps(bin_path: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="dagda-wm-snap-") as td:
        td_path = Path(td)
        dark1 = td_path / "dark1.png"
        dark2 = td_path / "dark2.png"
        dark_tree = td_path / "dark.json"
        light1 = td_path / "light1.png"
        light2 = td_path / "light2.png"
        light_tree = td_path / "light.json"

        env_dark = clean_env()
        env_dark["DAGDA_APPEARANCE_SCHEME"] = "dark"
        subprocess.run([str(bin_path), "--snap", str(dark1), "--tree", str(dark_tree)], env=env_dark, check=True, timeout=20.0)
        subprocess.run([str(bin_path), "--snap", str(dark2)], env=env_dark, check=True, timeout=20.0)

        d1_bytes = dark1.read_bytes()
        d2_bytes = dark2.read_bytes()
        assert len(d1_bytes) > 1000 and d1_bytes[:8] == b"\x89PNG\r\n\x1a\n", "invalid dark PNG"
        assert d1_bytes == d2_bytes, "dark --snap PNG must be byte-identical across runs"

        dark_json = dark_tree.read_text(encoding="utf-8")
        assert "Requested: mica  |  Active: none  |  Transparent: false" in dark_json, dark_json
        assert "alpha 255" in dark_json, dark_json

        env_light = clean_env()
        env_light["DAGDA_APPEARANCE_SCHEME"] = "light"
        subprocess.run([str(bin_path), "--snap", str(light1), "--tree", str(light_tree)], env=env_light, check=True, timeout=20.0)
        subprocess.run([str(bin_path), "--snap", str(light2)], env=env_light, check=True, timeout=20.0)

        l1_bytes = light1.read_bytes()
        l2_bytes = light2.read_bytes()
        assert len(l1_bytes) > 1000 and l1_bytes[:8] == b"\x89PNG\r\n\x1a\n", "invalid light PNG"
        assert l1_bytes == l2_bytes, "light --snap PNG must be byte-identical across runs"
        assert d1_bytes != l1_bytes, "light and dark snapshots must differ visually"

        light_json = light_tree.read_text(encoding="utf-8")
        assert "Theme: light" in light_json, light_json
        assert "Requested: mica  |  Active: none  |  Transparent: false" in light_json, light_json


def check_live_driver(bin_path: Path, client_bin: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="dagda-wm-live-") as td:
        sock_path = Path(td) / "wm.sock"
        env = clean_env()
        env["DAGDA_APPEARANCE_SCHEME"] = "dark"
        env["DAGDA_REDUCE_TRANSPARENCY"] = "0"

        proc = subprocess.Popen(
            [str(bin_path), "--socket", str(sock_path)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        try:
            wait_for_socket(sock_path, proc)

            # 1. Initial window-info & appearance reporting.
            wi0 = driver_call(client_bin, str(sock_path), {"op": "window-info"})
            assert wi0.get("ok") is True, wi0
            assert wi0["material_requested"] == "mica", wi0
            assert wi0["material_active"] == "none", wi0
            assert wi0["transparent"] is False, wi0
            assert wi0["reduce_transparency"] is False, wi0
            assert len(wi0.get("material_regions", [])) == 1, wi0
            assert wi0["material_regions"][0]["material"] == "sidebar", wi0

            ap0 = driver_call(client_bin, str(sock_path), {"op": "appearance"})
            assert ap0.get("ok") is True, ap0
            assert ap0["reduce_transparency"] is False, ap0
            assert ap0["material_requested"] == "mica", ap0
            assert ap0["material_active"] == "none", ap0
            assert ap0["transparent"] is False, ap0

            # 2. Switch requested material live via button invoke (Acrylic = ID 42).
            inv = driver_call(client_bin, str(sock_path), {"op": "invoke", "id": 42, "action": "activate"})
            assert inv.get("ok") is True, inv

            wi1 = driver_call(client_bin, str(sock_path), {"op": "window-info"})
            assert wi1["material_requested"] == "acrylic", wi1
            assert wi1["material_active"] == "none", wi1
            ap1 = driver_call(client_bin, str(sock_path), {"op": "appearance"})
            assert ap1["material_requested"] == "acrylic", ap1

            # 3. Toggle reduce_transparency via driver prefer op.
            pref_on = driver_call(client_bin, str(sock_path), {"op": "prefer", "reduce_transparency": True})
            assert pref_on.get("ok") is True, pref_on
            assert pref_on["reduce_transparency"] is True, pref_on
            assert pref_on["material_active"] == "none", pref_on
            assert pref_on["transparent"] is False, pref_on

            wi2 = driver_call(client_bin, str(sock_path), {"op": "window-info"})
            assert wi2["reduce_transparency"] is True, wi2
            assert wi2["material_active"] == "none", wi2
            assert wi2["transparent"] is False, wi2

            tree_on = json.dumps(driver_call(client_bin, str(sock_path), {"op": "tree"}))
            assert "Reduce transparency: true" in tree_on, tree_on
            assert "reduce_transparency enabled -> readable opaque fallback" in tree_on, tree_on

            # 4. Toggle reduce_transparency back off and switch scheme to light.
            pref_off = driver_call(client_bin, str(sock_path), {"op": "prefer", "reduce_transparency": False, "scheme": "light"})
            assert pref_off.get("ok") is True, pref_off
            assert pref_off["reduce_transparency"] is False, pref_off
            assert pref_off["color_scheme"] == "light", pref_off

            wi3 = driver_call(client_bin, str(sock_path), {"op": "window-info"})
            assert wi3["reduce_transparency"] is False, wi3

            # 5. Switch to Opaque (.None = ID 46) clears sidebar material region too.
            inv_none = driver_call(client_bin, str(sock_path), {"op": "invoke", "id": 46, "action": "activate"})
            assert inv_none.get("ok") is True, inv_none
            wi4 = driver_call(client_bin, str(sock_path), {"op": "window-info"})
            assert wi4["material_requested"] == "none", wi4
            assert len(wi4.get("material_regions", [])) == 0, wi4
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5.0)


def main() -> int:
    exe_suffix = ".exe" if os.name == "nt" else ""
    with tempfile.TemporaryDirectory(prefix="dagda-wm-build-") as bd:
        bin_path = Path(bd) / f"window-materials{exe_suffix}"
        client_bin = Path(bd) / f"dagda-client{exe_suffix}"

        subprocess.run(
            odin_cmd() + ["build", str(EXAMPLE_DIR), f"-collection:dagda={ROOT}", f"-out:{bin_path}"],
            check=True,
        )
        subprocess.run(
            odin_cmd() + ["build", str(CLIENT_DIR), f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
        )

        check_deterministic_snaps(bin_path)
        check_live_driver(bin_path, client_bin)
        print(f"OK window-materials e2e ({os.environ.get('SDL_VIDEODRIVER', 'dummy')})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
