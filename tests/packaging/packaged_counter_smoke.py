#!/usr/bin/env python3
"""Drive an *installed* counter from a separate dagda-client process.

The app under test is whatever --launch starts: an installed Linux
launcher inside a clean container, a .app copied out of a .dmg, or a
counter.exe placed by the Windows installer. This script and the
client run outside it, so they prove the package works for an agent
talking to it over the local socket, not only that it starts.

Checks, in order:
  1. the app starts and listens on the socket it was given;
  2. the client inspects counter.value = "0" and discovers
     counter.increment with bounds and an `activate` action;
  3. a real SDL click at the button's centre (bundled SDL3 event path)
     makes it "1";
  4. the client's `invoke <id> activate` makes it "2";
  5. a screenshot of the window decodes as a PNG with visible content
     (bundled FreeType + font actually rendered the label);
  6. optional: the process's loaded libraries for SDL3 and FreeType all
     come from --expect-lib-root (the bundle), never the system;
  7. `quit` over the control channel exits with status 0.

Usage:
  packaged_counter_smoke.py --client build/dagda-client --socket HOST_SOCK
      [--app-socket APP_SOCK] [--capture-dir HOST_DIR --app-capture-dir APP_DIR]
      [--loaded-libs "cmd with {pid}"] [--expect-lib-root DIR]
      -- <launch command ...>
"""
from __future__ import annotations

import argparse
import json
import os
import posixpath
import re
import struct
import subprocess
import sys
import threading
import time
import zlib
from pathlib import Path


class Lines:
    def __init__(self, stream):
        self.buf, self.eof = bytearray(), False
        self.cond = threading.Condition()
        self.fd = stream.fileno()
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        while True:
            try:
                chunk = os.read(self.fd, 4096)
            except OSError:
                chunk = b""
            with self.cond:
                if not chunk:
                    self.eof = True
                else:
                    self.buf.extend(chunk)
                self.cond.notify_all()
                if not chunk:
                    return

    def line(self, what: str, timeout: float = 15.0) -> str:
        end = time.monotonic() + timeout
        with self.cond:
            while True:
                i = self.buf.find(b"\n")
                if i >= 0:
                    raw = bytes(self.buf[:i]); del self.buf[: i + 1]
                    return raw.decode("utf-8", "replace").rstrip("\r")
                left = end - time.monotonic()
                if self.eof or left <= 0:
                    raise AssertionError(f"no line for {what} (eof={self.eof}, partial={bytes(self.buf)!r})")
                self.cond.wait(left)


def client(binary: str, sock: str, *args: str) -> dict:
    p = subprocess.run([binary, sock, *args], capture_output=True, text=True, timeout=15)
    out = p.stdout.strip()
    assert out, f"dagda-client {args}: no output (exit {p.returncode}, stderr {p.stderr!r})"
    return json.loads(out.splitlines()[-1])


def wait_value(binary: str, sock: str, want: str, timeout: float = 5.0) -> None:
    end, last = time.monotonic() + timeout, None
    while time.monotonic() < end:
        last = client(binary, sock, "inspect", "counter.value")
        if last.get("ok") and last["elements"][0]["text"] == want:
            return
        time.sleep(0.02)
    raise AssertionError(f"counter.value never became {want!r}; last {last}")


def png_has_content(path: Path) -> tuple[int, int, int]:
    """Return (width, height, distinct byte values in the pixel data)."""
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"{path} is not a PNG"
    pos, idat, w, h = 8, b"", 0, 0
    while pos < len(data):
        ln, kind = struct.unpack(">I4s", data[pos: pos + 8])
        body = data[pos + 8: pos + 8 + ln]
        if kind == b"IHDR":
            w, h = struct.unpack(">II", body[:8])
        elif kind == b"IDAT":
            idat += body
        pos += 12 + ln
    raw = zlib.decompress(idat)
    return w, h, len(set(raw))


