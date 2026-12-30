#!/usr/bin/env python3
"""End-to-end acceptance test for examples/pdf-view (#521).

Drives the real `examples/pdf-view` window through `dagda-client` and
`--control-stdin` to verify:
  1. Fixture verification (`make_fixtures.py --check`).
  2. Multi-page `sample.pdf`: `inspect` reports 3 pages with distinct sizes
     (400x300, 300x450, 500x250) and stable IDs (`1001..1003`); `capture` of
     page 1 checks the fixture's known solid-colour rectangles at two zoom
     levels (100% and 125%).
  3. Zoom controls (buttons via driver `invoke` AND keyboard shortcuts
     `primary+equal`, `primary+minus`, `primary+0`).
  4. Rotated fixture (`rotated.pdf`): displayed size is 400x300 (rotated from
     300x400) with its crimson rectangle in the expected corner.
  5. Encrypted fixture (`encrypted.pdf`): displays `pdf.error` containing
     `password_required` without crashing.
  6. `Helper_Missing`: running with no helper binary next to the app and no
     `DAGDA_PDF_RENDER` env var displays `pdf.error` containing `helper_missing`.
  7. `Timed_Out` + recovery: hanging helper triggers `timed_out`, kills the
     helper, and Reload respawns a fresh helper that opens `sample.pdf`.
  8. `Helper_Crashed` + recovery: both a corrupt frame (stream desync while
     helper stays alive) and a mid-reply crash/exit report `helper_crashed`,
     kill the helper, and Reload recovers cleanly.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/pdf-view/tests/e2e_pdf_view.py
    SDL_VIDEODRIVER=offscreen python3 examples/pdf-view/tests/e2e_pdf_view.py
"""
from __future__ import annotations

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
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
FIXTURES = ROOT / "examples" / "pdf-view" / "tests" / "fixtures"
WINDOWS = sys.platform == "win32"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 15.0

ID_ZOOM_OUT = 2
ID_ZOOM_IN = 3
ID_ZOOM_FIT = 4
ID_RELOAD = 5
ID_PAGE_1 = 1001


def odin_cmd() -> list[str]:
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return [
            "powershell",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(ROOT / "scripts" / "odin.ps1"),
        ]
    return [str(ROOT / "scripts" / "odin.sh")]


def build_bin(pkg: str, out: Path) -> Path:
    out.parent.mkdir(parents=True, exist_ok=True)
    cmd = [*odin_cmd(), "build", str(ROOT / pkg), f"-collection:dagda={ROOT}", f"-out:{out}"]
    subprocess.run(cmd, check=True, cwd=str(ROOT))
    assert out.is_file(), f"expected built binary at {out}"
    return out


def build_real_helper(out_dir: Path) -> Path | None:
    """Build tools/dagda-pdf-render and stage the pinned PDFium library beside it."""
    helper_src = ROOT / "tools" / "dagda-pdf-render"
    if not helper_src.is_dir():
        return None
    lock_path = ROOT / "dagda-pdf.lock"
    lock = json.loads(lock_path.read_text(encoding="utf-8"))
    if WINDOWS:
        arch = os.environ.get("PROCESSOR_ARCHITECTURE", "AMD64").upper()
        pkey = "windows-arm64" if "ARM64" in arch else "windows-amd64"
        rel_lib = Path("bin") / "pdfium.dll"
    elif sys.platform == "darwin":
        pkey = "macos-arm64"
        rel_lib = Path("lib") / "libpdfium.dylib"
    else:
        pkey = "linux-amd64"
        rel_lib = Path("lib") / "libpdfium.so"

    version = lock["platforms"][pkey]["version"]
    pdfium_lib = ROOT / ".tools" / f"pdfium-{version}" / rel_lib
    assert pdfium_lib.is_file(), f"pinned PDFium library missing at {pdfium_lib}; run scripts/setup-pdfium"
    helper_bin = build_bin("tools/dagda-pdf-render", out_dir / f"dagda-pdf-render{EXE}")
    shutil.copy2(pdfium_lib, out_dir / pdfium_lib.name)
    return helper_bin


def read_png_rgb(path: Path) -> tuple[int, int, bytes]:
    """Dependency-free PNG decoder for 8-bit RGB/RGBA non-interlaced images."""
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
    assert bit_depth == 8 and color_type in (2, 6), f"unsupported PNG {bit_depth}/{color_type}"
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
    assert 0 <= x < w and 0 <= y < h, (x, y, w, h)
    off = (y * w + x) * 3
    return rgb[off], rgb[off + 1], rgb[off + 2]


