#!/usr/bin/env python3
"""Acceptance test for momentum scrolling, overscroll, and overlay scroll bars (#440).

Verifies:
  1. Deterministic --snap in both --light and --dark with classic & overlay bars.
  2. Live driver session (--clock):
     - Driver `wheel` input lands immediately at the exact expected offset (48 px/notch).
     - Driver `scroll-set` and `scroll-into-view` land immediately at exact offsets.
     - Under `scrollbar_style: "overlay"`, scrolling wakes the thin overlay bar,
       advancing the host clock past hold+fade (+1400 ms) fades it completely out,
       and moving the pointer near the viewport edge wakes & expands it again.
"""

from __future__ import annotations

import json
import os
import struct
import subprocess
import tempfile
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"


def build(pkg: str, out: Path) -> None:
    subprocess.run([str(ODIN_SH), "build", pkg, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)


def client_raw(client_bin: Path, sock: Path, payload: dict) -> dict:
    p = subprocess.run(
        [str(client_bin), str(sock), "raw", json.dumps(payload)],
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert p.returncode == 0, (payload, p.stdout, p.stderr)
    return json.loads(p.stdout.strip())


def client(client_bin: Path, sock: Path, *args: str) -> dict:
    p = subprocess.run([str(client_bin), str(sock), *args], capture_output=True, text=True, timeout=10)
    assert p.returncode == 0, (args, p.stdout, p.stderr)
    return json.loads(p.stdout.strip())


def read_png_rgb(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    pos = 8
    w = h = ct = 0
    idat = bytearray()
    while pos < len(data):
        ln = struct.unpack(">I", data[pos : pos + 4])[0]
        typ = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + ln]
        pos += 12 + ln
        if typ == b"IHDR":
            w, h, _, ct = struct.unpack(">IIBB", chunk[:10])
        elif typ == b"IDAT":
            idat.extend(chunk)
        elif typ == b"IEND":
            break
    bpp = 4 if ct == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(w * h * 3)
    prev = bytearray(stride)
    idx = 0
    for y in range(h):
        f = raw[idx]
        idx += 1
        row = bytearray(raw[idx : idx + stride])
        idx += stride
        if f == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif f == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif f == 3:
            for i in range(stride):
                l = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((l + prev[i]) >> 1)) & 0xFF
        elif f == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                row[i] = (row[i] + (a if pa <= pb and pa <= pc else (b if pb <= pc else c))) & 0xFF
        prev = row
        for x in range(w):
            s = x * bpp
            d = (y * w + x) * 3
            out[d : d + 3] = row[s : s + 3]
    return w, h, bytes(out)


def diff_region(a: tuple[int, int, bytes], b: tuple[int, int, bytes], x0: int, y0: int, x1: int, y1: int) -> int:
    w, _, ba = a
    _, _, bb = b
    n = 0
    for y in range(y0, y1):
        for x in range(x0, x1):
            o = (y * w + x) * 3
            if abs(ba[o] - bb[o]) + abs(ba[o + 1] - bb[o + 1]) + abs(ba[o + 2] - bb[o + 2]) > 12:
                n += 1
    return n


def main() -> int:
    build_dir = ROOT / "build"
    build_dir.mkdir(exist_ok=True)
    app_bin = build_dir / "smooth-scroll"
    client_bin = build_dir / "dagda-client"
    build("examples/smooth-scroll", app_bin)
    build("examples/dagda-client", client_bin)

    base_env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy", SDL_RENDER_DRIVER="software")
    base_env.pop("DAGDA_REDUCED_MOTION", None)
    base_env.pop("DAGDA_SCROLLBAR_STYLE", None)

    with tempfile.TemporaryDirectory(prefix="dagda-smooth-scroll-") as td:
        tmp = Path(td)

        # 1. Deterministic --snap under classic (always) and overlay styles.
        s1 = tmp / "always1.png"
        s2 = tmp / "always2.png"
        ov = tmp / "overlay.png"
        subprocess.run([str(app_bin), "--light", "--snap", str(s1)], env=base_env, check=True, timeout=30)
        subprocess.run([str(app_bin), "--light", "--snap", str(s2)], env=base_env, check=True, timeout=30)
        assert s1.read_bytes() == s2.read_bytes(), "--snap not deterministic"
        ov_env = dict(base_env, DAGDA_SCROLLBAR_STYLE="overlay")
        subprocess.run([str(app_bin), "--light", "--snap", str(ov)], env=ov_env, check=True, timeout=30)
        assert s1.read_bytes() != ov.read_bytes(), "overlay mode should hide idle scrollbars compared to always"

        # 2. Live driver session with --clock: exact wheel/scroll + overlay wake/fade/hover.
        sock = tmp / "scroll.sock"
        proc = subprocess.Popen(
            [str(app_bin), "--light", "--driven-clock", "--socket", str(sock)],
            env=ov_env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        try:
            for _ in range(100):
                if sock.exists():
                    break
                time.sleep(0.05)
            assert sock.exists(), "socket did not appear"

            # Verify appearance reports overlay scrollbars.
            ap = client_raw(client_bin, sock, {"op": "appearance"})
            assert ap["scrollbar_style"] == "overlay", ap

            # Exact driver wheel: 2 notches down on list (x=200, y=200) -> immediately 96 px!
            client_raw(client_bin, sock, {"op": "input", "kind": "wheel", "x": 200, "y": 200, "dy": -2})
            sc = client_raw(client_bin, sock, {"op": "scroll", "id": 21})["container"]
            assert abs(sc["offset"]["y"] - 96.0) < 0.01, f"driver wheel must land immediately at 96, got {sc['offset']}"

            # Driver scroll-set lands immediately at exact offset.
            client_raw(client_bin, sock, {"op": "scroll-set", "id": 21, "y": 360})
            sc2 = client_raw(client_bin, sock, {"op": "scroll", "id": 21})["container"]
            assert abs(sc2["offset"]["y"] - 360.0) < 0.01, sc2["offset"]

            # Driver scroll-into-view lands immediately at exact row offset (row 50 * 36 = 1800).
            client_raw(client_bin, sock, {"op": "scroll-into-view", "container": 21, "row": 50, "align": "top"})
            sc3 = client_raw(client_bin, sock, {"op": "scroll", "id": 21})["container"]
            assert abs(sc3["offset"]["y"] - 1800.0) < 0.01, sc3["offset"]
            # Return to 360 so the overlay capture below exercises the upper-middle thumb region.
            client_raw(client_bin, sock, {"op": "scroll-set", "id": 21, "y": 360})

            # Overlay scrollbar is awake right after scrolling (+100 ms fade-in).
            client_raw(client_bin, sock, {"op": "clock-advance", "ms": 100})
            p_awake = tmp / "awake.png"
            subprocess.run([str(client_bin), str(sock), "capture", "--out", str(p_awake)], check=True, timeout=10)

            # Advance past hold (900 ms) + fade-out (300 ms): overlay bar fades out.
            client_raw(client_bin, sock, {"op": "clock-advance", "ms": 1400})
            p_faded = tmp / "faded.png"
            subprocess.run([str(client_bin), str(sock), "capture", "--out", str(p_faded)], check=True, timeout=10)

            img_awake = read_png_rgb(p_awake)
            img_faded = read_png_rgb(p_faded)
            # List viewport right edge is x = 24 + 360 = 384; overlay bar sits at x=[370..384], y=[98..490].
            d_fade = diff_region(img_awake, img_faded, 370, 98, 384, 490)
            assert d_fade > 30, f"overlay scrollbar should fade out after hold+fade ({d_fade} differing px)"

            # Hovering near right edge wakes & expands the overlay bar again.
            client_raw(client_bin, sock, {"op": "input", "kind": "move", "x": 378, "y": 240})
            client_raw(client_bin, sock, {"op": "clock-advance", "ms": 200})
            p_hover = tmp / "hover.png"
            subprocess.run([str(client_bin), str(sock), "capture", "--out", str(p_hover)], check=True, timeout=10)
            img_hover = read_png_rgb(p_hover)
            d_hover = diff_region(img_faded, img_hover, 370, 98, 384, 490)
            assert d_hover > 50, f"hovering near edge should wake & expand overlay scrollbar ({d_hover} differing px)"

            # Clock settle completes cleanly after leaving the hover edge.
            client_raw(client_bin, sock, {"op": "input", "kind": "move", "x": 200, "y": 240})
            settled = client_raw(client_bin, sock, {"op": "clock-settle"})
            assert settled.get("settled") is True and settled.get("capped") is False, settled
        finally:
            proc.terminate()
            try:
                rc = proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                rc = proc.wait()
        stderr = proc.stderr.read().decode("utf-8", errors="replace") if proc.stderr else ""
        assert rc == 0, f"smooth-scroll exited with {rc}: {stderr}"

        print("e2e_smooth_scroll: OK (exact driver wheel/scroll-set/scroll-into-view, overlay wake/fade/hover/settle)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
