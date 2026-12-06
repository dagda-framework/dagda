#!/usr/bin/env python3
"""Window capture and headless snapshots on the counter (issue #146).

    python3 examples/counter/tests/capture_test.py [evidence-dir]

1. Two headless runs (`counter --snap a.png --tree a.json`) write
   byte-identical PNGs, and the label's drawn_pixels in the tree frame the
   label box painted in the PNG.
2. A running window (`--socket --control-stdin`) answers `tree` and
   `capture` through a separate dagda-client: the whole window, one element,
   an unknown ID, and captures that change after a driver invoke and after an
   injected click. With the software renderer, the driver capture equals the
   headless snapshot byte for byte.

Runs on Linux, macOS and Windows. The window uses SDL_VIDEODRIVER (dummy by
default); the evidence PNGs and trees are kept in the evidence directory,
binaries and the socket go in temporary directories removed on exit.
"""

import contextlib
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import DeadlineLineReader, decode_png_rgb, stop_process  # noqa: E402

ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
EXE = ".exe" if os.name == "nt" else ""
LABEL, BUTTON = 1, 2


def check(name: str, ok: bool, detail="") -> None:
    print(f"{'PASS' if ok else 'FAIL'} {name}" + (f": {detail}" if detail and not ok else ""))
    if not ok:
        raise SystemExit(1)


def px(img, x: int, y: int) -> tuple:
    w, _, rgb = img
    i = (y * w + x) * 3
    return tuple(rgb[i:i + 3])


def headless(app: Path, out: Path, name: str, env: dict) -> tuple[bytes, dict]:
    png, tree = out / f"{name}.png", out / f"{name}.json"
    proc = subprocess.run([str(app), "--snap", str(png), "--tree", str(tree)], env=env, capture_output=True, timeout=30)
    check(f"headless {name} exits 0", proc.returncode == 0, proc.stderr.decode(errors="replace"))
    return png.read_bytes(), json.loads(tree.read_text())


def client(bin_: Path, sock: Path, *args) -> dict:
    proc = subprocess.run([str(bin_), str(sock), *map(str, args)], capture_output=True, timeout=10)
    return json.loads(proc.stdout)


def main() -> int:
    out = (Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / "counter-capture-146").resolve()
    out.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with contextlib.ExitStack() as stack:
        bin_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dagda-capture-bin.")))
        sock_dir = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dagda-capture.")))
        app, cli = bin_dir / f"counter{EXE}", bin_dir / f"dagda-client{EXE}"
        for name, path in (("counter", app), ("dagda-client", cli)):
            subprocess.check_call([ODIN, "build", f"examples/{name}", "-collection:dagda=.", f"-out:{path}"], cwd=ROOT)

        # 1. Headless: no SDL_VIDEODRIVER, so the host picks offscreen (or
        # dummy) and the software renderer itself.
        henv = {k: v for k, v in env.items() if k not in ("SDL_VIDEODRIVER", "SDL_RENDER_DRIVER")}
        png_a, tree_a = headless(app, out, "headless-a", henv)
        png_b, tree_b = headless(app, out, "headless-b", henv)
        check("two headless runs write byte-identical PNGs", png_a == png_b)
        check("two headless runs write identical trees", tree_a == tree_b)
        check("PNG signature", png_a[:8] == b"\x89PNG\r\n\x1a\n")
        img = decode_png_rgb(out / "headless-a.png")
        check("PNG size is the tree's pixel size",
              (img[0], img[1]) == (tree_a["pixels"]["width"], tree_a["pixels"]["height"]), (img[0], img[1], tree_a["pixels"]))
        label = next(el for el in tree_a["elements"] if el["id"] == LABEL)
        check("tree: label is drawn where it is declared", label["drawn"] == label["bounds"], label)
        d = label["drawn_pixels"]
        mid = d["y"] + d["height"] // 2
        left, right = d["x"], d["x"] + d["width"] - 1
        check("pixels: the label box border is on drawn_pixels' left and right columns",
              px(img, left, mid) != px(img, left - 1, mid) and px(img, right, mid) != px(img, right + 1, mid)
              and px(img, left, mid) == px(img, right, mid), (px(img, left - 1, mid), px(img, left, mid), px(img, right, mid), px(img, right + 1, mid)))

        # 2. A running window, driven by a separate client.
        os.chmod(sock_dir, 0o700)
        sock = sock_dir / "counter.sock"
        wenv = dict(env)
        wenv.setdefault("SDL_VIDEODRIVER", "dummy")
        wenv["SDL_RENDER_DRIVER"] = "software"
        proc = subprocess.Popen([str(app), "--socket", str(sock), "--control-stdin"], env=wenv,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, cwd=ROOT)
        try:
            reader = DeadlineLineReader(proc.stdout)
            ready = reader.read_line("startup", timeout=10.0)
            check("window listening", ready == f"Listening {sock}", ready)

            def control(cmd: str) -> None:
                proc.stdin.write((cmd + "\n").encode())
                proc.stdin.flush()
                line = reader.read_line(f"control {cmd}")
                assert line.startswith("CONTROL_OK"), line

            tree = client(cli, sock, "tree")
            same = lambda t: {k: v for k, v in t.items() if k != "frame_serial"}  # window events may rebuild
            check("driver tree matches the headless tree", same(tree) == same(tree_a))
            full = client(cli, sock, "capture", "--out", out / "driver-full.png")
            check("driver capture of the whole window", full.get("ok") is True and full["rect_pixels"] == {"x": 0, "y": 0, **tree["pixels"]}, full)
            check("driver capture equals the headless snapshot (software renderer)",
                  (out / "driver-full.png").read_bytes() == png_a)
            before = client(cli, sock, "capture", LABEL, "--out", out / "label-0.png")
            check("capture by id is cropped to drawn_pixels",
                  before.get("ok") is True and before["rect_pixels"] == d and before["rect"] == label["drawn"]
                  and (before["width"], before["height"]) == (d["width"], d["height"]), before)
            check("unknown id", client(cli, sock, "capture", 99) == {"ok": False, "error": "Unknown_Object"})

            check("driver invoke", client(cli, sock, "invoke", BUTTON, "activate").get("ok") is True)
            after = client(cli, sock, "capture", LABEL, "--out", out / "label-1.png")
            check("the label's pixels change after the invoke, at a newer frame",
                  (out / "label-1.png").read_bytes() != (out / "label-0.png").read_bytes() and after["frame_serial"] > before["frame_serial"])

            b = next(el for el in tree["elements"] if el["id"] == BUTTON)["bounds"]
            control(f"click {b['x'] + b['width'] / 2:.2f} {b['y'] + b['height'] / 2:.2f}")
            value = client(cli, sock, "inspect", "counter.value")["elements"][0]["text"]
            client(cli, sock, "capture", LABEL, "--out", out / "label-2.png")
            check("an injected click is captured too", value == "2" and (out / "label-2.png").read_bytes() != (out / "label-1.png").read_bytes(), value)
            control("quit")
            check("window exits 0", proc.wait(timeout=5) == 0)
        finally:
            stop_process(proc)
    print(f"All capture checks passed. Evidence: {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
