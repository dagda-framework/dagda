#!/usr/bin/env python3
"""Side-by-side capture for #171: Dagda's counter next to the native
reference of the same layout, plus the button-centre colours of both.

    side_by_side.py <dagda-counter.png> <reference.png|reference.bmp> \
        <metrics.json> <out.png> <summary.json>

PNG decoding reuses the repository's pure-Python decoder; BMP (the
Windows fixture's output) is decoded here. The composite is the Dagda
capture on the left, a 16 px white gutter, the native capture on the
right — the literal "side by side" the issue asks a reviewer to look at.
The summary records the sampled centre colour of each button so the
difference list in README.md cites measured values, not impressions.
"""

import json
import runpy
import struct
import sys
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DECODE_PNG = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]

# Dagda counter geometry (examples/counter): button at (16, 98), 328x40.
BUTTON = (16, 98, 328, 40)


def decode_bmp(data: bytes) -> tuple[int, int, bytes]:
    assert data[:2] == b"BM", "not a BMP"
    off = struct.unpack_from("<I", data, 10)[0]
    w = struct.unpack_from("<i", data, 18)[0]
    h = struct.unpack_from("<i", data, 22)[0]
    bpp = struct.unpack_from("<H", data, 28)[0]
    assert bpp == 24, f"expected 24-bit BMP, got {bpp}"
    top_down = h < 0
    h = abs(h)
    stride = ((w * 3 + 3) // 4) * 4
    rgb = bytearray(w * h * 3)
    for y in range(h):
        src_y = y if top_down else h - 1 - y
        row = off + src_y * stride
        for x in range(w):
            b, g, r = data[row + x * 3: row + x * 3 + 3]
            i = (y * w + x) * 3
            rgb[i:i + 3] = bytes((r, g, b))
    return w, h, bytes(rgb)


def encode_png(w: int, h: int, rgb: bytes) -> bytes:
    stride = w * 3
    raw = b"".join(b"\x00" + rgb[y * stride:(y + 1) * stride] for y in range(h))

    def chunk(kind: bytes, payload: bytes) -> bytes:
        return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")


def _scheme(metrics: dict) -> str:
    ap = str(metrics.get("appearance", ""))
    if "Dark" in ap or ap == "dark":
        return "dark"
    if "Aqua" in ap or ap == "light":
        return "light"
    return ap or "unspecified"


def centre(img: tuple[int, int, bytes], x: int, y: int) -> list[int]:
    w, _, rgb = img
    i = (y * w + x) * 3
    return list(rgb[i:i + 3])


def main() -> int:
    dagda_png, reference_img, metrics_json, out_png, summary_json = (Path(p) for p in sys.argv[1:6])
    dagda = DECODE_PNG(dagda_png)
    raw = reference_img.read_bytes()
    reference = DECODE_PNG(reference_img) if raw[:8] == b"\x89PNG\r\n\x1a\n" else decode_bmp(raw)
    metrics = json.loads(metrics_json.read_text(encoding="utf-8"))

    dw, dh, drgb = dagda
    rw, rh, rrgb = reference
    assert (dw, dh) == (360, 180), f"Dagda counter capture is {dw}x{dh}, expected 360x180"
    gutter = 16
    out_w, out_h = dw + gutter + rw, max(dh, rh)
    out = bytearray(b"\xff" * (out_w * out_h * 3))
    for y in range(dh):
        out[(y * out_w) * 3:(y * out_w + dw) * 3] = drgb[y * dw * 3:(y + 1) * dw * 3]
    for y in range(rh):
        start = (y * out_w + dw + gutter) * 3
        out[start:start + rw * 3] = rrgb[y * rw * 3:(y + 1) * rw * 3]
    out_png.write_bytes(encode_png(out_w, out_h, bytes(out)))

    bx, by, bw, bh = BUTTON
    ref_h = int(metrics["button"]["height"])
    # Sample away from the centred label glyphs: near the left and right
    # inside edges of the face, at mid height.
    summary = {
        "scheme": _scheme(metrics),
        "dagda_button_left": centre(dagda, bx + 10, by + bh // 2),
        "dagda_button_right": centre(dagda, bx + bw - 10, by + bh // 2),
        "reference_button_left": centre(reference, bx + 10, by + min(ref_h, bh) // 2),
        "reference_button_right": centre(reference, bx + bw - 10, by + min(ref_h, bh) // 2),
        "reference_metrics": metrics,
        "dagda_button_box": {"x": bx, "y": by, "width": bw, "height": bh},
    }
    summary_json.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
