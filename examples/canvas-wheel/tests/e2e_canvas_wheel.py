#!/usr/bin/env python3
"""End-to-end acceptance test for plain and Shift wheel over a zoomed canvas (#283).

Runs on the active SDL_VIDEODRIVER (dummy or offscreen) and exercises:
  - Driver wheel injection ({"op":"input","kind":"wheel",...}) with fractional deltas
  - Zoomed canvas coordinate mapping on a 2x zoomed slide
  - Shift+vertical wheel mapped once to horizontal pan
  - Shift+native horizontal wheel preserved without double-applying Shift
  - Flipped wheel direction normalisation
  - Ctrl/primary+wheel precedence to on_zoom
  - Scroll container precedence over on_wheel
  - Focused editable text field precedence over on_wheel
"""

import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]


def client_json(client_bin, sock, *args):
    out = subprocess.check_output([str(client_bin), str(sock), *args], text=True, timeout=10)
    return json.loads(out)


def wait_input_done(client_bin, sock, seq):
    for _ in range(100):
        about = client_json(client_bin, sock, "raw", '{"op":"about"}')
        if about.get("input_done", 0) >= seq:
            return
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for input_done >= {seq}")


def send_input(client_bin, sock, payload):
    rep = client_json(client_bin, sock, "raw", json.dumps(payload))
    assert rep.get("ok") is True, rep
    if rep.get("tracked"):
        wait_input_done(client_bin, sock, rep["seq"])
    return rep


def parse_status(client_bin, sock):
    els = client_json(client_bin, sock, "inspect", "pan.status")["elements"]
    text = els[0]["text"]
    m = re.match(
        r"zoom=([-\d.]+) pan=([-\d.]+),([-\d.]+) wheel=(\d+) zoom_n=(\d+) d=([-\d.]+),([-\d.]+) pt=([-\d.]+),([-\d.]+) mods=(\S+)",
        text,
    )
    assert m, f"unexpected status: {text!r}"
    return {
        "zoom": float(m.group(1)),
        "pan_x": float(m.group(2)),
        "pan_y": float(m.group(3)),
        "wheel": int(m.group(4)),
        "zoom_n": int(m.group(5)),
        "dx": float(m.group(6)),
        "dy": float(m.group(7)),
        "px": float(m.group(8)),
        "py": float(m.group(9)),
        "mods": m.group(10),
    }


def main():
    backend = os.environ.get("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-wheel-e2e-") as td:
        tmp = Path(td)
        app_bin = tmp / "canvas-wheel"
        client_bin = tmp / "dagda-client"

        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/canvas-wheel"),
             f"-collection:dagda={ROOT}", f"-out:{app_bin}"],
            check=True,
        )
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/dagda-client"),
             f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
        )

        sock = tmp / "wheel.sock"
        env = dict(os.environ, SDL_VIDEODRIVER=backend, SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
        proc = subprocess.Popen([str(app_bin), "--socket", str(sock)], env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            for _ in range(100):
                if sock.exists():
                    break
                time.sleep(0.05)

            # 1. Plain fractional wheel over zoomed canvas region (centre 380, 200 -> zoomed canvas 380, 200).
            send_input(client_bin, sock, {"op": "input", "kind": "wheel", "x": 380, "y": 200, "dx": 0.25, "dy": -0.5})
            st = parse_status(client_bin, sock)
            assert st["wheel"] == 1 and st["zoom_n"] == 0, st
            assert abs(st["dx"] - 0.25) < 0.01 and abs(st["dy"] - (-0.5)) < 0.01, st
            assert abs(st["pan_x"] - 6.0) < 0.1 and abs(st["pan_y"] - 12.0) < 0.1, st
            assert abs(st["px"] - 380.0) < 0.5 and abs(st["py"] - 200.0) < 0.5, st
            assert st["mods"] == "none", st

            # 2. Second wheel at same window point (380, 200) reports shifted zoomed canvas point (386, 212).
            send_input(client_bin, sock, {"op": "input", "kind": "wheel", "x": 380, "y": 200, "dy": -1.0, "modifiers": "shift"})
            st = parse_status(client_bin, sock)
            assert st["wheel"] == 2, st
            assert abs(st["dx"] - 1.0) < 0.01 and abs(st["dy"] - 0.0) < 0.01, st
            assert abs(st["px"] - 386.0) < 0.5 and abs(st["py"] - 212.0) < 0.5, st
            assert st["mods"] == "shift", st

            # 3. Shift + native horizontal wheel preserves dx without double-applying Shift.
            send_input(client_bin, sock, {"op": "input", "kind": "wheel", "x": 380, "y": 200, "dx": 0.75, "dy": 0.0, "modifiers": "shift"})
            st = parse_status(client_bin, sock)
            assert st["wheel"] == 3, st
            assert abs(st["dx"] - 0.75) < 0.01 and abs(st["dy"] - 0.0) < 0.01, st
            assert st["mods"] == "shift", st

            # 4. Flipped direction normalises both axes.
            send_input(client_bin, sock, {"op": "input", "kind": "wheel", "x": 380, "y": 200, "dy": 1.0, "flipped": True})
            st = parse_status(client_bin, sock)
            assert st["wheel"] == 4 and abs(st["dy"] - (-1.0)) < 0.01, st

            # 5. Primary+wheel routes to on_zoom (does not increment wheel count).
            send_input(client_bin, sock, {"op": "input", "kind": "wheel", "x": 380, "y": 200, "dy": 1.0, "modifiers": "primary"})
            st = parse_status(client_bin, sock)
            assert st["zoom_n"] == 1 and st["wheel"] == 4 and st["zoom"] > 2.0, st

            # 6. Plain wheel over sidebar scroll container (50, 120) is consumed by scroll container.
            send_input(client_bin, sock, {"op": "input", "kind": "wheel", "x": 50, "y": 120, "dy": -1.0})
            st = parse_status(client_bin, sock)
            assert st["wheel"] == 4, st

            # 7. Focus editable slide.title, then wheel over it (consumed) vs outside it (reaches on_wheel).
            title = client_json(client_bin, sock, "inspect", "slide.title")["elements"][0]["bounds"]
            tx = title["x"] + title["width"] * 0.5
            ty = title["y"] + title["height"] * 0.5
            send_input(client_bin, sock, {"op": "input", "kind": "click", "x": tx, "y": ty})
            send_input(client_bin, sock, {"op": "input", "kind": "wheel", "x": tx, "y": ty, "dy": -1.0})
            st = parse_status(client_bin, sock)
            assert st["wheel"] == 4, f"focused field should consume wheel: {st}"

            # Outside the focused field (bottom-right of zoomed canvas) still pans.
            send_input(client_bin, sock, {"op": "input", "kind": "wheel", "x": 580, "y": 320, "dy": -0.5})
            st = parse_status(client_bin, sock)
            assert st["wheel"] == 5, st

            print(f"e2e_canvas_wheel ({backend}): OK")
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()


if __name__ == "__main__":
    main()
