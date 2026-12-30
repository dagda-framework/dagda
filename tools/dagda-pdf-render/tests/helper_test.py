#!/usr/bin/env python3
"""Cross-platform integration test for tools/dagda-pdf-render (#521).

Builds dagda-pdf-render into a temporary directory, copies the pinned PDFium
shared library next to it, and drives the real helper process over binary
stdin/stdout pipes against valid fixtures, limit checks, malformed frames, and
the hostile PDF corpus.
"""

from __future__ import annotations

import json
import os
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[3]
CORPUS_DIR = Path(__file__).resolve().parent / "corpus"

# Wire frame kinds from dagda/pdf/proto/proto.odin.
REQ_OPEN = 1
REQ_PAGE_INFO = 2
REQ_RENDER = 3
REQ_CLOSE = 4
REQ_QUIT = 5

REP_ERROR = 128
REP_OPENED = 129
REP_PAGES = 130
REP_RENDERED = 131

# Error codes from dagda/pdf/proto/proto.odin.
ERR_NOT_FOUND = 1
ERR_NOT_A_PDF = 2
ERR_DAMAGED = 3
ERR_PASSWORD_REQUIRED = 4
ERR_UNSUPPORTED = 5
ERR_TOO_LARGE = 6

ERR_NAMES = {
    ERR_NOT_FOUND: "Not_Found",
    ERR_NOT_A_PDF: "Not_A_Pdf",
    ERR_DAMAGED: "Damaged",
    ERR_PASSWORD_REQUIRED: "Password_Required",
    ERR_UNSUPPORTED: "Unsupported",
    ERR_TOO_LARGE: "Too_Large",
}


def platform_key() -> str:
    sys_name = platform.system()
    mach = platform.machine().lower()
    if sys_name == "Linux" and mach in ("x86_64", "amd64"):
        return "linux-amd64"
    if sys_name == "Darwin" and mach in ("arm64", "aarch64"):
        return "macos-arm64"
    if sys_name == "Windows":
        if mach in ("arm64", "aarch64"):
            return "windows-arm64"
        return "windows-amd64"
    raise SystemExit(f"Unsupported platform: {sys_name}-{mach}")


def odin_path() -> Path:
    lock = json.loads((ROOT / "dagda.lock").read_text(encoding="utf-8"))
    key = platform_key()
    if key == "windows-arm64" and key not in lock["platforms"]:
        key = "windows-amd64"
    ver = lock["platforms"][key]["version"]
    exe = "odin.exe" if os.name == "nt" else "odin"
    path = ROOT / ".tools" / f"odin-{ver}" / exe
    if not path.is_file():
        raise SystemExit(f"Missing pinned Odin compiler at {path}; run scripts/setup-odin.sh/.ps1")
    return path


def pdfium_lib_source() -> tuple[Path, str]:
    lock = json.loads((ROOT / "dagda-pdf.lock").read_text(encoding="utf-8"))
    key = platform_key()
    ver = lock["platforms"][key]["version"]
    base = ROOT / ".tools" / f"pdfium-{ver}"
    sys_name = platform.system()
    if sys_name == "Windows":
        src = base / "bin" / "pdfium.dll"
        dst_name = "pdfium.dll"
    elif sys_name == "Darwin":
        src = base / "lib" / "libpdfium.dylib"
        dst_name = "libpdfium.dylib"
    else:
        src = base / "lib" / "libpdfium.so"
        dst_name = "libpdfium.so"
    if not src.is_file():
        raise SystemExit(f"Missing pinned PDFium library at {src}; run scripts/setup-pdfium.sh/.ps1")
    return src, dst_name


def encode_frame(kind: int, payload: bytes) -> bytes:
    return struct.pack("<IB", len(payload), kind) + payload


def req_open(req_id: int, path: str | Path) -> bytes:
    raw = str(path).encode("utf-8")
    return encode_frame(REQ_OPEN, struct.pack("<QI", req_id, len(raw)) + raw)


def req_page_info(req_id: int, doc: int) -> bytes:
    return encode_frame(REQ_PAGE_INFO, struct.pack("<QQ", req_id, doc))