def close_rgb(a: tuple[int, int, int], b: tuple[int, int, int], tol: int = 8) -> bool:
    return all(abs(a[i] - b[i]) <= tol for i in range(3))


class PdfViewApp:
    def __init__(self, binary: Path, client: Path, tmp: Path, pdf_path: Path, env: dict[str, str]):
        self.client = client
        self.tmp = tmp
        self.socket = tmp / "pdf-view.sock"
        self.err_file = open(tmp / "stderr.txt", "wb")
        self.proc = subprocess.Popen(
            [
                str(binary),
                str(pdf_path),
                "--control-stdin",
                "--socket",
                str(self.socket),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err_file,
            env=env,
        )
        self.lines: list[str] = []
        self.buf = bytearray()
        self.eof = False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait_line(lambda l: l == "READY")
        self.send("window-info")

    def _pump(self):
        fd = self.proc.stdout.fileno()
        while True:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                chunk = b""
            with self.cond:
                if not chunk:
                    self.eof = True
                    self.cond.notify_all()
                    return
                self.buf.extend(chunk)
                while (nl := self.buf.find(b"\n")) >= 0:
                    self.lines.append(bytes(self.buf[:nl]).decode("utf-8", errors="replace").rstrip("\r"))
                    del self.buf[: nl + 1]
                self.cond.notify_all()

    def wait_line(self, pred, start: int = 0) -> str:
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                rem = deadline - time.monotonic()
                assert rem > 0, f"timed out waiting for stdout line; got {self.lines[-5:]}"
                assert not self.eof, f"pdf-view exited unexpectedly (rc={self.proc.poll()})"
                self.cond.wait(rem)

    def send(self, cmd: str):
        with self.cond:
            start = len(self.lines)
        assert self.proc.stdin is not None
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait_line(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        self.wait_line(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def key(self, name: str):
        self.send(f"key {name}")

    def driver(self, *args: str) -> dict:
        out = subprocess.run(
            [str(self.client), str(self.socket), *args],
            capture_output=True,
            timeout=TIMEOUT,
            encoding="utf-8",
        )
        assert out.returncode == 0, (args, out.stdout, out.stderr)
        return json.loads(out.stdout)

    def inspect(self, role: str | None = None) -> list[dict]:
        args = ["inspect", role] if role else ["inspect"]
        out = subprocess.run(
            [str(self.client), str(self.socket), *args],
            capture_output=True,
            timeout=TIMEOUT,
            encoding="utf-8",
        )
        reply = json.loads(out.stdout) if out.stdout.strip() else {}
        if not reply.get("ok"):
            if role is not None and reply.get("error") == "Unknown_Role":
                return []
            raise AssertionError((args, out.returncode, out.stdout, out.stderr))
        return reply.get("elements", [])

    def invoke(self, elem_id: int, action: str = "activate"):
        reply = self.driver("invoke", str(elem_id), action)
        assert reply.get("ok"), reply

    def capture(self, elem_id: int | None, out_path: Path):
        args = ["capture"]
        if elem_id is not None:
            args.append(str(elem_id))
        args += ["--out", str(out_path)]
        out = subprocess.run(
            [str(self.client), str(self.socket), *args],
            capture_output=True,
            timeout=TIMEOUT,
            encoding="utf-8",
        )
        assert out.returncode == 0, (args, out.stdout, out.stderr)
        assert out_path.is_file() and out_path.stat().st_size > 0, out_path

    def wait_until(self, desc: str, pred, timeout: float = TIMEOUT):
        deadline = time.monotonic() + timeout
        last = None
        while time.monotonic() < deadline:
            last = pred()
            if last:
                return last
            time.sleep(0.03)
        raise AssertionError(f"timed out waiting for {desc}; last={last!r}")

    def close(self):
        try:
            if self.proc.poll() is None and self.proc.stdin is not None:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
            self.proc.wait(timeout=5.0)
        except Exception:
            self.proc.kill()
            self.proc.wait(timeout=5.0)
        finally:
            self.err_file.close()


def base_env() -> dict[str, str]:
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env.setdefault("NO_AT_BRIDGE", "1")
    for k in (
        "DAGDA_PDF_RENDER",
        "DAGDA_PDF_TIMEOUT_MS",
        "DAGDA_PDF_STUB_MODE",
        "DAGDA_PDF_STUB_HANG_ONCE",
        "DAGDA_PDF_STUB_CRASH_ONCE",
        "DAGDA_PDF_STUB_CORRUPT_ONCE",
        "DAGDA_PDF_STUB_DELAY_MS",
    ):
        env.pop(k, None)
    return env


@contextmanager
def scratch_dir(prefix: str):
    d = tempfile.mkdtemp(prefix=prefix)
    try:
        yield Path(d)
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_sample_zoom_and_pixels(app_bin: Path, client_bin: Path, helper_bin: Path):
    with scratch_dir("dagda-pdf-sample-") as tmp:
        env = base_env()
        env["DAGDA_PDF_RENDER"] = str(helper_bin)
        app = PdfViewApp(app_bin, client_bin, tmp, FIXTURES / "sample.pdf", env)
        try:
            # Wait for 3 pages to open and page 1 to render at 1.00x (400x300).
            def page1_ready():
                cnt = app.inspect("pdf.page_count")
                pages = app.inspect("pdf.page")
                if not cnt or "3 pages" not in cnt[0].get("text", ""):
                    return None
                if len(pages) != 3:
                    return None
                p1 = next((p for p in pages if p["id"] == ID_PAGE_1), None)
                if p1 is None or p1.get("kind") != "image" or "400x300 @1.00x" not in p1.get("text", ""):
                    return None
                return pages

            pages = app.wait_until("sample.pdf 3 pages rendered at 1.00x", page1_ready)
            assert [p["id"] for p in pages] == [1001, 1002, 1003], pages
            assert abs(pages[0]["bounds"]["width"] - 400) <= 1 and abs(pages[0]["bounds"]["height"] - 300) <= 1, pages[0]
            assert abs(pages[1]["bounds"]["width"] - 300) <= 1 and abs(pages[1]["bounds"]["height"] - 450) <= 1, pages[1]
            assert abs(pages[2]["bounds"]["width"] - 500) <= 1 and abs(pages[2]["bounds"]["height"] - 250) <= 1, pages[2]

            # Capture page 1 at 100% and verify solid-colour rectangles.
            p1_100 = tmp / "page1_100.png"
            app.capture(ID_PAGE_1, p1_100)
            w1, h1, rgb1 = read_png_rgb(p1_100)
            assert abs(w1 - 400) <= 2 and abs(h1 - 300) <= 2, (w1, h1)
            assert close_rgb(pixel_at(w1, h1, rgb1, 80, 70), (220, 40, 40)), pixel_at(w1, h1, rgb1, 80, 70)
            assert close_rgb(pixel_at(w1, h1, rgb1, 200, 150), (30, 170, 70)), pixel_at(w1, h1, rgb1, 200, 150)
            assert close_rgb(pixel_at(w1, h1, rgb1, 310, 230), (30, 90, 220)), pixel_at(w1, h1, rgb1, 310, 230)
            assert close_rgb(pixel_at(w1, h1, rgb1, 350, 50), (255, 255, 255)), pixel_at(w1, h1, rgb1, 350, 50)

            # Zoom In button -> 125% (500x375): wait until page 1 actually
            # re-renders at @1.25x (not just stretched 1.00x pixels).
            app.invoke(ID_ZOOM_IN, "activate")
            pages_125 = app.wait_until(
                "page 1 re-rendered at 500x375 @1.25x",
                lambda: (
                    ps
                    if (ps := app.inspect("pdf.page"))
                    and "500x375 @1.25x" in ps[0].get("text", "")
                    else None
                ),
            )
            assert "125%" in app.inspect("pdf.page_count")[0].get("text", "")
            assert abs(pages_125[0]["bounds"]["width"] - 500) <= 2 and abs(pages_125[0]["bounds"]["height"] - 375) <= 2, pages_125[0]
            p1_125 = tmp / "page1_125.png"
            app.capture(ID_PAGE_1, p1_125)
            w2, h2, rgb2 = read_png_rgb(p1_125)
            assert abs(w2 - 500) <= 2 and abs(h2 - 375) <= 2, (w2, h2)
            assert close_rgb(pixel_at(w2, h2, rgb2, 100, 87), (220, 40, 40)), pixel_at(w2, h2, rgb2, 100, 87)
            assert close_rgb(pixel_at(w2, h2, rgb2, 250, 187), (30, 170, 70)), pixel_at(w2, h2, rgb2, 250, 187)
            assert close_rgb(pixel_at(w2, h2, rgb2, 387, 287), (30, 90, 220)), pixel_at(w2, h2, rgb2, 387, 287)

            # Zoom Out button -> back to 100% and re-rendered at 400x300 @1.00x.
            app.invoke(ID_ZOOM_OUT, "activate")
            app.wait_until(
                "page 1 re-rendered back at 400x300 @1.00x",
                lambda: (
                    (ps := app.inspect("pdf.page"))
                    and "400x300 @1.00x" in ps[0].get("text", "")
                ),
            )

            # Fit Width button -> fits 400pt page inside 900px viewport (~211%)
            # and proves a fresh render occurred at > 1.80x.
            app.invoke(ID_ZOOM_FIT, "activate")
            app.wait_until(
                "fit width re-rendered at > 1.80x",
                lambda: (
                    (ps := app.inspect("pdf.page"))
                    and ps[0]["bounds"]["width"] > 750
                    and "@2." in ps[0].get("text", "")
                ),
            )

            # Keyboard shortcuts: primary+minus, primary+equal, primary+0.
            before_w = app.inspect("pdf.page")[0]["bounds"]["width"]
            before_text = app.inspect("pdf.page")[0].get("text", "")
            app.key("primary+minus")
            app.wait_until(
                "primary+minus shrinks and re-renders page",
                lambda: (
                    (ps := app.inspect("pdf.page"))
                    and ps[0]["bounds"]["width"] < before_w - 20
                    and ps[0].get("text", "") != before_text
                    and "@" in ps[0].get("text", "")
                ),
            )
            mid_w = app.inspect("pdf.page")[0]["bounds"]["width"]
            app.key("primary+equal")
            app.wait_until(
                "primary+equal grows page",
                lambda: app.inspect("pdf.page")[0]["bounds"]["width"] > mid_w + 20,
            )
            app.key("primary+0")
            app.wait_until(
                "primary+0 fits width and re-renders",
                lambda: (
                    (ps := app.inspect("pdf.page"))
                    and abs(ps[0]["bounds"]["width"] - before_w) <= 4
                    and ps[0].get("text", "") == before_text
                ),
            )
        finally:
            app.close()
    print(f"PASS: sample.pdf inspect, 2-zoom re-render & pixel capture, buttons, shortcuts ({helper_bin.name})")


def test_rotated_and_encrypted(app_bin: Path, client_bin: Path, helper_bin: Path):
    with scratch_dir("dagda-pdf-rot-") as tmp:
        env = base_env()
        env["DAGDA_PDF_RENDER"] = str(helper_bin)
        app = PdfViewApp(app_bin, client_bin, tmp, FIXTURES / "rotated.pdf", env)
        try:
            pages = app.wait_until(
                "rotated page rendered",
                lambda: (
                    ps
                    if (ps := app.inspect("pdf.page")) and "400x300 @1.00x" in ps[0].get("text", "")
                    else None
                ),
            )
            assert len(pages) == 1
            assert abs(pages[0]["bounds"]["width"] - 400) <= 1 and abs(pages[0]["bounds"]["height"] - 300) <= 1, pages[0]
            rot_png = tmp / "rotated.png"
            app.capture(ID_PAGE_1, rot_png)
            w, h, rgb = read_png_rgb(rot_png)
            assert close_rgb(pixel_at(w, h, rgb, 90, 70), (200, 30, 80)), pixel_at(w, h, rgb, 90, 70)
        finally:
            app.close()

    with scratch_dir("dagda-pdf-enc-") as tmp:
        env = base_env()
        env["DAGDA_PDF_RENDER"] = str(helper_bin)
        app = PdfViewApp(app_bin, client_bin, tmp, FIXTURES / "encrypted.pdf", env)
        try:
            err = app.wait_until(
                "password_required error",
                lambda: (
                    es[0]["text"]
                    if (es := app.inspect("pdf.error")) and "password_required" in es[0].get("text", "")
                    else None
                ),
            )
            assert "password_required" in err
        finally:
            app.close()
    print(f"PASS: rotated.pdf and encrypted.pdf ({helper_bin.name})")


def test_helper_missing(app_bin: Path, client_bin: Path):
    with scratch_dir("dagda-pdf-missing-") as tmp:
        # Copy pdf-view into an isolated directory with NO sibling dagda-pdf-render.
        isolated_bin = tmp / app_bin.name
        shutil.copy2(app_bin, isolated_bin)
        env = base_env()
        app = PdfViewApp(isolated_bin, client_bin, tmp, FIXTURES / "sample.pdf", env)
        try:
            err = app.wait_until(
                "helper_missing error",
                lambda: (
                    es[0]["text"]
                    if (es := app.inspect("pdf.error")) and "helper_missing" in es[0].get("text", "")
                    else None
                ),
            )
            assert "helper_missing" in err
        finally:
            app.close()
    print("PASS: Helper_Missing error state without crashing")


def test_timeout_and_crash_recovery(app_bin: Path, client_bin: Path, stub_bin: Path):
    # 1. Timeout + recovery via Reload.
    with tempfile.TemporaryDirectory(prefix="dagda-pdf-timeout-") as td:
        tmp = Path(td)
        flag = tmp / "hang_once"
        flag.write_text("1", encoding="utf-8")
        env = base_env()
        env["DAGDA_PDF_RENDER"] = str(stub_bin)
        env["DAGDA_PDF_TIMEOUT_MS"] = "250"
        env["DAGDA_PDF_STUB_HANG_ONCE"] = str(flag)
        app = PdfViewApp(app_bin, client_bin, tmp, FIXTURES / "sample.pdf", env)
        try:
            app.wait_until(
                "timed_out error",
                lambda: (
                    es[0]["text"]
                    if (es := app.inspect("pdf.error")) and "timed_out" in es[0].get("text", "")
                    else None
                ),
            )
            app.invoke(ID_RELOAD, "activate")
            app.wait_until(
                "recovery after timeout",
                lambda: (
                    "3 pages" in app.inspect("pdf.page_count")[0].get("text", "")
                    and len(app.inspect("pdf.error")) == 0
                ),
            )
        finally:
            app.close()

    # 2. Corrupt frame (desync) + mid-reply crash + recovery via Reload.
    for env_key, label in (
        ("DAGDA_PDF_STUB_CORRUPT_ONCE", "corrupt frame"),
        ("DAGDA_PDF_STUB_CRASH_ONCE", "mid-reply exit"),
    ):
        with tempfile.TemporaryDirectory(prefix="dagda-pdf-crash-") as td:
            tmp = Path(td)
            flag = tmp / "fault_once"
            flag.write_text("1", encoding="utf-8")
            env = base_env()
            env["DAGDA_PDF_RENDER"] = str(stub_bin)
            env[env_key] = str(flag)
            app = PdfViewApp(app_bin, client_bin, tmp, FIXTURES / "sample.pdf", env)
            try:
                app.wait_until(
                    f"helper_crashed on {label}",
                    lambda: (
                        es[0]["text"]
                        if (es := app.inspect("pdf.error")) and "helper_crashed" in es[0].get("text", "")
                        else None
                    ),
                )
                app.invoke(ID_RELOAD, "activate")
                app.wait_until(
                    f"recovery after {label}",
                    lambda: (
                        "3 pages" in app.inspect("pdf.page_count")[0].get("text", "")
                        and len(app.inspect("pdf.error")) == 0
                    ),
                )
            finally:
                app.close()
    print("PASS: Timed_Out and Helper_Crashed (corrupt + exit) recovery")


def main() -> int:
    # Verify checked-in fixtures match generator.
    subprocess.run(
        [sys.executable, str(ROOT / "examples" / "pdf-view" / "tests" / "make_fixtures.py"), "--check"],
        check=True,
    )

    build_dir = ROOT / "build" / "pdf-view-e2e"
    app_bin = build_bin("examples/pdf-view", build_dir / f"pdf-view{EXE}")
    client_bin = build_bin("examples/dagda-client", build_dir / f"dagda-client{EXE}")
    stub_bin = build_bin("examples/pdf-view/tests/stub_helper", build_dir / "stub" / f"dagda-pdf-stub{EXE}")
    real_helper = build_real_helper(build_dir / "real-helper")
    render_helper = real_helper if real_helper is not None else stub_bin

    test_sample_zoom_and_pixels(app_bin, client_bin, render_helper)
    test_rotated_and_encrypted(app_bin, client_bin, render_helper)
    test_helper_missing(app_bin, client_bin)
    test_timeout_and_crash_recovery(app_bin, client_bin, stub_bin)
    print(f"ALL pdf-view e2e checks passed (SDL_VIDEODRIVER={os.environ.get('SDL_VIDEODRIVER', 'dummy')}, helper={render_helper.name})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
