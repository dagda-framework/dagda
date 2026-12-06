"""Icon containers built from PNGs, without image libraries.

Both .ico (Windows Vista and later) and .icns (macOS 10.7 and later)
can carry PNG data directly, so no resampling is needed: the app
author supplies the sizes, and each container embeds them.
"""
from __future__ import annotations

import struct
from pathlib import Path

PNG_SIG = b"\x89PNG\r\n\x1a\n"

# .icns element types that hold PNG data, by pixel size.
ICNS_TYPES = {16: b"icp4", 32: b"icp5", 64: b"icp6", 128: b"ic07", 256: b"ic08", 512: b"ic09", 1024: b"ic10"}


def png_size(path: Path) -> tuple[int, int]:
    data = Path(path).read_bytes()[:32]
    if data[:8] != PNG_SIG or data[12:16] != b"IHDR":
        raise ValueError(f"{path} is not a PNG file")
    return struct.unpack(">II", data[16:24])


def write_ico(pngs: dict[int, Path], out: Path) -> Path:
    """Write an .ico with every PNG of 256px or smaller (Windows' limit)."""
    entries = [(s, Path(p).read_bytes()) for s, p in sorted(pngs.items()) if s <= 256]
    if not entries:
        raise ValueError("an .ico needs at least one icon of 256px or smaller")
    header = struct.pack("<HHH", 0, 1, len(entries))
    offset = 6 + 16 * len(entries)
    dirs, blobs = b"", b""
    for size, blob in entries:
        dim = 0 if size == 256 else size  # 0 means 256 in the ICONDIRENTRY
        dirs += struct.pack("<BBBBHHII", dim, dim, 0, 0, 1, 32, len(blob), offset)
        offset += len(blob)
        blobs += blob
    out.write_bytes(header + dirs + blobs)
    return out


def write_icns(pngs: dict[int, Path], out: Path) -> Path:
    body = b""
    for size, p in sorted(pngs.items()):
        kind = ICNS_TYPES.get(size)
        if kind is None:
            continue
        blob = Path(p).read_bytes()
        body += kind + struct.pack(">I", 8 + len(blob)) + blob
    if not body:
        raise ValueError("an .icns needs at least one icon of a standard size")
    out.write_bytes(b"icns" + struct.pack(">I", 8 + len(body)) + body)
    return out


def read_ico(path: Path) -> list[tuple[int, bytes]]:
    """Parse an .ico back into (size, png bytes) pairs; used by tests."""
    data = Path(path).read_bytes()
    reserved, kind, count = struct.unpack("<HHH", data[:6])
    assert reserved == 0 and kind == 1
    out = []
    for i in range(count):
        w, _h, _c, _r, _p, _b, size, off = struct.unpack("<BBBBHHII", data[6 + 16 * i: 22 + 16 * i])
        out.append((w or 256, data[off: off + size]))
    return out


def read_icns(path: Path) -> list[tuple[bytes, bytes]]:
    data = Path(path).read_bytes()
    assert data[:4] == b"icns"
    total = struct.unpack(">I", data[4:8])[0]
    assert total == len(data)
    out, pos = [], 8
    while pos < total:
        kind = data[pos: pos + 4]
        ln = struct.unpack(">I", data[pos + 4: pos + 8])[0]
        out.append((kind, data[pos + 8: pos + ln]))
        pos += ln
    return out
