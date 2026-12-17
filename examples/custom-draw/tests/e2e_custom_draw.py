"""Drive a chart by role and sample its element capture at two canvas scales."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import decode_png_rgb, run_client


def check(binary, client, tmp, scale):
    sock = tmp / "chart.sock"
    proc = subprocess.Popen([binary, "--socket", sock, "--size", f"{240*scale}x{160*scale}"])
    try:
        deadline = time.monotonic() + 10
        while not sock.exists():
            assert proc.poll() is None and time.monotonic() < deadline
            time.sleep(0.02)

        def request(*args):
            rc, reply = run_client(client, sock, *args)
            assert rc == 0 and reply["ok"], reply
            return reply

        el, = request("inspect", "chart.samples")["elements"]
        assert el["kind"] == "custom" and el["actions"] == ["activate"]
        ident = str(el["id"])
        assert request("hit-test", str(45*scale), str(84*scale))["id"] == el["id"]
        drawn, = request("tree")["elements"]
        assert drawn["drawn"] == el["bounds"]
        for active in (False, True):
            capture = tmp / "chart.png"
            reply = request("capture", ident, "--out", str(capture))
            w, h, rgb = decode_png_rgb(capture)
            assert (w, h) == (reply["width"], reply["height"])
            def block(x, y, expected):
                for j in range(3):
                    for i in range(3):
                        k = 3*((int(y*h/120)+j)*w+int(x*w/200)+i)
                        assert tuple(rgb[k:k+3]) == expected, (x, y, rgb[k:k+3], expected)
            block(0, 0, (26, 31, 42))  # rounded clip
            block(8, 40, (24, 40, 58))
            block(22, 64, (70, 201, 166) if active else (24, 40, 58))
            if not active:
                request("invoke", ident, "activate")
    finally:
        if proc.poll() is None:
            proc.terminate()
        assert proc.wait(timeout=5) == 0


if __name__ == "__main__":
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="chart-", dir="/tmp") as tmp:
        for scale in (1, 2):
            check(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(tmp), scale)
    print("PASS chart driver, damage, rounded clip and changed pixels at 1x and 2x")
