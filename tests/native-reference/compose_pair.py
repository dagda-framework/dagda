#!/usr/bin/env python3
"""Compose two captures side by side (#171): left image, 16 px white
gutter, right image, top-aligned, on white.

    compose_pair.py <left.png> <right.png|right.bmp> <out.png>

Used for the open-menu comparison (Dagda menu capture next to the
native menu capture), whose two halves have unrelated sizes.
"""

import runpy
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
SB = runpy.run_path(str(HERE / "side_by_side.py"))
DECODE_PNG, decode_bmp, encode_png = SB["DECODE_PNG"], SB["decode_bmp"], SB["encode_png"]


def load(path: Path):
    raw = path.read_bytes()
    return DECODE_PNG(path) if raw[:8] == b"\x89PNG\r\n\x1a\n" else decode_bmp(raw)


def main() -> int:
    left_p, right_p, out_p = (Path(p) for p in sys.argv[1:4])
    lw, lh, lrgb = load(left_p)
    rw, rh, rrgb = load(right_p)
    gutter = 16
    out_w, out_h = lw + gutter + rw, max(lh, rh)
    out = bytearray(b"\xff" * (out_w * out_h * 3))
    for y in range(lh):
        out[(y * out_w) * 3:(y * out_w + lw) * 3] = lrgb[y * lw * 3:(y + 1) * lw * 3]
    for y in range(rh):
        start = (y * out_w + lw + gutter) * 3
        out[start:start + rw * 3] = rrgb[y * rw * 3:(y + 1) * rw * 3]
    out_p.write_bytes(encode_png(out_w, out_h, bytes(out)))
    print(f"side-by-side written: {out_p} ({out_w}x{out_h})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
