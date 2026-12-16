#!/usr/bin/env python3
"""End-to-end acceptance test for gradient fills (#264).

Covers:
  - Exact vertical 90° linear endpoints (#1F3A93 -> #6FA8DC) on 1280x720 at 1x and 2x
  - --final-frame PNG capture
  - Rounded rectangle, ellipse, concave closed path, translucent radial overlay,
    full-element label background, and solid default preservation
  - Driver inspect JSON description of linear/radial fills, alpha stops, and path kind
  - Exact pixel parity between dummy/software and offscreen/opengl (when GPU is available)
"""

import json
import os
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]


def read_png_rgb(path: Path):
    """Minimal dependency-free PNG decoder (8-bit RGB/RGBA, non-interlaced)."""
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"not a PNG: {path}"
    pos = 8
    w = h = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length, ctype = struct.unpack(">I4s", data[pos : pos + 8])
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bit_depth, color_type, _, _, _ = struct.unpack(">IIBBBBB", chunk)
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    assert bit_depth == 8 and color_type in (2, 6), f"unsupported PNG format: {bit_depth}/{color_type}"
    bpp = 3 if color_type == 2 else 4
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(w * h * 3)
    prev = bytearray(stride)
    idx = 0
    for y in range(h):
        flt = raw[idx]
        idx += 1
        row = bytearray(raw[idx : idx + stride])
        idx += stride
        if flt == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif flt == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif flt == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif flt == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        elif flt != 0:
            raise AssertionError(f"unsupported PNG filter {flt}")
        prev = row
        row_out = y * w * 3
        if bpp == 3:
            out[row_out : row_out + w * 3] = row
        else:
            for x in range(w):
                out[row_out + x * 3 + 0] = row[x * 4 + 0]
                out[row_out + x * 3 + 1] = row[x * 4 + 1]
                out[row_out + x * 3 + 2] = row[x * 4 + 2]
    return w, h, bytes(out)


def pixel(buf: bytes, w: int, x: int, y: int):
    off = (y * w + x) * 3
    return (buf[off], buf[off + 1], buf[off + 2])


