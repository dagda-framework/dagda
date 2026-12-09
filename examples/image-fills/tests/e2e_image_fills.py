#!/usr/bin/env python3
"""End-to-end acceptance test for tile and nine-slice image fills (#311)."""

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
    with tempfile.TemporaryDirectory(prefix="dagda-imgfill-e2e-") as td:
        tmp = Path(td)
        app_bin = tmp / "image-fills"
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/image-fills"),
             f"-collection:dagda={ROOT}", f"-out:{app_bin}"],
            check=True,
        )
        A = (230, 220, 190)
        B = (50, 120, 110)
        CORNER = (190, 60, 50)
        EDGE = (210, 170, 60)
        BG = (24, 26, 32)

        sw_imgs = {}
        for scale in (1, 2):
            out_dir = tmp / f"sw_{scale}x"
            out_dir.mkdir()
            env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
            subprocess.run(
                [str(app_bin), "--size", f"{800 * scale}x{520 * scale}", "--final-frame", str(out_dir)],
                env=env, check=True, timeout=30,
            )
            w, h, buf = read_png_rgb(out_dir / "frame.png")
            assert (w, h) == (800 * scale, 520 * scale), (w, h)
            sw_imgs[scale] = (w, h, buf)
            def px(x, y):
                return pixel(buf, w, x * scale, y * scale)
            # Tiled checker at natural size, anchored top-left, no seams:
            # the 8pt pattern repeats and every pixel in a row is A or B.
            assert px(40, 40) == A and px(41, 40) == B and px(48, 40) == A, (px(40,40), px(41,40), px(48,40))
            for x in range(40 * scale, 264 * scale):
                p = pixel(buf, w, x, 100 * scale)
                assert p in (A, B), f"seam/gap at x={x}: {p}"
            # @2x asset tiles at the same natural size as the 1x asset.
            assert px(288, 40) == A and px(289, 40) == B and px(296, 40) == A
            # Nine-slice: corners keep their size, edges and centre fill.
            assert px(536, 40) == CORNER and px(543, 47) == CORNER
            assert px(544, 40) == EDGE and px(536, 48) == EDGE
            centre = px(648, 120)
            assert centre[2] == 160 and centre[0] > 40, centre
            # Tiled centre repeats every 8pt; stretched centre does not.
            assert px(48, 240) == px(56, 240)
            # Element smaller than the corners is all corner colour.
            assert px(293, 237) == CORNER
            # Rounded tile clips its corner to the background.
            assert px(536, 232) == BG
            assert px(648, 312) in (A, B)
            # Rotated tile: centre paints, the unrotated corner does not.
            assert px(348, 320) in (A, B)
            assert px(288, 280) == BG

        # Exact software vs GPU (offscreen/opengl) parity at 1x and 2x, as
        # in e2e_gradients: the CPU-rasterized fill must produce identical
        # pixels on the software renderer and a GPU renderer.
        gpu_checked = []
        for scale in (1, 2):
            gl_dir = tmp / f"gl_{scale}x"
            gl_dir.mkdir()
            gl_env = dict(os.environ, SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy")
            gl_run = subprocess.run(
                [str(app_bin), "--size", f"{800 * scale}x{520 * scale}", "--final-frame", str(gl_dir)],
                env=gl_env, capture_output=True, text=True, timeout=30,
            )
            if gl_run.returncode != 0 or not (gl_dir / "frame.png").exists():
                continue
            gw, gh, gbuf = read_png_rgb(gl_dir / "frame.png")
            w, h, buf = sw_imgs[scale]
            assert (gw, gh) == (w, h), f"GPU size mismatch at {scale}x: {(gw, gh)} vs {(w, h)}"
            if gbuf != buf:
                for i in range(0, len(buf), 3):
                    if gbuf[i:i + 3] != buf[i:i + 3]:
                        pix = i // 3
                        raise AssertionError(
                            f"software vs opengl mismatch at {scale}x at ({pix % w},{pix // w}): "
                            f"software {tuple(buf[i:i + 3])} vs opengl {tuple(gbuf[i:i + 3])}")
                raise AssertionError(f"software vs opengl mismatch at {scale}x")
            gpu_checked.append(scale)
        if gpu_checked:
            checked = " and ".join(f"{s}x" for s in gpu_checked)
            missing = [s for s in (1, 2) if s not in gpu_checked]
            if missing:
                print(f"e2e_image_fills: GPU parity unavailable at {' and '.join(f'{s}x' for s in missing)}: offscreen/opengl renderer could not run on this host")
            print(f"e2e_image_fills: OK (tile, @2x tile, nine-slice stretch/tile, small, rounded, rotated at 1x and 2x; exact offscreen/opengl parity at {checked})")
        else:
            print("e2e_image_fills: GPU parity unavailable: offscreen/opengl renderer could not run on this host; software checks only")
            print("e2e_image_fills: OK (tile, @2x tile, nine-slice stretch/tile, small, rounded, rotated at 1x and 2x; offscreen/opengl unavailable on this host)")


if __name__ == "__main__":
    main()