def wait_for_file(path: Path, timeout: float = 10.0) -> None:
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if path.is_file() and path.stat().st_size > 0:
            time.sleep(0.2)  # let the writer finish
            return
        time.sleep(0.05)
    raise AssertionError(f"{path} was not written")


def loaded_libraries(template: str, pid: int) -> list[str]:
    cmd = template.replace("{pid}", str(pid))
    p = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=30)
    assert p.returncode == 0, f"{cmd!r} failed: {p.stderr}"
    return parse_library_listing(p.stdout)


def parse_library_listing(text: str) -> list[str]:
    """Paths from `lsof -Fn`, /proc/<pid>/maps, or one path per line (paths may hold spaces)."""
    paths = set()
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("n/"):                                   # lsof -Fn
            path = line[1:]
        elif re.match(r"^[0-9a-f]+-[0-9a-f]+\s+[rwxsp-]{4}\s", line):  # /proc/<pid>/maps
            fields = line.split(None, 5)
            path = fields[5] if len(fields) == 6 else ""
        else:                                                      # e.g. PowerShell FileName list
            path = line
        if path.startswith("/") or re.match(r"^[A-Za-z]:\\", path):
            paths.add(path)
    return sorted(paths)


def norm_path(p: str) -> str:
    return p.replace("\\", "/").lower()


