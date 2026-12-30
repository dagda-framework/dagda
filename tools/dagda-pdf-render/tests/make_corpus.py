#!/usr/bin/env python3
"""Generate deterministic valid and hostile PDF test fixtures for dagda-pdf-render (#521).

No third-party libraries or downloaded PDFs: every file is constructed from
scratch with Python's standard library so the corpus is self-contained and
byte-reproducible.
"""

from __future__ import annotations

import hashlib
import struct
import zlib
from pathlib import Path

CORPUS_DIR = Path(__file__).resolve().parent / "corpus"

# Standard PDF 1.7 Algorithm 2 padding string (ISO 32000-1 §7.6.3.3).
PDF_PASSWORD_PAD = bytes([
    0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41,
    0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
    0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80,
    0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
])


def build_pdf(
    objects: list[bytes],
    root_num: int = 1,
    extra_trailer: bytes = b"",
) -> bytes:
    """Assemble a minimal valid PDF 1.4 from 1-indexed object bodies."""
    out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets: list[int] = [0]
    for idx, body in enumerate(objects, start=1):
        offsets.append(len(out))
        out.extend(f"{idx} 0 obj\n".encode("ascii"))
        out.extend(body)
        if not body.endswith(b"\n"):
            out.extend(b"\n")
        out.extend(b"endobj\n")

    xref_offset = len(out)
    out.extend(f"xref\n0 {len(objects) + 1}\n".encode("ascii"))
    out.extend(b"0000000000 65535 f \n")
    for off in offsets[1:]:
        out.extend(f"{off:010d} 00000 n \n".encode("ascii"))

    out.extend(b"trailer\n<<\n")
    out.extend(f"/Size {len(objects) + 1}\n".encode("ascii"))
    out.extend(f"/Root {root_num} 0 R\n".encode("ascii"))
    if extra_trailer:
        out.extend(extra_trailer)
        if not extra_trailer.endswith(b"\n"):
            out.extend(b"\n")
    out.extend(b">>\nstartxref\n")
    out.extend(f"{xref_offset}\n".encode("ascii"))
    out.extend(b"%%EOF\n")
    return bytes(out)


def make_stream(data: bytes, extra_dict: str = "") -> bytes:
    extra = f" {extra_dict.strip()}" if extra_dict.strip() else ""
    return (
        f"<< /Length {len(data)}{extra} >>\nstream\n".encode("ascii")
        + data
        + b"\nendstream"
    )


def rc4(key: bytes, data: bytes) -> bytes:
    s = list(range(256))
    j = 0
    klen = len(key)
    for i in range(256):
        j = (j + s[i] + key[i % klen]) & 0xFF
        s[i], s[j] = s[j], s[i]
    out = bytearray(len(data))
    i = j = 0
    for idx, b in enumerate(data):
        i = (i + 1) & 0xFF
        j = (j + s[i]) & 0xFF
        s[i], s[j] = s[j], s[i]
        out[idx] = b ^ s[(s[i] + s[j]) & 0xFF]
    return bytes(out)


def make_valid_multipage() -> bytes:
    # Page 0 (200x100): red, green, blue rects, a dark rect with bytes
    # (0x0A, 0x0D, 0x1A, 0xFF) to catch CRLF/Ctrl-Z pipe corruption on Windows,
    # plus a yellow static Square annotation.
    p0_stream = (
        b"1 0 0 rg 10 40 50 50 re f\n"
        b"0 1 0 rg 75 40 50 50 re f\n"
        b"0 0 1 rg 140 40 50 50 re f\n"
        b"0.03921569 0.05098039 0.10196078 rg 75 10 50 20 re f\n"
    )
    # Annotation appearance stream (yellow 50x20 rect).
    annot_ap_stream = b"1 1 0 rg 0 0 50 20 re f\n"

    # Page 1 (300x200): cyan rect in center.
    p1_stream = b"0 1 1 rg 50 50 200 100 re f\n"

    # Page 2 (MediaBox 150x300, Rotate 90 -> effective 300x150):
    # Magenta rect at unrotated (10..50, 10..50) -> rotated top-left (10..50, 10..50).
    # Red rect at unrotated (10..50, 250..290) -> rotated top-right (250..290, 10..50).
    p2_stream = (
        b"1 0 1 rg 10 10 40 40 re f\n"
        b"1 0 0 rg 10 250 40 40 re f\n"
    )

    objects = [
        # 1: Catalog
        b"<< /Type /Catalog /Pages 2 0 R >>",
        # 2: Pages
        b"<< /Type /Pages /Kids [3 0 R 6 0 R 8 0 R] /Count 3 >>",
        # 3: Page 0
        (
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] "
            b"/Contents 4 0 R /Annots [5 0 R] >>"
        ),
        # 4: Page 0 contents
        make_stream(p0_stream),
        # 5: Static Square annotation with normal appearance stream
        (
            b"<< /Type /Annot /Subtype /Square /Rect [10 10 60 30] "
            b"/F 4 /Border [0 0 0] /AP << /N 10 0 R >> >>"
        ),
        # 6: Page 1
        (
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] "
            b"/Contents 7 0 R >>"
        ),
        # 7: Page 1 contents
        make_stream(p1_stream),
        # 8: Page 2 (rotated 90 degrees clockwise)
        (
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 150 300] "
            b"/Rotate 90 /Contents 9 0 R >>"
        ),
        # 9: Page 2 contents
        make_stream(p2_stream),
        # 10: Annotation appearance Form XObject
        make_stream(
            annot_ap_stream,
            "/Type /XObject /Subtype /Form /BBox [0 0 50 20]",
        ),
    ]
    return build_pdf(objects)


