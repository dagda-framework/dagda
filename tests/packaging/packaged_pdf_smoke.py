#!/usr/bin/env python3
"""Verify a packaged --with-pdf app launches and renders using its bundled helper.

Checks:
  1. Optional --without-pdf-dir (e.g. a packaged counter) has NO PDFium notice
     and no dagda-pdf-render helper.
  2. --with-pdf-dir contains dagda-pdf-render(.exe), the PDFium shared library,
     and PDFium licence notices in licenses/ and THIRD-PARTY.txt.
  3. Launching the packaged pdf-view binary with DAGDA_PDF_RENDER unset opens
     the sample fixture via its bundled sibling helper + PDFium library,
     reports 3 pages and `400x300 @1.00x` on page 1, and renders the known
     solid-colour rectangles in a driver capture.

Usage:
  packaged_pdf_smoke.py --client build/dagda-client --fixture sample.pdf
      --with-pdf-dir <staged bundle root>
      [--without-pdf-dir <non-pdf staged bundle root>]
      -- <launch command ...>
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path

WINDOWS = sys.platform == "win32"
MACOS = sys.platform == "darwin"
ID_PAGE_1 = 1001
TIMEOUT = 20.0


def read_png_rgb(path: Path) -> tuple[int, int, bytes]:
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
    assert bit_depth == 8 and color_type in (2, 6), (bit_depth, color_type)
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


def pixel_at(w: int, h: int, rgb: bytes, x: int, y: int) -> tuple[int, int, int]:
    off = (y * w + x) * 3
    return rgb[off], rgb[off + 1], rgb[off + 2]


def close_rgb(a: tuple[int, int, int], b: tuple[int, int, int], tol: int = 8) -> bool:
    return all(abs(a[i] - b[i]) <= tol for i in range(3))


def check_without_pdf_dir(root: Path):
    assert root.is_dir(), f"--without-pdf-dir missing: {root}"
    for p in root.rglob("*"):
        low = p.name.lower()
        assert "pdfium" not in low, f"non-PDF package unexpectedly contains {p}"
        assert "dagda-pdf-render" not in low, f"non-PDF package unexpectedly contains {p}"
        if p.is_file() and p.name == "THIRD-PARTY.txt":
            text = p.read_text(encoding="utf-8", errors="replace").lower()
            assert "pdfium" not in text, f"non-PDF THIRD-PARTY.txt mentions pdfium: {p}"
    print(f"PASS: non-PDF package at {root} contains no PDFium helper or notices")


def check_with_pdf_dir(root: Path):
    assert root.is_dir(), f"--with-pdf-dir missing: {root}"
    helper_name = "dagda-pdf-render.exe" if WINDOWS else "dagda-pdf-render"
    lib_name = "pdfium.dll" if WINDOWS else ("libpdfium.dylib" if MACOS else "libpdfium.so")
    files = list(root.rglob("*"))
    helpers = [p for p in files if p.is_file() and p.name == helper_name]
    libs = [p for p in files if p.is_file() and p.name == lib_name]
    notices = [p for p in files if p.is_file() and "pdfium" in p.name.lower() and p.suffix.lower() == ".txt"]
    tp_files = [p for p in files if p.is_file() and p.name == "THIRD-PARTY.txt"]
    assert helpers, f"{helper_name} missing in {root}"
    assert libs, f"{lib_name} missing in {root}"
    assert helpers[0].parent == libs[0].parent, (helpers[0], libs[0])
    assert notices, f"PDFium notice files missing in {root}"
    assert tp_files, f"THIRD-PARTY.txt missing in {root}"
    assert "pdfium" in tp_files[0].read_text(encoding="utf-8", errors="replace").lower(), tp_files[0]
    print(f"PASS: --with-pdf package has {helpers[0].name}, {libs[0].name}, and {len(notices)} PDFium notice files")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--client", required=True)
    ap.add_argument("--fixture", required=True)
    ap.add_argument("--with-pdf-dir", required=True)
    ap.add_argument("--without-pdf-dir")
    ap.add_argument("launch", nargs=argparse.REMAINDER)
    args = ap.parse_args()

    launch = args.launch
    if launch and launch[0] == "--":
        launch = launch[1:]
    assert launch, "missing launch command after --"

    if args.without_pdf_dir:
        check_without_pdf_dir(Path(args.without_pdf_dir))
    check_with_pdf_dir(Path(args.with_pdf_dir))

    td = tempfile.mkdtemp(prefix="dagda-pkg-pdf-")
    try:
        tmp = Path(td)
        sock = tmp / "pdf-view.sock"
        err_file = open(tmp / "stderr.txt", "wb")

        env = dict(os.environ)
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env.setdefault("NO_AT_BRIDGE", "1")
        # Must find bundled sibling dagda-pdf-render, NOT DAGDA_PDF_RENDER.
        env.pop("DAGDA_PDF_RENDER", None)

        cmd = [*launch, str(Path(args.fixture).resolve()), "--control-stdin", "--socket", str(sock)]
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err_file, env=env)

        lines: list[str] = []
        eof = [False]
        cond = threading.Condition()

        def pump():
            fd = proc.stdout.fileno()
            buf = bytearray()
            while True:
                try:
                    chunk = os.read(fd, 4096)
                except OSError:
                    chunk = b""
                with cond:
                    if not chunk:
                        eof[0] = True
                        cond.notify_all()
                        return
                    buf.extend(chunk)
                    while (nl := buf.find(b"\n")) >= 0:
                        lines.append(bytes(buf[:nl]).decode("utf-8", "replace").rstrip("\r"))
                        del buf[: nl + 1]
                    cond.notify_all()

        threading.Thread(target=pump, daemon=True).start()
        try:
            # Wait for READY.
            deadline = time.monotonic() + TIMEOUT
            with cond:
                while "READY" not in lines:
                    rem = deadline - time.monotonic()
                    assert rem > 0, f"packaged pdf-view did not print READY; lines={lines}"
                    assert not eof[0], f"packaged pdf-view exited early rc={proc.poll()}"
                    cond.wait(rem)

            def inspect(role: str) -> list[dict]:
                res = subprocess.run(
                    [args.client, str(sock), "inspect", role],
                    capture_output=True,
                    text=True,
                    timeout=TIMEOUT,
                )
                reply = json.loads(res.stdout) if res.stdout.strip() else {}
                if not reply.get("ok"):
                    return []
                return reply.get("elements", [])

            deadline = time.monotonic() + TIMEOUT
            rendered_p1 = None
            while time.monotonic() < deadline:
                cnt = inspect("pdf.page_count")
                pages = inspect("pdf.page")
                errs = inspect("pdf.error")
                assert not errs, f"packaged pdf-view reported error: {errs}"
                if cnt and "3 pages" in cnt[0].get("text", "") and len(pages) == 3:
                    p1 = next((p for p in pages if p["id"] == ID_PAGE_1), None)
                    if p1 and p1.get("kind") == "image" and "400x300 @1.00x" in p1.get("text", ""):
                        rendered_p1 = p1
                        break
                time.sleep(0.05)
            assert rendered_p1 is not None, f"packaged pdf-view never rendered page 1; cnt={inspect('pdf.page_count')} pages={inspect('pdf.page')}"

            png = tmp / "p1.png"
            cap = subprocess.run(
                [args.client, str(sock), "capture", str(ID_PAGE_1), "--out", str(png)],
                capture_output=True,
                text=True,
                timeout=TIMEOUT,
            )
            assert cap.returncode == 0, (cap.stdout, cap.stderr)
            w, h, rgb = read_png_rgb(png)
            assert abs(w - 400) <= 2 and abs(h - 300) <= 2, (w, h)
            assert close_rgb(pixel_at(w, h, rgb, 80, 70), (220, 40, 40)), pixel_at(w, h, rgb, 80, 70)
            assert close_rgb(pixel_at(w, h, rgb, 200, 150), (30, 170, 70)), pixel_at(w, h, rgb, 200, 150)
            assert close_rgb(pixel_at(w, h, rgb, 310, 230), (30, 90, 220)), pixel_at(w, h, rgb, 310, 230)
            print("PASS: packaged --with-pdf pdf-view rendered sample.pdf via bundled helper + PDFium")
        finally:
            try:
                if proc.poll() is None and proc.stdin is not None:
                    proc.stdin.write(b"quit\n")
                    proc.stdin.flush()
                rc = proc.wait(timeout=5.0)
                assert rc == 0, f"packaged pdf-view exited with rc={rc}"
            except Exception:
                proc.kill()
                proc.wait(timeout=5.0)
                raise
            finally:
                err_file.close()
    finally:
        shutil.rmtree(td, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