def check_loaded_libraries(libs: list[str], app_exe: str, bundled: list[str],
                           allowed_roots: list[str], forbid: list[str], lib_dir: str = ".") -> str:
    """Anchor to the running app's own directory and return it.

    The runtime app dir is the directory of the mapped `app_exe` image -
    wherever the package actually put it (an install prefix, a .app, an
    AppImage's FUSE mount or its no-FUSE extraction). Every `bundled`
    library must be mapped, and only from exactly that directory, so a
    system SDL3 or FreeType anywhere else fails the check. `lib_dir` is
    where libraries sit relative to the executable ("../Frameworks" in a
    macOS .app).
    """
    exe_names = {app_exe.lower(), app_exe.lower() + ".exe"}
    exes = sorted({p for p in libs if norm_path(p).rsplit("/", 1)[-1] in exe_names})
    assert len(exes) == 1, f"expected one mapped {app_exe} image, found {exes}"
    app_dir = norm_path(exes[0]).rsplit("/", 1)[0] + "/"
    want = posixpath.normpath(posixpath.join(app_dir, norm_path(lib_dir))) + "/"
    if allowed_roots:
        assert any(app_dir.startswith(norm_path(r)) for r in allowed_roots), \
            f"app dir {app_dir} is not under any of {allowed_roots}"
    for k in (b.lower() for b in bundled):
        hits = [p for p in libs if k in norm_path(p).rsplit("/", 1)[-1]]
        assert hits, f"{k}: not mapped at all ({len(libs)} mapped files)"
        stray = [p for p in hits if norm_path(p).rsplit("/", 1)[0] + "/" != want]
        assert not stray, f"{k}: loaded from outside the package's library dir {want}: {stray}"
    forbidden = [p for p in libs for f in forbid if norm_path(p).startswith(norm_path(f))]
    assert not forbidden, f"loaded from a developer-tool location: {forbidden}"
    return exes[0].replace("\\", "/").rsplit("/", 1)[0]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--client", required=True)
    ap.add_argument("--socket", required=True, help="socket path as this script sees it")
    ap.add_argument("--app-socket", help="socket path as the app sees it (default: --socket)")
    ap.add_argument("--capture-dir", help="where screenshots land, as this script sees it")
    ap.add_argument("--app-capture-dir", help="the same directory as the app sees it")
    ap.add_argument("--loaded-libs", help="shell command listing the app's loaded libraries; {pid} is replaced")
    ap.add_argument("--app-exe", default="counter",
                    help="file name of the app executable; its mapped directory is the runtime app dir, "
                         "and every --bundled library must load from exactly that directory")
    ap.add_argument("--lib-dir", default=".",
                    help="bundled library directory relative to the executable (macOS: ../Frameworks)")
    ap.add_argument("--expect-lib-root", action="append", default=[],
                    help="allowed path prefix for the runtime app dir (repeatable), e.g. "
                         "/tmp/appimage_extracted_ and /tmp/.mount_ for an AppImage")
    ap.add_argument("--bundled", action="append", default=None,
                    help="file-name fragment of a library that must load from the package (repeatable; "
                         "default: sdl3 and freetype)")
    ap.add_argument("--forbid-prefix", action="append", default=[],
                    help="no mapped file may come from under this path (repeatable), e.g. /opt/homebrew")
    ap.add_argument("launch", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    a.bundled = a.bundled or ["sdl3", "freetype"]
    launch = a.launch[1:] if a.launch[:1] == ["--"] else a.launch
    assert launch, "give the launch command after --"
    app_sock = a.app_socket or a.socket

    proc = subprocess.Popen(launch + ["--socket", app_sock, "--control-stdin"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    out = Lines(proc.stdout)

    def control(cmd: str) -> str:
        proc.stdin.write((cmd + "\n").encode()); proc.stdin.flush()
        resp = out.line(f"control {cmd!r}")
        assert resp.startswith("CONTROL_OK"), f"control {cmd!r}: {resp!r}"
        return resp

    try:
        ready = out.line("startup", timeout=30)
        assert ready == f"Listening {app_sock}", f"unexpected startup line {ready!r}"
        print(f"[1] installed app started: {ready}")

        v = client(a.client, a.socket, "inspect", "counter.value")
        assert v["ok"] and v["elements"][0]["text"] == "0", v
        b = client(a.client, a.socket, "inspect", "counter.increment")
        btn = b["elements"][0]
        assert btn["kind"] == "button" and "activate" in btn["actions"], btn
        bounds = btn["bounds"]
        assert bounds["width"] > 0 and bounds["height"] > 0, bounds
        print(f"[2] separate client read counter.value=0 and found counter.increment id={btn['id']} bounds={bounds}")

        control(f"click {bounds['x'] + bounds['width'] / 2:.1f} {bounds['y'] + bounds['height'] / 2:.1f}")
        wait_value(a.client, a.socket, "1")
        print("[3] SDL click on the discovered bounds -> 1")

        r = client(a.client, a.socket, "invoke", str(btn["id"]), "activate")
        assert r.get("ok"), r
        wait_value(a.client, a.socket, "2")
        print("[4] client invoke activate -> 2")

        if a.capture_dir:
            host_png = Path(a.capture_dir) / "installed-counter.png"
            app_dir = a.app_capture_dir or a.capture_dir
            sep = "\\" if "\\" in app_dir else "/"
            control(f"screenshot {app_dir.rstrip(sep)}{sep}installed-counter.png")
            wait_for_file(host_png)
            w, h, distinct = png_has_content(host_png)
            assert w > 0 and h > 0 and distinct > 8, (w, h, distinct)
            print(f"[5] screenshot {w}x{h}, {distinct} distinct byte values: text and button rendered")

        if a.loaded_libs:
            libs = loaded_libraries(a.loaded_libs, proc.pid)
            app_dir = check_loaded_libraries(libs, a.app_exe, a.bundled, a.expect_lib_root, a.forbid_prefix,
                                             a.lib_dir)
            print(f"[6] runtime app dir {app_dir}")
            for p in libs:
                if any(k.lower() in norm_path(p).rsplit("/", 1)[-1] for k in a.bundled):
                    print(f"[6] loaded {p}")
            print(f"[6] {len(libs)} mapped files, none under: {', '.join(a.forbid_prefix) or '(no forbidden prefixes given)'}")

        proc.stdin.write(b"quit\n"); proc.stdin.flush()
        code = proc.wait(timeout=15)
        assert code == 0, f"app exited {code} after quit"
        print("[7] quit -> exit 0")
        print("PACKAGED COUNTER SMOKE: PASS")
        return 0
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=10)


if __name__ == "__main__":
    sys.exit(main())
