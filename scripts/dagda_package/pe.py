"""Read the DLL imports and signature presence of a PE file (x64 or x86).

Pure Python so the closure check runs on any host, including on a
Windows machine that has no build tools installed.
"""
from __future__ import annotations

import struct
from dataclasses import dataclass
from pathlib import Path


@dataclass
class PEInfo:
    machine: int
    imports: list[str]          # normal + delay-load DLL names, as written
    has_signature: bool         # an Authenticode certificate table is present


def _rva_to_off(sections, rva: int) -> int:
    for va, vsize, raw, rsize in sections:
        if va <= rva < va + max(vsize, rsize):
            return raw + (rva - va)
    raise ValueError(f"RVA {rva:#x} is outside every section")


def _cstr(data: bytes, off: int) -> str:
    end = data.index(b"\0", off)
    return data[off:end].decode("ascii", "replace")


def read(path: Path) -> PEInfo:
    data = Path(path).read_bytes()
    if data[:2] != b"MZ":
        raise ValueError(f"{path} is not a PE file")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        raise ValueError(f"{path} has no PE header")
    machine, nsect = struct.unpack_from("<HH", data, pe + 4)
    opt_size = struct.unpack_from("<H", data, pe + 20)[0]
    opt = pe + 24
    magic = struct.unpack_from("<H", data, opt)[0]
    dd = opt + (112 if magic == 0x20B else 96)   # PE32+ vs PE32 data directories
    ndirs = struct.unpack_from("<I", data, dd - 4)[0]
    dirs = [struct.unpack_from("<II", data, dd + 8 * i) for i in range(min(ndirs, 16))]
    sec = opt + opt_size
    sections = []
    for i in range(nsect):
        s = sec + 40 * i
        vsize, va, rsize, raw = struct.unpack_from("<IIII", data, s + 8)
        sections.append((va, vsize, raw, rsize))

    names: list[str] = []
    imp_rva, imp_size = dirs[1] if len(dirs) > 1 else (0, 0)
    if imp_rva:
        off = _rva_to_off(sections, imp_rva)
        while True:
            name_rva = struct.unpack_from("<I", data, off + 12)[0]
            if name_rva == 0:
                break
            names.append(_cstr(data, _rva_to_off(sections, name_rva)))
            off += 20
    dl_rva = dirs[13][0] if len(dirs) > 13 else 0
    if dl_rva:
        off = _rva_to_off(sections, dl_rva)
        while True:
            attrs, name_rva = struct.unpack_from("<II", data, off)
            if name_rva == 0:
                break
            names.append(_cstr(data, _rva_to_off(sections, name_rva)))
            off += 32
    cert_off, cert_size = dirs[4] if len(dirs) > 4 else (0, 0)
    return PEInfo(machine=machine, imports=names, has_signature=bool(cert_off and cert_size))
