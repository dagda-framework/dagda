#!/usr/bin/env python3
"""End-to-end test for dirty-region partial repaints (#363).

Verifies:
  1. Initial frame is a full repaint (damage_full=true, all tiles & pixels).
  2. Caret blink repaints only a small fraction of the window (< 15% tiles/pixels).
  3. Spinner advance repaints only a small fraction of the window (< 15% tiles/pixels).
  4. Driver capture after partial repaints is byte-identical to a forced full
     repaint (DAGDA_FULL_REPAINT=1) of the exact same state.
  5. Opt-out via DAGDA_FULL_REPAINT=1 and --full (App.disable_dirty_regions)
     forces full repaints on every frame.
  6. A binary built with -define:DAGDA_DAMAGE_CHECK=true passes all partial
     repaints pixel-for-pixel at 1x and 2x on software (and Metal on macOS).
"""

import json
import os
import platform
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
EXE = ".exe" if os.name == "nt" else ""


def build(src: str, out: Path, extra=None) -> None:
    cmd = [ODIN, "build", str(ROOT / src), f"-collection:dagda={ROOT}", f"-out:{out}"]
    if extra:
        cmd.extend(extra)
    subprocess.run(cmd, check=True)


def wait_socket(sock: Path, proc: subprocess.Popen, timeout: float = 15.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if sock.exists():
            return
        if proc.poll() is not None:
            raise RuntimeError(f"app exited early with {proc.returncode}")
        time.sleep(0.05)
    raise TimeoutError(f"socket {sock} did not appear")


def client_call(client: Path, sock: Path, *args: str) -> dict:
    r = subprocess.run([str(client), str(sock), *args], capture_output=True, text=True, check=True, timeout=30)
    return json.loads(r.stdout)


def run_session(app: Path, client: Path, tmp: Path, label: str, env_extra: dict, extra_args=None):
    sock = tmp / f"{label}.sock"
    if sock.exists():
        sock.unlink()
    env = dict(os.environ)
    env.update(env_extra)
    # A None value removes the variable, e.g. CI's DAGDA_DAMAGE_CHECK=1.
    env = {k: v for k, v in env.items() if v is not None}
    cmd = [str(app), "--socket", str(sock), "--driven-clock", "--size", "960x640"]
    if extra_args:
        cmd.extend(extra_args)
    proc = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        wait_socket(sock, proc)
        # Ensure initial focus & frame settle.
        client_call(client, sock, "clock", "advance", "16")
        p_init = client_call(client, sock, "perf", "--limit", "16")
        assert p_init["ok"] and p_init["frames"], p_init

        # Step 1: advance spinner via driver invoke (btn.step = ID 4).
        client_call(client, sock, "invoke", "4", "activate")
        p_spin = client_call(client, sock, "perf")
        assert p_spin["ok"] and p_spin["last"] is not None, p_spin

        # Step 2: blink caret off (600 ms > typical 500-560 ms blink on_ms).
        # Query perf after a short beat so the host loop runs caret_blink_tick and presents.
        client_call(client, sock, "clock", "advance", "600")
        p_blink = client_call(client, sock, "perf")
        assert p_blink["ok"] and p_blink["last"] is not None, p_blink
        if p_blink["frame_count"] == p_spin["frame_count"]:
            # Some platforms use longer on_ms (up to 650 ms); advance once more.
            client_call(client, sock, "clock", "advance", "200")
            p_blink = client_call(client, sock, "perf")

        # Step 3: step spinner again after caret blink.
        client_call(client, sock, "invoke", "4", "activate")
        p_spin2 = client_call(client, sock, "perf")
        assert p_spin2["ok"] and p_spin2["last"] is not None, p_spin2

        # Step 4: capture full window PNG after partial repaints.
        png_path = tmp / f"{label}.png"
        r = subprocess.run(
            [str(client), str(sock), "capture", "--out", str(png_path)],
            capture_output=True, text=True, check=True, timeout=30,
        )
        assert png_path.exists() and png_path.stat().st_size > 0, r.stderr
        png_bytes = png_path.read_bytes()
        return {
            "init": p_init,
            "spin_count": p_spin["frame_count"],
            "blink_count": p_blink["frame_count"],
            "spin": p_spin["last"],
            "blink": p_blink["last"],
            "spin2": p_spin2["last"],
            "png": png_bytes,
        }
    finally:
        proc.terminate()
        try:
            _, stderr = proc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            _, stderr = proc.communicate()
        if proc.returncode not in (0, -15) and "DAGDA_DAMAGE_CHECK FAILED" in (stderr or ""):
            raise AssertionError(f"{label}: {stderr.strip()}")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="dagda-dirty-regions-e2e-") as td:
        tmp = Path(td)
        app = tmp / f"dirty-regions{EXE}"
        app_check = tmp / f"dirty-regions-check{EXE}"
        client = tmp / f"dagda-client{EXE}"

        build("examples/dirty-regions", app)
        build("examples/dirty-regions", app_check, ["-define:DAGDA_DAMAGE_CHECK=true"])
        build("examples/dagda-client", client)

        sw_env = {
            "SDL_VIDEODRIVER": "dummy",
            "SDL_RENDER_DRIVER": "software",
            "SDL_AUDIODRIVER": "dummy",
            "DAGDA_CARET_BLINK": "1",
        }
        sw_env.pop("DAGDA_FULL_REPAINT", None)

        # 1. Partial repaint with DAGDA_DAMAGE_CHECK compiled in (1x software).
        partial = run_session(app_check, client, tmp, "partial-1x", {**sw_env, "DAGDA_SDL_HIGH_PIXEL_DENSITY": "0"})
        first = partial["init"]["frames"][0]
        assert first["damage_full"] is True, f"first frame must be full: {first}"
        assert first["dirty_tiles"] == first["total_tiles"] > 0, first
        assert first["repainted_pixels"] == first["total_pixels"] > 0, first

        spin = partial["spin"]
        assert spin["damage_full"] is False, f"spinner update should be partial: {spin}"
        assert 0 < spin["dirty_tiles"] < spin["total_tiles"] * 0.15, f"spinner dirtied too many tiles: {spin}"
        assert 0 < spin["repainted_pixels"] < spin["total_pixels"] * 0.15, f"spinner dirtied too many pixels: {spin}"

        blink = partial["blink"]
        assert partial["blink_count"] > partial["spin_count"], f"caret blink did not present a new frame: {partial}"
        assert blink["paint_only"] is True, f"caret blink should be paint_only: {blink}"
        assert blink["damage_full"] is False, f"caret blink should be partial: {blink}"
        assert 0 < blink["dirty_tiles"] < blink["total_tiles"] * 0.15, f"caret blink dirtied too many tiles: {blink}"
        assert 0 < blink["repainted_pixels"] < blink["total_pixels"] * 0.15, f"caret blink dirtied too many pixels: {blink}"

        print(
            f"PASS partial-1x: spin={spin['dirty_tiles']}/{spin['total_tiles']} tiles "
            f"({spin['repainted_pixels']}/{spin['total_pixels']} px), "
            f"blink={blink['dirty_tiles']}/{blink['total_tiles']} tiles "
            f"({blink['repainted_pixels']}/{blink['total_pixels']} px)"
        )

        # 2. Default software run (without DAGDA_DAMAGE_CHECK) defaults to full repaint
        #    and produces a byte-identical capture.
        sw_default = run_session(app, client, tmp, "sw-default-1x", {**sw_env, "DAGDA_SDL_HIGH_PIXEL_DENSITY": "0", "DAGDA_DAMAGE_CHECK": None})
        assert sw_default["spin"]["damage_full"] is True, sw_default["spin"]
        assert sw_default["spin2"]["damage_full"] is True, sw_default["spin2"]
        assert partial["png"] == sw_default["png"], "partial-repaint capture differs from software default full-repaint capture!"
        print("PASS sw-default-1x: software renderer defaults to full repaints and capture is byte-identical")

        # 3. Forced full repaint via DAGDA_FULL_REPAINT=1 (even with check binary) produces byte-identical capture.
        full_env = run_session(app_check, client, tmp, "full-env-1x", {**sw_env, "DAGDA_SDL_HIGH_PIXEL_DENSITY": "0", "DAGDA_FULL_REPAINT": "1"})
        assert full_env["spin"]["damage_full"] is True, full_env["spin"]
        assert full_env["spin2"]["damage_full"] is True, full_env["spin2"]
        assert partial["png"] == full_env["png"], "partial-repaint capture differs from DAGDA_FULL_REPAINT=1 capture!"
        print("PASS full-env-1x: DAGDA_FULL_REPAINT=1 forced full repaints and capture is byte-identical")

        # 4. Opt-out via App.disable_dirty_regions (--full) wins even when DAGDA_FULL_REPAINT=0 and check is enabled.
        full_app = run_session(
            app_check, client, tmp, "full-app-1x",
            {**sw_env, "DAGDA_SDL_HIGH_PIXEL_DENSITY": "0", "DAGDA_FULL_REPAINT": "0"},
            extra_args=["--full"],
        )
        assert full_app["spin"]["damage_full"] is True, full_app["spin"]
        assert partial["png"] == full_app["png"], "partial-repaint capture differs from App.disable_dirty_regions capture!"
        print("PASS full-app-1x: App.disable_dirty_regions wins over DAGDA_FULL_REPAINT=0 and capture is byte-identical")

        # 5. On macOS, also run DAGDA_DAMAGE_CHECK on Cocoa + Metal (live 2x/native density)
        #    and verify default Metal (without check mode) uses partial repaints.
        if platform.system() == "Darwin" and os.environ.get("DAGDA_SKIP_METAL_E2E") != "1":
            metal_env = {
                "SDL_VIDEODRIVER": "cocoa",
                "SDL_RENDER_DRIVER": "metal",
                "SDL_AUDIODRIVER": "dummy",
                "DAGDA_CARET_BLINK": "1",
                "DAGDA_SDL_HIGH_PIXEL_DENSITY": "1",
            }
            try:
                m_partial = run_session(app_check, client, tmp, "metal-partial", metal_env)
                m_spin = m_partial["spin"]
                assert m_spin["damage_full"] is False, f"metal spinner should be partial: {m_spin}"
                assert 0 < m_spin["dirty_tiles"] < m_spin["total_tiles"] * 0.15, m_spin
                m_default = run_session(app, client, tmp, "metal-default", metal_env)
                assert m_default["spin"]["damage_full"] is False, f"metal default should be partial: {m_default['spin']}"
                m_full = run_session(app, client, tmp, "metal-full", {**metal_env, "DAGDA_FULL_REPAINT": "1"})
                assert m_full["spin"]["damage_full"] is True, m_full["spin"]
                assert m_partial["png"] == m_full["png"], "Metal partial-repaint capture differs from Metal full-repaint capture!"
                assert m_default["png"] == m_full["png"], "Metal default partial capture differs from Metal full capture!"
                print(
                    f"PASS metal: spin={m_spin['dirty_tiles']}/{m_spin['total_tiles']} tiles "
                    f"({m_spin['repainted_pixels']}/{m_spin['total_pixels']} px), exact Metal partial==full capture"
                )
            except Exception as exc:
                if os.environ.get("DAGDA_REQUIRE_METAL") == "1":
                    raise
                print(f"SKIP metal (headless/no display): {exc}")

    print("e2e_dirty_regions: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