def make_encrypted_password() -> bytes:
    """Create a Standard V=1 R=2 (40-bit RC4) password-protected PDF."""
    user_pw = b"secret"
    owner_pw = b"owner"
    file_id = bytes.fromhex("0123456789abcdef0123456789abcdef")
    permissions = -4  # All standard bits except reserved low two bits

    def pad(pw: bytes) -> bytes:
        return (pw + PDF_PASSWORD_PAD)[:32]

    # Algorithm 3: Compute O value (R=2).
    owner_key = hashlib.md5(pad(owner_pw)).digest()[:5]
    o_val = rc4(owner_key, pad(user_pw))

    # Algorithm 2: Compute encryption key (R=2, 40-bit = 5 bytes).
    p_le = struct.pack("<i", permissions)
    enc_key = hashlib.md5(pad(user_pw) + o_val + p_le + file_id).digest()[:5]

    # Algorithm 4: Compute U value (R=2).
    u_val = rc4(enc_key, PDF_PASSWORD_PAD)

    # Encrypt page content stream for object 4, generation 0 (Algorithm 1).
    obj4_key = hashlib.md5(enc_key + bytes([4, 0, 0, 0, 0])).digest()[:10]
    plain_stream = b"0 0 1 rg 20 20 60 60 re f\n"
    enc_stream = rc4(obj4_key, plain_stream)

    objects = [
        # 1: Catalog
        b"<< /Type /Catalog /Pages 2 0 R >>",
        # 2: Pages
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        # 3: Page 0
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R >>",
        # 4: Encrypted content stream
        make_stream(enc_stream),
        # 5: Encrypt dictionary
        (
            b"<< /Filter /Standard /V 1 /R 2 /Length 40 "
            + f"/P {permissions} ".encode("ascii")
            + f"/O <{o_val.hex()}> /U <{u_val.hex()}> >>".encode("ascii")
        ),
    ]
    extra_trailer = (
        f"/Encrypt 5 0 R\n/ID [<{file_id.hex()}> <{file_id.hex()}>]\n".encode("ascii")
    )
    return build_pdf(objects, extra_trailer=extra_trailer)


def make_png_1x1() -> bytes:
    """Minimal valid 1x1 RGBA PNG file (for renamed-PNG non-PDF test)."""
    def chunk(tag: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0)
    idat = zlib.compress(b"\x00\xff\x00\x00\xff")
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", idat)
        + chunk(b"IEND", b"")
    )


def make_hostile_truncated() -> bytes:
    # Starts with a valid PDF header, truncated before xref/trailer/EOF.
    return (
        b"%PDF-1.4\n"
        b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
        b"2 0 obj\n<< /Type /Pages /Kids [3 0 R"
    )


def make_hostile_huge_mediabox() -> bytes:
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 1000000000 1000000000] /Contents 4 0 R >>",
        make_stream(b"1 0 0 rg 0 0 100 100 re f\n"),
    ]
    return build_pdf(objects)


def make_hostile_deep_nesting() -> bytes:
    depth_arr = 2000
    depth_dict = 500
    nested_arr = (b"[" * depth_arr) + b"0" + (b"]" * depth_arr)
    nested_dict = (b"<< /A " * depth_dict) + b"1" + (b" >>" * depth_dict)
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        (
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] "
            b"/DeepArr " + nested_arr + b" /DeepDict " + nested_dict + b" >>"
        ),
    ]
    return build_pdf(objects)


def make_hostile_self_ref_pages() -> bytes:
    # Object 2 (/Pages) points to itself in /Kids.
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [2 0 R] /Count 1 >>",
    ]
    return build_pdf(objects)


def make_hostile_huge_stream_length() -> bytes:
    # Declares /Length 2147483647 (2 GiB - 1) while stream has 12 bytes.
    bad_stream = b"<< /Length 2147483647 >>\nstream\n1 0 0 rg re\nendstream"
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R >>",
        bad_stream,
    ]
    return build_pdf(objects)


def make_hostile_pathological_content() -> bytes:
    # Deeply nested graphics state saves + degenerate paths + bogus operators.
    parts = [b"q 0.99 0 0 0.99 0.1 0.1 cm 0 0 m 100 100 l S\n" * 2048]
    parts.append(b"Q\n" * 2048)
    parts.append(b"1 0 0 0 0 0 cm 0 0 0 0 0 0 c f*\n" * 256)
    stream_data = zlib.compress(b"".join(parts))
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R >>",
        make_stream(stream_data, "/Filter /FlateDecode"),
    ]
    return build_pdf(objects)


def generate_all(out_dir: Path = CORPUS_DIR) -> dict[str, bytes]:
    out_dir.mkdir(parents=True, exist_ok=True)
    files: dict[str, bytes] = {
        "valid_multipage.pdf": make_valid_multipage(),
        "encrypted_password.pdf": make_encrypted_password(),
        "hostile_empty.pdf": b"",
        "hostile_png_renamed.pdf": make_png_1x1(),
        "hostile_truncated.pdf": make_hostile_truncated(),
        "hostile_huge_mediabox.pdf": make_hostile_huge_mediabox(),
        "hostile_deep_nesting.pdf": make_hostile_deep_nesting(),
        "hostile_self_ref_pages.pdf": make_hostile_self_ref_pages(),
        "hostile_huge_stream_length.pdf": make_hostile_huge_stream_length(),
        "hostile_pathological_content.pdf": make_hostile_pathological_content(),
    }
    for name, data in files.items():
        (out_dir / name).write_bytes(data)
    return files


def main() -> int:
    files = generate_all()
    for name, data in sorted(files.items()):
        print(f"wrote {name} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
