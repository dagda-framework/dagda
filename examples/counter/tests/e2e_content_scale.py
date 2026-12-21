#!/usr/bin/env python3
"""Content scale (#435): an app keeps its logical layout at any scale.

On Windows at 150%, SDL window coordinates are physical pixels. The host
divides them by the content scale so apps, the driver and hit-testing see
logical points, and renders at the scale. DAGDA_CONTENT_SCALE forces that
path on any platform, so this runs on Linux CI with the dummy driver.

For each scale this checks:
  - --snap writes a PNG `scale` times larger with the same logical tree;
  - window-info reports the scale and a window `scale` times larger;
  - a control-stdin click at a logical point (queued through SDL in window
    coordinates) presses the button there, and hover lands on it;
  - resize takes logical sizes; the driver's bounds stay logical;
  - a wheel over the virtual list scrolls it as at 1x.
"""

from __future__ import annotations

import json
import os
import queue
import struct
import subprocess
import sys
import shutil
import tempfile
import threading
import time
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
BUILD = ROOT / "build" / "content-scale-e2e"
EXE = ".exe" if os.name == "nt" else ""
SCALES = ["1", "1.25", "1.5", "2"]


@contextmanager
def scratch_dir(prefix=None):
    """A temporary directory whose removal never fails the test.

    TemporaryDirectory(ignore_cleanup_errors=True) needs Python 3.10, and
    macOS ships 3.9 as /usr/bin/python3. Windows may still lock a fresh exe.
    """
    d = tempfile.mkdtemp(prefix=prefix)
    try:
        yield d
    finally:
        shutil.rmtree(d, ignore_errors=True)


def odin_cmd() -> list[str]:
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        # The pinned compiler itself: `powershell -File odin.ps1` would
        # split arguments like -collection:dagda=... at the colon.
        version = json.loads((ROOT / "dagda.lock").read_text())["platforms"]["windows-amd64"]["version"]
        return [str(ROOT / ".tools" / f"odin-{version}" / "odin.exe")]
    return [str(ROOT / "scripts" / "odin.sh")]


def build(pkg: str, name: str) -> Path:
    out = BUILD / (name + EXE)
    subprocess.run(
        [*odin_cmd(), "build", str(ROOT / pkg), f"-collection:dagda={ROOT}", f"-out:{out}"],
        cwd=ROOT,
        check=True,
    )
    return out


def png_size(path: Path) -> tuple[int, int]:
    data = path.read_bytes()[:24]
    assert data[:8] == b"\x89PNG\r\n\x1a\n", path
    return struct.unpack(">II", data[16:24])


def env_for(scale: str) -> dict[str, str]:
    env = dict(os.environ, SDL_VIDEODRIVER="dummy")
    env.pop("DAGDA_SDL_HIGH_PIXEL_DENSITY", None)
    if scale == "1":
        env.pop("DAGDA_CONTENT_SCALE", None)
    else:
        env["DAGDA_CONTENT_SCALE"] = scale
    return env


def logical_tree(path: Path) -> dict:
    tree = json.loads(path.read_text())
    tree.pop("scale", None)
    tree.pop("pixels", None)
    for el in tree.get("elements", []):
        el.pop("drawn_pixels", None)
    return tree


