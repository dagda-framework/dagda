#!/usr/bin/env python3
"""Generate small, deterministic PDF 1.4 fixtures for examples/pdf-view tests.

All fixtures are generated from scratch (no third-party PDFs):
  - sample.pdf:    3 pages of different sizes with known solid-colour rectangles
  - rotated.pdf:   1 page with /MediaBox [0 0 300 400] and /Rotate 90 (displayed 400x300)
  - encrypted.pdf: 1 page with a Standard /Encrypt dictionary (triggers Password_Required)

Run with --check to verify the checked-in fixtures match this generator.
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

FIXTURES_DIR = Path(__file__).resolve().parent / "fixtures"


def build_pdf(objects: list[bytes], trailer_extra: bytes = b"") -> bytes:
    """Assemble a valid PDF 1.4 byte stream with exact xref offsets."""
    out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets: list[int] = [0]
    for obj_num, body in enumerate(objects, start=1):
        offsets.append(len(out))
        out.extend(f"{obj_num} 0 obj\n".encode("ascii"))
        out.extend(body)
        if not body.endswith(b"\n"):
            out.extend(b"\n")
        out.extend(b"endobj\n")

    xref_offset = len(out)
    out.extend(f"xref\n0 {len(offsets)}\n".encode("ascii"))
    out.extend(b"0000000000 65535 f \n")
    for off in offsets[1:]:
        out.extend(f"{off:010d} 00000 n \n".encode("ascii"))

    out.extend(b"trailer\n<<\n")
    out.extend(f"/Size {len(offsets)}\n/Root 1 0 R\n".encode("ascii"))
    if trailer_extra:
        out.extend(trailer_extra)
        if not trailer_extra.endswith(b"\n"):
            out.extend(b"\n")
    out.extend(b">>\nstartxref\n")
    out.extend(f"{xref_offset}\n".encode("ascii"))
    out.extend(b"%%EOF\n")
    return bytes(out)


def rect_stream(rects: list[tuple[tuple[int, int, int], tuple[float, float, float, float]]]) -> bytes:
    lines: list[str] = []
    for (r, g, b), (x, y, w, h) in rects:
        lines.append(f"{r / 255.0:.4f} {g / 255.0:.4f} {b / 255.0:.4f} rg")
        lines.append(f"{x:.2f} {y:.2f} {w:.2f} {h:.2f} re f")
    return ("\n".join(lines) + "\n").encode("ascii")


def make_pages_pdf(pages: list[tuple[int, int, int, bytes]]) -> bytes:
    """Build a multi-page PDF from (width_pt, height_pt, rotate_deg, stream_bytes)."""
    # Object 1: Catalog, Object 2: Pages
    # For each page i: Page object = 3 + 2*i, Content stream = 4 + 2*i
    kids = " ".join(f"{3 + 2 * i} 0 R" for i in range(len(pages)))
    objects: list[bytes] = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        f"<< /Type /Pages /Kids [ {kids} ] /Count {len(pages)} >>".encode("ascii"),
    ]
    for i, (w, h, rot, stream) in enumerate(pages):
        content_id = 4 + 2 * i
        rot_part = f" /Rotate {rot}" if rot else ""
        page_dict = (
            f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {w} {h}]{rot_part}"
            f" /Contents {content_id} 0 R /Resources << >> >>"
        ).encode("ascii")
        content_obj = (
            f"<< /Length {len(stream)} >>\nstream\n".encode("ascii")
            + stream
            + b"endstream"
        )
        objects.append(page_dict)
        objects.append(content_obj)
    return build_pdf(objects)


def make_sample_pdf() -> bytes:
    # Page 1: 400 x 300 pt
    #   Red    (220, 40, 40)  at PDF (20, 180, 120, 100)  -> top-down (20, 20, 120, 100)
    #   Green  (30, 170, 70)  at PDF (150, 110, 100, 80)  -> top-down (150, 110, 100, 80)
    #   Blue   (30, 90, 220)  at PDF (240, 20, 140, 100)  -> top-down (240, 180, 140, 100)
    p1 = rect_stream([
        ((220, 40, 40), (20, 180, 120, 100)),
        ((30, 170, 70), (150, 110, 100, 80)),
        ((30, 90, 220), (240, 20, 140, 100)),
    ])
    # Page 2: 300 x 450 pt
    p2 = rect_stream([
        ((230, 140, 20), (30, 270, 240, 140)),
        ((130, 60, 200), (30, 40, 240, 160)),
    ])
    # Page 3: 500 x 250 pt
    p3 = rect_stream([
        ((20, 150, 160), (40, 40, 420, 170)),
    ])
    return make_pages_pdf([
        (400, 300, 0, p1),
        (300, 450, 0, p2),
        (500, 250, 0, p3),
    ])


def make_rotated_pdf() -> bytes:
    # Unrotated 300 x 400 pt, /Rotate 90 -> displayed 400 x 300 pt.
    # Crimson rect at PDF (20, 20, 100, 140) -> top-down unrotated (20, 240, 100, 140)
    # -> rotated 90 CW: x in [20, 160], y in [20, 120] (top-left corner of 400x300).
    p1 = rect_stream([
        ((200, 30, 80), (20, 20, 100, 140)),
    ])
    return make_pages_pdf([
        (300, 400, 90, p1),
    ])


def make_encrypted_pdf() -> bytes:
    # Minimal PDF 1.4 with a Standard RC4-40 /Encrypt dictionary (user password
    # required; dummy O/U hashes so empty password fails -> Password_Required).
    stream = rect_stream([((40, 40, 40), (10, 10, 50, 50))])
    objects: list[bytes] = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 4 0 R /Resources << >> >>",
        f"<< /Length {len(stream)} >>\nstream\n".encode("ascii") + stream + b"endstream",
        (
            b"<< /Filter /Standard /V 1 /R 2 /Length 40 /P -4 "
            b"/O <0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20> "
            b"/U <2122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f40> >>"
        ),
    ]
    return build_pdf(
        objects,
        trailer_extra=b"/Encrypt 5 0 R\n/ID [<0123456789abcdef> <0123456789abcdef>]",
    )


def fixtures() -> dict[str, bytes]:
    return {
        "sample.pdf": make_sample_pdf(),
        "rotated.pdf": make_rotated_pdf(),
        "encrypted.pdf": make_encrypted_pdf(),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--check", action="store_true", help="fail if checked-in fixtures differ")
    args = ap.parse_args()

    FIXTURES_DIR.mkdir(parents=True, exist_ok=True)
    generated = fixtures()
    if args.check:
        for name, expected in generated.items():
            path = FIXTURES_DIR / name
            if not path.is_file():
                print(f"missing fixture: {path}", file=sys.stderr)
                return 1
            if path.read_bytes() != expected:
                print(f"stale fixture: {path}; re-run make_fixtures.py", file=sys.stderr)
                return 1
        print(f"verified {len(generated)} PDF fixtures in {FIXTURES_DIR}")
        return 0

    for name, data in generated.items():
        path = FIXTURES_DIR / name
        path.write_bytes(data)
        print(f"wrote {path} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