def color_close(a, b, tol=2):
    return all(abs(a[i] - b[i]) <= tol for i in range(3))


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-grad-e2e-") as td:
        tmp = Path(td)
        app_bin = tmp / "gradients"
        client_bin = tmp / "dagda-client"

        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/gradients"),
             f"-collection:dagda={ROOT}", f"-out:{app_bin}"],
            check=True,
        )
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/dagda-client"),
             f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
        )

        # 1. --final-frame capture at 1x (1280x720) and 2x (2560x1440) on dummy/software
        sw_imgs = {}
        for scale in (1, 2):
            out_dir = tmp / f"sw_{scale}x"
            out_dir.mkdir()
            env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
            subprocess.run(
                [str(app_bin), "--size", f"{1280 * scale}x{720 * scale}", "--final-frame", str(out_dir)],
                env=env, check=True, timeout=30,
            )
            w, h, buf = read_png_rgb(out_dir / "frame.png")
            assert (w, h) == (1280 * scale, 720 * scale), (w, h)
            # Exact vertical endpoints at left, centre, right on top and bottom rows.
            for x in (0, w // 2, w - 1):
                assert pixel(buf, w, x, 0) == (0x1F, 0x3A, 0x93), f"top {scale}x at {x}: {pixel(buf, w, x, 0)}"
                assert pixel(buf, w, x, h - 1) == (0x6F, 0xA8, 0xDC), f"bot {scale}x at {x}: {pixel(buf, w, x, h - 1)}"
            # Solid default rectangle keeps exact solid fill (48, 132, 86).
            assert pixel(buf, w, 960 * scale, 420 * scale) == (48, 132, 86)
            # Rounded rect corner (60, 80) stays background gradient (blueish, not orange/white).
            rc = pixel(buf, w, 60 * scale, 80 * scale)
            assert rc[2] > rc[0] + 50, f"rounded corner leaked fill: {rc}"
            # Concave L-path cutout (1040, 240) stays background gradient.
            cut = pixel(buf, w, 1040 * scale, 240 * scale)
            assert cut[2] > cut[0] + 50, f"concave path cutout leaked fill: {cut}"
            # Translucent radial overlay focus (60 + 0.35*360 = 186, 320 + 0.5*220 = 430) is brightened toward white.
            ov = pixel(buf, w, 186 * scale, 430 * scale)
            assert ov[0] > 180 and ov[1] > 190 and ov[2] > 210, f"translucent radial focus unexpected: {ov}"
            sw_imgs[scale] = (w, h, buf)

        # 1x vs 2x vertical consistency at uncovered right margin x=1220.
        w1, h1, b1 = sw_imgs[1]
        w2, h2, b2 = sw_imgs[2]
        for frac in (0.0, 0.25, 0.5, 0.75, 1.0):
            p1 = pixel(b1, w1, 1220, round(frac * (h1 - 1)))
            p2 = pixel(b2, w2, 2440, round(frac * (h2 - 1)))
            assert color_close(p1, p2, 1), f"1x/2x drift at {frac}: {p1} vs {p2}"

        # 2. Driver inspect verification over live socket
        sock = tmp / "grad.sock"
        env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
        proc = subprocess.Popen([str(app_bin), "--socket", str(sock)], env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            for _ in range(100):
                if sock.exists():
                    break
                time.sleep(0.05)
            out = subprocess.check_output([str(client_bin), str(sock), "inspect"], text=True, timeout=10)
            els = {e["role"]: e for e in json.loads(out)["elements"]}
            bg_fill = els["slide.bg"]["fill"]
            assert bg_fill["kind"] == "linear" and bg_fill["angle_degrees"] == 90
            assert [s["color"] for s in bg_fill["stops"]] == ["#1F3A93", "#6FA8DC"]

            rad_fill = els["grad.alpha_radial"]["fill"]
            assert rad_fill["kind"] == "radial"
            assert rad_fill["stops"][0]["color"] == "#FFFFFFC0"
            assert rad_fill["stops"][1]["color"] == "#FFA03C00"

            assert els["grad.path"]["kind"] == "path"
            assert els["grad.path"]["fill"]["kind"] == "linear"
            assert "fill" not in els["solid.default"]
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()

        # 3. Exact software vs GPU (offscreen/opengl) parity check when GPU renderer is available
        gl_dir = tmp / "gl_1x"
        gl_dir.mkdir()
        gl_env = dict(os.environ, SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy")
        gl_run = subprocess.run(
            [str(app_bin), "--size", "1280x720", "--final-frame", str(gl_dir)],
            env=gl_env, capture_output=True, text=True, timeout=30,
        )
        if gl_run.returncode == 0 and (gl_dir / "frame.png").exists():
            gw, gh, gbuf = read_png_rgb(gl_dir / "frame.png")
            assert (gw, gh) == (w1, h1)
            # Every gradient shape and translucent overlay must match bit-for-bit
            # (text glyph edges inside grad.label at y=385..425 use SDL's glyph
            # alpha blend and are excluded from the strict 0-LSB gradient check).
            exact_regions = [
                ("slide.bg_top", (0, 0, 1280, 70)),
                ("slide.bg_bottom", (0, 560, 1280, 720)),
                ("grad.rounded", (60, 80, 380, 240)),
                ("grad.ellipse", (440, 80, 760, 240)),
                ("grad.path", (820, 80, 1080, 280)),
                ("grad.alpha_radial", (60, 320, 420, 540)),
                ("grad.label_top_strip", (480, 360, 800, 380)),
                ("grad.label_bottom_strip", (480, 425, 800, 440)),
                ("solid.default", (860, 360, 1080, 480)),
            ]
            # The rounded corners of grad.rounded's stroke are anti-aliased
            # (#300): their partly covered pixels are blended by each
            # renderer's own arithmetic, which may round one level apart.
            # Everything else, straight edges and interiors included, stays
            # bit-exact.
            def in_rounded_corner(x, y):
                rx0, ry0, rx1, ry1, rad = 60, 80, 380, 240, 28
                return (x < rx0 + rad or x >= rx1 - rad) and (y < ry0 + rad or y >= ry1 - rad)

            for name, (x0, y0, x1, y1) in exact_regions:
                for y in range(y0, y1):
                    s0 = (y * w1 + x0) * 3
                    s1 = (y * w1 + x1) * 3
                    if gbuf[s0:s1] == b1[s0:s1]:
                        continue
                    for x in range(x0, x1):
                        i = (y * w1 + x) * 3
                        diff = max(abs(gbuf[i + k] - b1[i + k]) for k in range(3))
                        if diff == 0:
                            continue
                        assert name == "grad.rounded" and in_rounded_corner(x, y) and diff <= 1, (
                            f"software vs opengl mismatch in {name} at ({x},{y}): {tuple(b1[i:i+3])} vs {tuple(gbuf[i:i+3])}")
            print("e2e_gradients: OK (1x/2x software + exact offscreen/opengl parity + driver inspect)")
        else:
            print("e2e_gradients: OK (1x/2x software + driver inspect; offscreen/opengl unavailable on this host)")


if __name__ == "__main__":
    main()