def req_render(req_id: int, doc: int, page: int, scale: float, max_pixels: int = 0) -> bytes:
    return encode_frame(
        REQ_RENDER,
        struct.pack("<QQIfQ", req_id, doc, page, scale, max_pixels),
    )


def req_close(doc: int) -> bytes:
    return encode_frame(REQ_CLOSE, struct.pack("<Q", doc))


def req_quit() -> bytes:
    return encode_frame(REQ_QUIT, b"")


def read_exact(stream: Any, n: int) -> bytes:
    chunks: list[bytes] = []
    remaining = n
    while remaining > 0:
        chunk = stream.read(remaining)
        if not chunk:
            raise EOFError(f"short read: wanted {n}, got {n - remaining}")
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def decode_reply(stream: Any) -> tuple[int, dict[str, Any]]:
    hdr = read_exact(stream, 5)
    length, kind = struct.unpack("<IB", hdr)
    payload = read_exact(stream, length)
    if kind == REP_ERROR:
        assert length == 9, f"bad Rep_Error length {length}"
        req_id, code = struct.unpack("<QB", payload)
        return kind, {"req_id": req_id, "code": code}
    if kind == REP_OPENED:
        assert length == 20, f"bad Rep_Opened length {length}"
        req_id, doc, page_count = struct.unpack("<QQI", payload)
        return kind, {"req_id": req_id, "doc": doc, "page_count": page_count}
    if kind == REP_PAGES:
        assert length >= 12, f"bad Rep_Pages length {length}"
        req_id, count = struct.unpack("<QI", payload[:12])
        assert length == 12 + count * 8, f"Rep_Pages count mismatch: {length} vs {12 + count * 8}"
        sizes = [
            struct.unpack("<ff", payload[12 + i * 8 : 20 + i * 8])
            for i in range(count)
        ]
        return kind, {"req_id": req_id, "sizes": sizes}
    if kind == REP_RENDERED:
        assert length >= 16, f"bad Rep_Rendered length {length}"
        req_id, width, height = struct.unpack("<QII", payload[:16])
        rgba = payload[16:]
        assert len(rgba) == width * height * 4, f"RGBA length mismatch: {len(rgba)} vs {width * height * 4}"
        return kind, {"req_id": req_id, "width": width, "height": height, "rgba": rgba}
    raise AssertionError(f"unknown reply kind {kind}")


