#!/usr/bin/env python3
"""Acceptance test for continuous (squircle) corners (#441).

Verifies:
  1. --snap visual comparison: --all-circular vs --all-continuous renders
     distinct corner curves across gradients, bevelled surfaces, dashed strokes,
     shadows, buttons, and editable fields, while keeping interiors identical.
  2. Live driver session: starting on a socket, inspecting elements, invoking
     corners.toggle to flip live preview between Continuous and Circular, and
     confirming captured pixels update cleanly.
  3. Software vs OpenGL parity at 1x and 2x when offscreen/opengl is available.
"""

from __future__ import annotations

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
ODIN_SH = ROOT / "scripts" / "odin.sh"


def run_odin_build(pkg: str, out: Path) -> None:
    cmd = [str(ODIN_SH), "build", pkg, "-collection:dagda=.", f"-out:{out}"]
    subprocess.run(cmd, cwd=ROOT, check=True)


def read_png_rgba(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"{path}: not a PNG"
    pos = 8
    width = height = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height, bit_depth, color_type = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    assert bit_depth == 8 and color_type in (2, 6), f"unsupported PNG format: bd={bit_depth} ct={color_type}"
    bpp = 4 if color_type == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = width * bpp
    out = bytearray(width * height * 4)
    prev = bytearray(stride)
    idx = 0
    for y in range(height):
        filt = raw[idx]
        idx += 1
        row = bytearray(raw[idx : idx + stride])
        idx += stride
        if filt == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif filt == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif filt == 3:
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif filt == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        prev = row
        dst_row = y * width * 4
        if bpp == 4:
            out[dst_row : dst_row + width * 4] = row
        else:
            for x in range(width):
                s = x * 3
                d = dst_row + x * 4
                out[d] = row[s]
                out[d + 1] = row[s + 1]
                out[d + 2] = row[s + 2]
                out[d + 3] = 255
    return width, height, bytes(out)


def region_diffs(a: tuple[int, int, bytes], b: tuple[int, int, bytes], x0: int, y0: int, x1: int, y1: int) -> int:
    wa, ha, ba = a
    wb, hb, bb = b
    assert (wa, ha) == (wb, hb), f"size mismatch: {(wa, ha)} vs {(wb, hb)}"
    diffs = 0
    for y in range(y0, y1):
        row = y * wa * 4
        for x in range(x0, x1):
            o = row + x * 4
            if ba[o : o + 3] != bb[o : o + 3]:
                diffs += 1
    return diffs


def main() -> int:
    build_dir = ROOT / "build"
    build_dir.mkdir(exist_ok=True)
    app_bin = build_dir / "continuous-corners"
    client_bin = build_dir / "dagda-client"
    run_odin_build("examples/continuous-corners", app_bin)
    run_odin_build("examples/dagda-client", client_bin)

    base_env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy")

    with tempfile.TemporaryDirectory(prefix="dagda-corners-") as tmp:
        tmp_path = Path(tmp)
        snap_compare = tmp_path / "compare.png"
        snap_circ = tmp_path / "circular.png"
        snap_cont = tmp_path / "continuous.png"

        # 1. Deterministic --snap comparison
        subprocess.run([str(app_bin), "--snap", str(snap_compare)], env=base_env, check=True, timeout=30)
        subprocess.run([str(app_bin), "--all-circular", "--snap", str(snap_circ)], env=base_env, check=True, timeout=30)
        subprocess.run([str(app_bin), "--all-continuous", "--snap", str(snap_cont)], env=base_env, check=True, timeout=30)

        img_circ = read_png_rgba(snap_circ)
        img_cont = read_png_rgba(snap_cont)
        assert img_circ[:2] == (880, 560), f"unexpected snap size {img_circ[:2]}"

        # Every primitive region must differ between .Circular and .Continuous.
        regions = [
            ("gradient+shadow icon", 24, 120, 176, 272),
            ("bevelled surface", 180, 120, 424, 272),
            ("dashed rounded", 28, 282, 420, 374),
            ("styled button", 28, 388, 216, 442),
            ("rounded field", 224, 388, 420, 442),
            ("live card", 28, 462, 852, 538),
        ]
        for name, x0, y0, x1, y1 in regions:
            d = region_diffs(img_circ, img_cont, x0, y0, x1, y1)
            assert d > 0, f"{name} had 0 pixel diffs between Circular and Continuous"

        # Straight interior center of the dashed card stays identical.
        center_diffs = region_diffs(img_circ, img_cont, 160, 310, 280, 346)
        assert center_diffs == 0, f"dashed card interior changed unexpectedly ({center_diffs} diffs)"

        # 2. Live driver session: inspect, invoke toggle, capture before & after
        sock = tmp_path / "app.sock"
        proc = subprocess.Popen(
            [str(app_bin), "--socket", str(sock)],
            env=base_env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        try:
            for _ in range(100):
                if sock.exists():
                    break
                time.sleep(0.05)
            assert sock.exists(), "socket did not appear"

            out = subprocess.check_output([str(client_bin), str(sock), "inspect", "corners.live.label"], text=True)
            info = json.loads(out)
            assert "Continuous" in info["elements"][0]["text"], f"expected Continuous initially, got {info}"

            cap_before = tmp_path / "live_cont.png"
            subprocess.run([str(client_bin), str(sock), "capture", "30", "--out", str(cap_before)], check=True)

            subprocess.run([str(client_bin), str(sock), "invoke", "3", "activate"], check=True)

            out2 = subprocess.check_output([str(client_bin), str(sock), "inspect", "corners.live.label"], text=True)
            info2 = json.loads(out2)
            assert "Circular" in info2["elements"][0]["text"], f"expected Circular after toggle, got {info2}"

            cap_after = tmp_path / "live_circ.png"
            subprocess.run([str(client_bin), str(sock), "capture", "30", "--out", str(cap_after)], check=True)

            b_img = read_png_rgba(cap_before)
            a_img = read_png_rgba(cap_after)
            d_live = region_diffs(b_img, a_img, 0, 0, b_img[0], b_img[1])
            assert d_live > 0, "live card capture did not change after toggling corner style"
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

        # 3. Software vs OpenGL parity at 1x and 2x (when offscreen/opengl works)
        parity_note = "no offscreen/opengl on this host"
        checked_scales = []
        for scale in (1, 2):
            size_arg = f"{880 * scale}x{560 * scale}"
            sw_dir = tmp_path / f"sw-{scale}x"
            gl_dir = tmp_path / f"gl-{scale}x"
            sw_dir.mkdir()
            gl_dir.mkdir()
            sw_env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
            # Corners over a shadow are compared with the exact shadow blend:
            # the GPU's own shadow blend (docs/shadows.md) would add a level.
            gl_env = dict(os.environ, SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy",
                          DAGDA_SHADOW_GPU_BLEND="0")
            subprocess.run([str(app_bin), "--size", size_arg, "--final-frame", str(sw_dir)], env=sw_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
            gl_res = subprocess.run([str(app_bin), "--size", size_arg, "--final-frame", str(gl_dir)], env=gl_env, timeout=60, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if gl_res.returncode != 0 or not (gl_dir / "frame.png").exists():
                continue
            sw_img = read_png_rgba(sw_dir / "frame.png")
            gl_img = read_png_rgba(gl_dir / "frame.png")
            w, h, sb = sw_img
            _, _, gb = gl_img
            # Exclude only the two dashed SDL_RenderGeometry triangle-strip bands.
            dash_boxes = [
                (31 * scale, 285 * scale, 417 * scale, 371 * scale),
                (463 * scale, 285 * scale, 849 * scale, 371 * scale),
            ]
            over = 0
            max_d = 0
            for y in range(h):
                row = y * w * 4
                for x in range(w):
                    if any(x0 <= x < x1 and y0 <= y < y1 for x0, y0, x1, y1 in dash_boxes):
                        continue
                    o = row + x * 4
                    d = max(abs(sb[o] - gb[o]), abs(sb[o + 1] - gb[o + 1]), abs(sb[o + 2] - gb[o + 2]))
                    if d > max_d:
                        max_d = d
                    if d > 2:
                        over += 1
            assert over == 0, f"opengl {scale}x parity failed: {over} pixels differ by >2 (max={max_d})"
            checked_scales.append(f"{scale}x(max_diff={max_d})")
        if checked_scales:
            parity_note = "opengl parity " + ", ".join(checked_scales)

        print(f"e2e_continuous_corners: OK (--snap diff, live driver toggle, {parity_note})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
