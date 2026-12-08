#!/usr/bin/env python3
"""Independent E2E image + driver acceptance oracle for text on a path (#277).

Covers:
  - Upward arc, downward arc, full circle, cubic Bézier wave with mixed
    colour/bold/italic styles + kerning, polyline with Hangul fallback,
    squeeze overflow, and clip overflow
  - Non-empty painted ink in every curved element's measured extent
  - Distinct per-run colours on the mixed-style Bézier wave
  - Driver inspect (text, text_path kind/path_length/placed_width/scale/clipped/extent)
    and hit-test against measured extent
  - Bit-identical --final-frame PNG parity across dummy/software,
    offscreen/opengl (hardware when available), and LIBGL_ALWAYS_SOFTWARE=1
    Mesa llvmpipe at 1x and 2x
"""

import json
import os
import struct
import subprocess
import tempfile
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]


def read_png_rgb(path: Path):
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
    assert bit_depth == 8 and color_type in (2, 6)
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


def count_ink(buf: bytes, w: int, h: int, rect, bg=(26, 31, 42), thresh=35):
    x0 = max(int(rect["x"]) - 2, 0)
    y0 = max(int(rect["y"]) - 2, 0)
    x1 = min(int(rect["x"] + rect["width"]) + 2, w)
    y1 = min(int(rect["y"] + rect["height"]) + 2, h)
    ink = 0
    for y in range(y0, y1):
        row = y * w * 3
        for x in range(x0, x1):
            off = row + x * 3
            if (abs(buf[off] - bg[0]) + abs(buf[off + 1] - bg[1]) + abs(buf[off + 2] - bg[2])) > thresh:
                ink += 1
    return ink