class App:
    """An app on a socket with --control-stdin."""

    count = 0

    def __init__(self, exe: Path, scale: str, tmp: Path):
        App.count += 1
        self.sock = str(tmp / f"app{App.count}.sock")
        self.proc = subprocess.Popen(
            [str(exe), "--socket", self.sock, "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env_for(scale),
            text=True,
        )
        self.lines: queue.Queue[str] = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        deadline = time.monotonic() + 10
        while not os.path.exists(self.sock):
            assert time.monotonic() < deadline, "socket never appeared"
            assert self.proc.poll() is None, "app exited early"
            time.sleep(0.05)

    def _read(self) -> None:
        for line in self.proc.stdout:
            self.lines.put(line.rstrip("\n"))

    def control(self, line: str) -> str:
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()
        deadline = time.monotonic() + 10
        while True:
            left = deadline - time.monotonic()
            assert left > 0, f"no reply to {line!r}"
            got = self.lines.get(timeout=left)
            if got.startswith("CONTROL_"):
                assert got.startswith("CONTROL_OK"), f"{line!r}: {got}"
                return got

    def driver(self, req: dict) -> dict:
        out = subprocess.run(
            [str(CLIENT), self.sock, "raw", json.dumps(req)],
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert out.returncode == 0, out
        return json.loads(out.stdout)

    def wait_for(self, req: dict, ok, what: str) -> dict:
        deadline = time.monotonic() + 5
        while True:
            got = self.driver(req)
            if ok(got):
                return got
            assert time.monotonic() < deadline, f"{what}: {got}"
            time.sleep(0.05)

    def close(self) -> None:
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write("quit\n")
                self.proc.stdin.flush()
            except OSError:
                pass
            try:
                code = self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                raise
            assert code == 0, f"exit {code}"


def element(reply: dict, oid: int) -> dict:
    return next(e for e in reply["elements"] if e["id"] == oid)


def window_info(app: App) -> dict[str, str]:
    line = app.control("window-info")
    return dict(part.split("=", 1) for part in line.split() if "=" in part)


def check_snap(counter: Path, tmp: Path, scale: str, base: dict) -> None:
    png, tree = tmp / f"snap-{scale}.png", tmp / f"snap-{scale}.json"
    subprocess.run(
        [str(counter), "--snap", str(png), "--tree", str(tree)],
        env=env_for(scale),
        check=True,
        timeout=30,
    )
    s = float(scale)
    assert png_size(png) == (round(360 * s), round(180 * s)), (scale, png_size(png))
    assert logical_tree(tree) == base, f"logical tree changed at scale {scale}"


def check_counter(counter: Path, tmp: Path, scale: str) -> None:
    s = float(scale)
    app = App(counter, scale, tmp)
    try:
        info = window_info(app)
        assert float(info["content_scale"]) == s, info
        assert info["win"] == f"{round(360 * s)}x{round(180 * s)}", info

        btn = element(app.driver({"op": "inspect"}), 2)["bounds"]
        assert btn == {"x": 16, "y": 98, "width": 328, "height": 40}, btn

        # Bottom edge of the button: unscaled, it would miss below it.
        app.control("hover 180 134")
        hover = app.wait_for({"op": "hover"}, lambda r: r.get("id") == 2, "hover never reached the button")
        assert hover["point"] == {"x": 180, "y": 134}, hover

        app.control("click 180 134")
        app.wait_for(
            {"op": "inspect", "role": "counter.value"},
            lambda r: r["elements"][0]["text"] == "1",
            "click at a logical point did not press the button",
        )

        # A click just below the button presses nothing.
        app.control("click 180 142")
        time.sleep(0.2)
        val = app.driver({"op": "inspect", "role": "counter.value"})["elements"][0]["text"]
        assert val == "1", f"click below the button counted: {val}"

        app.control("resize 400x200")
        info = window_info(app)
        assert info["win"] == f"{round(400 * s)}x{round(200 * s)}", info
        btn = element(app.wait_for(
            {"op": "inspect"},
            lambda r: element(r, 2)["bounds"]["x"] == 36,
            "layout did not follow a logical resize",
        ), 2)["bounds"]
        # The counter centres its 328-point column in the 400x200 window.
        assert btn == {"x": 36, "y": 108, "width": 328, "height": 40}, btn
    finally:
        app.close()


def check_wheel(vlist: Path, tmp: Path, scale: str) -> float:
    app = App(vlist, scale, tmp)
    try:
        # Low in the list: unscaled at 1.5x or more, it would be outside.
        app.control("wheel -3 200 340")
        got = app.wait_for(
            {"op": "scroll", "id": 100},
            lambda r: r["container"]["offset"]["y"] > 0,
            "wheel over the list did not scroll it",
        )
        return got["container"]["offset"]["y"]
    finally:
        app.close()


def main() -> int:
    global CLIENT
    BUILD.mkdir(parents=True, exist_ok=True)
    counter = build("examples/counter", "counter")
    vlist = build("examples/virtual-list", "virtual-list")
    CLIENT = build("examples/dagda-client", "dagda-client")

    with scratch_dir("dagda-scale-") as d:
        tmp = Path(d)
        base_tree = tmp / "base.json"
        subprocess.run(
            [str(counter), "--snap", str(tmp / "base.png"), "--tree", str(base_tree)],
            env=env_for("1"),
            check=True,
            timeout=30,
        )
        base = logical_tree(base_tree)
        offsets = {}
        for scale in SCALES:
            check_snap(counter, tmp, scale, base)
            check_counter(counter, tmp, scale)
            offsets[scale] = check_wheel(vlist, tmp, scale)
            print(f"ok scale {scale}")
        first = offsets[SCALES[0]]
        for scale, off in offsets.items():
            assert abs(off - first) < 0.5, f"wheel scrolled {off} at {scale}, {first} at 1x"

        # A refused override leaves the app at 1x with one warning.
        out = subprocess.run(
            [str(counter), "--snap", str(tmp / "bad.png")],
            env=dict(env_for("1"), DAGDA_CONTENT_SCALE="9"),
            capture_output=True,
            text=True,
            check=True,
            timeout=30,
        )
        assert png_size(tmp / "bad.png") == (360, 180)
        assert out.stderr.count("DAGDA_CONTENT_SCALE") == 1, out.stderr

    print("content scale: all checks passed")
    return 0


CLIENT = Path()

if __name__ == "__main__":
    sys.exit(main())