class HelperProc:
    def __init__(self, exe: Path, args: list[str] | None = None):
        self.proc = subprocess.Popen(
            [str(exe), *(args or [])],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self._next_id = 1

    def next_id(self) -> int:
        rid = self._next_id
        self._next_id += 1
        return rid

    def send(self, frame: bytes) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(frame)
        self.proc.stdin.flush()

    def recv(self, timeout: float = 10.0) -> tuple[int, dict[str, Any]]:
        assert self.proc.stdout is not None
        result: list[Any] = []
        error: list[BaseException] = []

        def worker() -> None:
            try:
                result.append(decode_reply(self.proc.stdout))
            except BaseException as exc:
                error.append(exc)

        t = threading.Thread(target=worker, daemon=True)
        t.start()
        t.join(timeout)
        if t.is_alive():
            self.proc.kill()
            self.proc.wait(timeout=5)
            raise TimeoutError(f"helper hung for >{timeout}s waiting for reply")
        if error:
            raise error[0]
        return result[0]

    def quit_and_wait(self, timeout: float = 5.0) -> int:
        try:
            self.send(req_quit())
            if self.proc.stdin is not None:
                self.proc.stdin.close()
        except BrokenPipeError:
            pass
        rc = self.proc.wait(timeout=timeout)
        if self.proc.stderr is not None:
            self.proc.stderr.close()
        if self.proc.stdout is not None:
            self.proc.stdout.close()
        return rc

    def kill(self) -> None:
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait(timeout=5)
        for s in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            if s is not None:
                try:
                    s.close()
                except OSError:
                    pass


def pixel_at(rgba: bytes, width: int, x: int, y: int) -> tuple[int, int, int, int]:
    off = (y * width + x) * 4
    return (rgba[off], rgba[off + 1], rgba[off + 2], rgba[off + 3])


def assert_pixel(rgba: bytes, width: int, x: int, y: int, expected: tuple[int, int, int, int], label: str) -> None:
    got = pixel_at(rgba, width, x, y)
    if got != expected:
        raise AssertionError(f"{label} at ({x},{y}): expected RGBA {expected}, got {got}")


def verify_valid_render(helper: HelperProc, valid_pdf: Path) -> bytes:
    """Open valid_multipage.pdf, verify sizes + pixel colors + rotation, return page 0 1x RGBA."""
    rid = helper.next_id()
    helper.send(req_open(rid, valid_pdf))
    kind, rep = helper.recv()
    assert kind == REP_OPENED, f"expected Rep_Opened, got kind={kind} rep={rep}"
    assert rep["req_id"] == rid
    assert rep["page_count"] == 3, f"expected 3 pages, got {rep['page_count']}"
    doc = rep["doc"]

    rid = helper.next_id()
    helper.send(req_page_info(rid, doc))
    kind, rep = helper.recv()
    assert kind == REP_PAGES, f"expected Rep_Pages, got kind={kind} rep={rep}"
    assert rep["req_id"] == rid
    sizes = rep["sizes"]
    assert len(sizes) == 3
    assert abs(sizes[0][0] - 200.0) < 0.01 and abs(sizes[0][1] - 100.0) < 0.01, f"page 0 size {sizes[0]}"
    assert abs(sizes[1][0] - 300.0) < 0.01 and abs(sizes[1][1] - 200.0) < 0.01, f"page 1 size {sizes[1]}"
    # Page 2 has MediaBox [0 0 150 300] with /Rotate 90 -> effective 300x150.
    assert abs(sizes[2][0] - 300.0) < 0.01 and abs(sizes[2][1] - 150.0) < 0.01, f"page 2 rotated size {sizes[2]}"

    # Page 0 at 1x scale.
    rid = helper.next_id()
    helper.send(req_render(rid, doc, 0, 1.0))
    kind, rep = helper.recv()
    assert kind == REP_RENDERED, f"expected Rep_Rendered, got kind={kind} rep={rep}"
    assert rep["req_id"] == rid
    assert (rep["width"], rep["height"]) == (200, 100)
    rgba_1x = rep["rgba"]
    assert_pixel(rgba_1x, 200, 35, 35, (255, 0, 0, 255), "page0-1x red rect")
    assert_pixel(rgba_1x, 200, 100, 35, (0, 255, 0, 255), "page0-1x green rect")
    assert_pixel(rgba_1x, 200, 165, 35, (0, 0, 255, 255), "page0-1x blue rect")
    assert_pixel(rgba_1x, 200, 100, 80, (10, 13, 26, 255), "page0-1x binary-pipe sentinel rect")
    assert_pixel(rgba_1x, 200, 35, 80, (255, 255, 0, 255), "page0-1x yellow annotation")
    assert_pixel(rgba_1x, 200, 165, 80, (255, 255, 255, 255), "page0-1x white bg")

    # Page 0 at 2x scale.
    rid = helper.next_id()
    helper.send(req_render(rid, doc, 0, 2.0))
    kind, rep = helper.recv()
    assert kind == REP_RENDERED
    assert (rep["width"], rep["height"]) == (400, 200)
    rgba_2x = rep["rgba"]
    assert_pixel(rgba_2x, 400, 70, 70, (255, 0, 0, 255), "page0-2x red rect")
    assert_pixel(rgba_2x, 400, 200, 70, (0, 255, 0, 255), "page0-2x green rect")
    assert_pixel(rgba_2x, 400, 330, 70, (0, 0, 255, 255), "page0-2x blue rect")
    assert_pixel(rgba_2x, 400, 70, 160, (255, 255, 0, 255), "page0-2x yellow annotation")
    assert_pixel(rgba_2x, 400, 330, 160, (255, 255, 255, 255), "page0-2x white bg")

    # Determinism check within the same helper process.
    rid = helper.next_id()
    helper.send(req_render(rid, doc, 0, 1.0))
    kind, rep = helper.recv()
    assert kind == REP_RENDERED
    assert rep["rgba"] == rgba_1x, "second render of page 0 was not byte-identical"

    # Page 1 (300x200, cyan center).
    rid = helper.next_id()
    helper.send(req_render(rid, doc, 1, 1.0))
    kind, rep = helper.recv()
    assert kind == REP_RENDERED
    assert (rep["width"], rep["height"]) == (300, 200)
    assert_pixel(rep["rgba"], 300, 150, 100, (0, 255, 255, 255), "page1 cyan rect")
    assert_pixel(rep["rgba"], 300, 10, 10, (255, 255, 255, 255), "page1 white bg")

    # Page 2 (rotated 90 deg CW -> 300x150, magenta top-left, red top-right).
    rid = helper.next_id()
    helper.send(req_render(rid, doc, 2, 1.0))
    kind, rep = helper.recv()
    assert kind == REP_RENDERED
    assert (rep["width"], rep["height"]) == (300, 150)
    assert_pixel(rep["rgba"], 300, 30, 30, (255, 0, 255, 255), "page2 rotated magenta rect")
    assert_pixel(rep["rgba"], 300, 270, 30, (255, 0, 0, 255), "page2 rotated red rect")
    assert_pixel(rep["rgba"], 300, 150, 120, (255, 255, 255, 255), "page2 rotated white bg")

    helper.send(req_close(doc))
    return rgba_1x


def main() -> int:
    odin = odin_path()
    pdfium_src, pdfium_name = pdfium_lib_source()
    valid_pdf = CORPUS_DIR / "valid_multipage.pdf"
    encrypted_pdf = CORPUS_DIR / "encrypted_password.pdf"
    assert valid_pdf.is_file(), f"missing fixture {valid_pdf}"
    assert encrypted_pdf.is_file(), f"missing fixture {encrypted_pdf}"

    with tempfile.TemporaryDirectory(prefix="dagda-pdf-render-test-") as tmp:
        tmp_dir = Path(tmp)
        exe_name = "dagda-pdf-render.exe" if os.name == "nt" else "dagda-pdf-render"
        helper_exe = tmp_dir / exe_name

        # Build helper with zero link-time PDFium dependency.
        subprocess.run(
            [
                str(odin),
                "build",
                "tools/dagda-pdf-render",
                "-collection:dagda=.",
                f"-out:{helper_exe}",
            ],
            cwd=ROOT,
            check=True,
        )
        assert helper_exe.is_file()

        # 1. Without PDFium next to the helper, startup fails cleanly and writes nothing to stdout.
        missing_lib_run = subprocess.run(
            [str(helper_exe)],
            input=b"",
            capture_output=True,
            timeout=10,
        )
        assert missing_lib_run.returncode != 0, "expected non-zero exit when PDFium is missing"
        assert missing_lib_run.stdout == b"", f"unexpected stdout bytes: {missing_lib_run.stdout!r}"
        print("ok: missing PDFium next to helper exits non-zero with empty stdout")

        # Copy pinned PDFium library right next to the helper executable.
        shutil.copy2(pdfium_src, tmp_dir / pdfium_name)

        # 2. Valid multi-page open, Page_Info, 1x/2x RGBA pixel accuracy, rotation, determinism.
        helper = HelperProc(helper_exe)
        try:
            rgba_run1 = verify_valid_render(helper, valid_pdf)

            # 3. Error codes: Not_Found, directory, Password_Required, Too_Large, out-of-range page, closed doc.
            rid = helper.next_id()
            helper.send(req_open(rid, tmp_dir / "does_not_exist.pdf"))
            kind, rep = helper.recv()
            assert kind == REP_ERROR and rep["req_id"] == rid and rep["code"] == ERR_NOT_FOUND, rep

            rid = helper.next_id()
            helper.send(req_open(rid, tmp_dir))
            kind, rep = helper.recv()
            assert kind == REP_ERROR and rep["req_id"] == rid and rep["code"] == ERR_NOT_FOUND, rep

            rid = helper.next_id()
            helper.send(req_open(rid, encrypted_pdf))
            kind, rep = helper.recv()
            assert kind == REP_ERROR and rep["req_id"] == rid and rep["code"] == ERR_PASSWORD_REQUIRED, rep

            # Open valid doc to test render limits and bad page index.
            rid = helper.next_id()
            helper.send(req_open(rid, valid_pdf))
            kind, rep = helper.recv()
            assert kind == REP_OPENED
            doc = rep["doc"]

            # Scale exceeding max_axis_px (200 * 200 = 40000 > 16384) -> Too_Large.
            rid = helper.next_id()
            helper.send(req_render(rid, doc, 0, 200.0))
            kind, rep = helper.recv()
            assert kind == REP_ERROR and rep["req_id"] == rid and rep["code"] == ERR_TOO_LARGE, rep

            # Per-request max_pixels tighter than 200*100=20000 -> Too_Large.
            rid = helper.next_id()
            helper.send(req_render(rid, doc, 0, 1.0, max_pixels=1000))
            kind, rep = helper.recv()
            assert kind == REP_ERROR and rep["req_id"] == rid and rep["code"] == ERR_TOO_LARGE, rep

            # Out-of-range page index -> Damaged.
            rid = helper.next_id()
            helper.send(req_render(rid, doc, 9, 1.0))
            kind, rep = helper.recv()
            assert kind == REP_ERROR and rep["req_id"] == rid and rep["code"] == ERR_DAMAGED, rep

            # Close doc, then Page_Info on closed handle -> Not_Found.
            helper.send(req_close(doc))
            rid = helper.next_id()
            helper.send(req_page_info(rid, doc))
            kind, rep = helper.recv()
            assert kind == REP_ERROR and rep["req_id"] == rid and rep["code"] == ERR_NOT_FOUND, rep

            rc = helper.quit_and_wait()
            assert rc == 0, f"expected exit 0 on Req_Quit, got {rc}"
        finally:
            helper.kill()
        print("ok: valid multi-page render (RGBA, 1x/2x, annot, rotation) and error paths")

        # 4. Cross-process determinism + clean EOF shutdown.
        helper2 = HelperProc(helper_exe)
        try:
            rgba_run2 = verify_valid_render(helper2, valid_pdf)
            assert rgba_run2 == rgba_run1, "cross-process render was not byte-identical"
            assert helper2.proc.stdin is not None
            helper2.proc.stdin.close()
            rc = helper2.proc.wait(timeout=5)
            assert rc == 0, f"expected exit 0 on clean EOF, got {rc}"
        finally:
            helper2.kill()
        print("ok: cross-process determinism and clean EOF exit")

        # 5. CLI limit overrides: --max-file-bytes and --max-pages -> Too_Large.
        helper_small = HelperProc(helper_exe, ["--max-file-bytes", "100"])
        try:
            rid = helper_small.next_id()
            helper_small.send(req_open(rid, valid_pdf))
            kind, rep = helper_small.recv()
            assert kind == REP_ERROR and rep["code"] == ERR_TOO_LARGE, rep
            assert helper_small.quit_and_wait() == 0
        finally:
            helper_small.kill()

        helper_few_pages = HelperProc(helper_exe, ["--max-pages=2"])
        try:
            rid = helper_few_pages.next_id()
            helper_few_pages.send(req_open(rid, valid_pdf))
            kind, rep = helper_few_pages.recv()
            assert kind == REP_ERROR and rep["code"] == ERR_TOO_LARGE, rep
            assert helper_few_pages.quit_and_wait() == 0
        finally:
            helper_few_pages.kill()
        print("ok: --max-file-bytes and --max-pages enforce Too_Large")

        # 6. Hostile corpus: every fixture must be handled without hanging or breaking subsequent valid opens.
        hostile_files = sorted(CORPUS_DIR.glob("hostile_*.pdf"))
        assert len(hostile_files) >= 8, f"expected >= 8 hostile fixtures, found {len(hostile_files)}"

        expected_open_errors = {
            "hostile_empty.pdf": {ERR_NOT_A_PDF},
            "hostile_png_renamed.pdf": {ERR_NOT_A_PDF},
            "hostile_truncated.pdf": {ERR_DAMAGED},
        }

        helper_h = HelperProc(helper_exe)
        try:
            for hpath in hostile_files:
                name = hpath.name
                rid = helper_h.next_id()
                try:
                    helper_h.send(req_open(rid, hpath))
                    kind, rep = helper_h.recv(timeout=10.0)
                except (EOFError, BrokenPipeError):
                    # If PDFium ever exited on a hostile file, ensure it didn't hang and restart cleanly.
                    helper_h.kill()
                    helper_h = HelperProc(helper_exe)
                    print(f"ok: hostile {name} caused clean restart")
                    rgba_after = verify_valid_render(helper_h, valid_pdf)
                    assert rgba_after == rgba_run1
                    continue

                if name in expected_open_errors:
                    assert kind == REP_ERROR and rep["code"] in expected_open_errors[name], (
                        f"{name}: expected error in {expected_open_errors[name]}, got kind={kind} rep={rep}"
                    )
                    print(f"ok: hostile {name} -> {ERR_NAMES.get(rep['code'], rep['code'])}")
                elif kind == REP_ERROR:
                    print(f"ok: hostile {name} -> {ERR_NAMES.get(rep['code'], rep['code'])}")
                else:
                    assert kind == REP_OPENED, f"{name}: unexpected reply kind {kind}"
                    doc = rep["doc"]
                    # Probe Page_Info and Render(page=0, scale=1.0).
                    rid_pi = helper_h.next_id()
                    helper_h.send(req_page_info(rid_pi, doc))
                    pi_kind, pi_rep = helper_h.recv(timeout=10.0)
                    if name == "hostile_huge_mediabox.pdf":
                        if pi_kind == REP_PAGES:
                            rid_r = helper_h.next_id()
                            helper_h.send(req_render(rid_r, doc, 0, 1.0))
                            r_kind, r_rep = helper_h.recv(timeout=10.0)
                            assert r_kind == REP_ERROR and r_rep["code"] == ERR_TOO_LARGE, (
                                f"{name}: expected Too_Large on render, got kind={r_kind} rep={r_rep}"
                            )
                            print(f"ok: hostile {name} -> render Too_Large")
                        else:
                            assert pi_kind == REP_ERROR and pi_rep["code"] in (ERR_DAMAGED, ERR_TOO_LARGE), pi_rep
                            print(f"ok: hostile {name} -> page_info {ERR_NAMES.get(pi_rep['code'], pi_rep['code'])}")
                    else:
                        rid_r = helper_h.next_id()
                        helper_h.send(req_render(rid_r, doc, 0, 1.0))
                        r_kind, r_rep = helper_h.recv(timeout=10.0)
                        assert r_kind in (REP_ERROR, REP_RENDERED), f"{name}: unexpected render reply {r_kind}"
                        label = (
                            ERR_NAMES.get(r_rep["code"], str(r_rep["code"]))
                            if r_kind == REP_ERROR
                            else f"rendered {r_rep['width']}x{r_rep['height']}"
                        )
                        print(f"ok: hostile {name} -> {label}")
                    helper_h.send(req_close(doc))

                # Crucial invariant: after every hostile fixture, a subsequent valid open + render succeeds.
                rgba_after = verify_valid_render(helper_h, valid_pdf)
                assert rgba_after == rgba_run1, f"valid render corrupted after hostile {name}"

            assert helper_h.quit_and_wait() == 0
        finally:
            helper_h.kill()
        print("ok: all hostile fixtures handled safely and subsequent valid renders succeeded")

        # 7. Malformed / truncated / oversized request frames exit non-zero cleanly (never hang).
        bad_frames = [
            ("truncated-header", b"\x04\x00"),
            ("oversized-length", struct.pack("<IB", 0xFFFFFFFF, REQ_OPEN)),
            ("invalid-kind", struct.pack("<IB", 0, 99)),
            ("truncated-payload", struct.pack("<IB", 16, REQ_PAGE_INFO) + b"\x00\x01\x02"),
        ]
        for label, raw in bad_frames:
            res = subprocess.run(
                [str(helper_exe)],
                input=raw,
                capture_output=True,
                timeout=10,
            )
            assert res.returncode != 0, f"{label}: expected non-zero exit, got {res.returncode}"
            assert res.stdout == b"", f"{label}: unexpected stdout bytes {res.stdout!r}"
        print("ok: malformed/truncated/oversized frames exit non-zero cleanly")

    print("ALL dagda-pdf-render integration tests passed!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