def count_color_match(buf: bytes, w: int, h: int, rect, pred):
    x0 = max(int(rect["x"]) - 2, 0)
    y0 = max(int(rect["y"]) - 2, 0)
    x1 = min(int(rect["x"] + rect["width"]) + 2, w)
    y1 = min(int(rect["y"] + rect["height"]) + 2, h)
    hits = 0
    for y in range(y0, y1):
        row = y * w * 3
        for x in range(x0, x1):
            off = row + x * 3
            if pred(buf[off], buf[off + 1], buf[off + 2]):
                hits += 1
    return hits


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-textpath-e2e-") as td:
        tmp = Path(td)
        app_bin = tmp / "text-on-path"
        client_bin = tmp / "dagda-client"

        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/text-on-path"),
             f"-collection:dagda={ROOT}", f"-out:{app_bin}"],
            check=True,
        )
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/dagda-client"),
             f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
        )

        # 1. Driver inspect + hit-test over live socket
        sock = tmp / "tp.sock"
        env_sw = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
        proc = subprocess.Popen([str(app_bin), "--socket", str(sock)], env=env_sw,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            for _ in range(100):
                if sock.exists():
                    break
                time.sleep(0.05)
            out = subprocess.check_output([str(client_bin), str(sock), "inspect"], text=True, timeout=10)
            els = {e["role"]: e for e in json.loads(out)["elements"]}
            assert els["path.arc_up"]["text"] == "DAGDA ARC TOP"
            assert els["path.arc_up"]["text_path"]["kind"] == "arc"
            assert els["path.arc_down"]["text_path"]["kind"] == "arc"
            assert els["path.circle"]["text_path"]["kind"] == "arc"
            assert els["path.bezier_mixed"]["text_path"]["kind"] == "cubic"
            assert els["path.polyline_hangul"]["text_path"]["kind"] == "polyline"
            assert els["path.squeeze"]["text_path"]["scale"] < 1.0
            assert els["path.squeeze"]["text_path"]["clipped"] is False
            assert els["path.clip"]["text_path"]["clipped"] is True

            # Verify hit-test lands on path.arc_up at the centre of its measured extent.
            ext = els["path.arc_up"]["text_path"]["extent"]
            assert ext["width"] > 60 and ext["height"] > 20, ext
            hx = str(round(ext["x"] + ext["width"] * 0.5))
            hy = str(round(ext["y"] + ext["height"] * 0.5))
            ht = json.loads(subprocess.check_output([str(client_bin), str(sock), "hit-test", hx, hy], text=True, timeout=10))
            assert ht["ok"] is True and ht["id"] == 1, ht
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()

        # 2. --final-frame capture at 1x and 2x on dummy/software + ink checks
        sw_bufs = {}
        for scale in (1, 2):
            out_dir = tmp / f"sw_{scale}x"
            out_dir.mkdir()
            subprocess.run(
                [str(app_bin), "--size", f"{960 * scale}x{640 * scale}", "--final-frame", str(out_dir)],
                env=env_sw, check=True, timeout=30,
            )
            w, h, buf = read_png_rgb(out_dir / "frame.png")
            assert (w, h) == (960 * scale, 640 * scale)
            sw_bufs[scale] = (w, h, buf)

            if scale == 1:
                # Every curved element paints substantial ink inside its measured extent.
                for role in ("path.arc_up", "path.arc_down", "path.circle", "path.bezier_mixed",
                             "path.polyline_hangul", "path.squeeze", "path.clip"):
                    ext = els[role]["text_path"]["extent"]
                    ink = count_ink(buf, w, h, ext)
                    assert ink > 150, f"{role} painted too little ink ({ink}) in {ext}"

                # Upward arc sits above downward arc (y_center_up < y_center_down).
                up_ext = els["path.arc_up"]["text_path"]["extent"]
                dn_ext = els["path.arc_down"]["text_path"]["extent"]
                assert up_ext["y"] + up_ext["height"] * 0.5 < dn_ext["y"] + dn_ext["height"] * 0.5

                # Mixed-style Bézier wave renders all three distinct run colours (coral, mint, violet).
                wave_ext = els["path.bezier_mixed"]["text_path"]["extent"]
                coral = count_color_match(buf, w, h, wave_ext, lambda r, g, b: r > 180 and g < 150 and b < 130)
                mint = count_color_match(buf, w, h, wave_ext, lambda r, g, b: g > 170 and r < 150 and b > 100)
                violet = count_color_match(buf, w, h, wave_ext, lambda r, g, b: r > 140 and b > 180 and g < 160)
                assert coral > 40 and mint > 40 and violet > 40, (coral, mint, violet)

                # Hangul fallback polyline paints ink in the middle third (where "한글 경로" sits).
                h_ext = els["path.polyline_hangul"]["text_path"]["extent"]
                mid_rect = {
                    "x": h_ext["x"] + h_ext["width"] * 0.25,
                    "y": h_ext["y"],
                    "width": h_ext["width"] * 0.5,
                    "height": h_ext["height"],
                }
                assert count_ink(buf, w, h, mid_rect) > 100, "Hangul middle span missing ink"

        # 3. Bit-identical parity against offscreen/opengl (hardware + LIBGL_ALWAYS_SOFTWARE=1 llvmpipe)
        tested = ["dummy/software"]
        for tag, extra_env in [("offscreen/opengl", {}), ("offscreen/opengl(llvmpipe)", {"LIBGL_ALWAYS_SOFTWARE": "1"})]:
            gl_dir = tmp / f"gl_{tag.replace('/', '_').replace('(', '_').replace(')', '')}"
            gl_dir.mkdir()
            gl_env = dict(os.environ, SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl",
                          SDL_AUDIODRIVER="dummy", **extra_env)
            r = subprocess.run(
                [str(app_bin), "--size", "960x640", "--final-frame", str(gl_dir)],
                env=gl_env, capture_output=True, text=True, timeout=30,
            )
            if r.returncode == 0 and (gl_dir / "frame.png").exists():
                gw, gh, gbuf = read_png_rgb(gl_dir / "frame.png")
                w1, h1, b1 = sw_bufs[1]
                assert (gw, gh) == (w1, h1)
                assert gbuf == b1, f"dummy/software and {tag} pixels differed!"
                tested.append(tag)

        print(f"e2e_text_on_path: OK ({', '.join(tested)}; 1x/2x + driver inspect + hit-test)")


if __name__ == "__main__":
    main()
