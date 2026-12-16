#!/usr/bin/env python3
"""Software vs GPU pixel parity for filled curves (#319) and fractional rects (#329).

Checks:
  1. examples/renderer-parity at 1x and 2x: filled rounded rectangles, filled
     ellipses, stroked curves, translucent rounded rectangle, and non-raster
     rectangle fills at x = n+0.25, n+0.5, n+0.75 and a 1px separator at x = 207.6.
     Software and GPU (Metal on macOS, OpenGL on Linux) must have 0 differing
     pixels across the entire frame at both 1x and 2x.
  2. Exact pixel-centre snapping columns for x = 20.25, 80.5, 140.75, 207.6 at 1x and 2x.
  3. Live partial-repaint verification with DAGDA_DAMAGE_CHECK=1 via driver invoke,
     on software and on GPU (when live GPU capture is supported).
  4. examples/controls-gallery default entry (960x640): GPU --final-frame matches
     software --snap everywhere except label glyphs, including the toolbar
     separator at x=168, y=7..36 and all rounded controls, at 1x and 2x.
"""

import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import decode_png_rgb, run_client, stop_process

BG = (0xE8, 0xEC, 0xF2)
FRAC_25_COL = (0, 0, 128)
FRAC_50_COL = (30, 120, 70)
FRAC_75_COL = (160, 60, 40)
FRAC_SEP_COL = (52, 59, 72)


def pixel(buf: bytes, w: int, x: int, y: int):
    i = (y * w + x) * 3
    return (buf[i], buf[i + 1], buf[i + 2])


def compare_exact(label: str, sw_img, gpu_img):
    w1, h1, b1 = sw_img
    w2, h2, b2 = gpu_img
    assert (w1, h1) == (w2, h2), f"{label}: size mismatch {w1}x{h1} vs {w2}x{h2}"
    if b1 == b2:
        print(f"PASS {label}: 0 differing pixels ({w1}x{h1})")
        return
    diffs = 0
    first = None
    for y in range(h1):
        row_s = y * w1 * 3
        row_e = row_s + w1 * 3
        if b1[row_s:row_e] == b2[row_s:row_e]:
            continue
        for x in range(w1):
            i = row_s + x * 3
            if b1[i : i + 3] != b2[i : i + 3]:
                if first is None:
                    first = (x, y, tuple(b1[i : i + 3]), tuple(b2[i : i + 3]))
                diffs += 1
    raise AssertionError(f"{label}: {diffs} differing pixels, first at {first}")


def verify_fractional_columns(img, scale: int):
    w, h, buf = img
    # Under pixel-centre rule ceil(v - 0.5):
    #   x = 20.25, w = 36 -> 1x: [20, 56), 2x: [40, 112)
    #   x = 80.50, w = 36 -> 1x: [80, 116), 2x: [161, 233)
    #   x = 140.75, w = 36 -> 1x: [141, 177), 2x: [281, 353)
    #   x = 207.6, w = 1  -> 1x: [208, 209), 2x: [415, 417)
    y = 214 * scale
    expected = [
        ("frac.25", 20 if scale == 1 else 40, 56 if scale == 1 else 112, FRAC_25_COL),
        ("frac.50", 80 if scale == 1 else 161, 116 if scale == 1 else 233, FRAC_50_COL),
        ("frac.75", 141 if scale == 1 else 281, 177 if scale == 1 else 353, FRAC_75_COL),
        ("frac.sep", 208 if scale == 1 else 415, 209 if scale == 1 else 417, FRAC_SEP_COL),
    ]
    for name, x0, x1, col in expected:
        assert pixel(buf, w, x0 - 1, y) == BG, f"{name} {scale}x left outside ({x0-1},{y})={pixel(buf, w, x0-1, y)}"
        assert pixel(buf, w, x0, y) == col, f"{name} {scale}x left inside ({x0},{y})={pixel(buf, w, x0, y)}"
        assert pixel(buf, w, x1 - 1, y) == col, f"{name} {scale}x right inside ({x1-1},{y})={pixel(buf, w, x1-1, y)}"
        assert pixel(buf, w, x1, y) == BG, f"{name} {scale}x right outside ({x1},{y})={pixel(buf, w, x1, y)}"
    print(f"PASS fractional rect columns at {scale}x: all boundaries exact")


def check_parity_fixture(app: Path, out: Path, base_env: dict, video: str, gpu: str):
    mac = sys.platform == "darwin"
    # Always test 1x (420x280) and 2x doubled canvas (840x560) on every host,
    # plus native HiDPI (DAGDA_SDL_HIGH_PIXEL_DENSITY=1) on macOS and Wayland.
    runs = [
        ("1x", "420x280", 0, 1),
        ("2x", "840x560", 0, 2),
    ]
    if mac or video == "wayland":
        runs.append(("2x-hidpi", "420x280", 1, None))

    for tag, size, density, expected_scale in runs:
        sw_dir = out / f"sw-{tag}"
        gpu_dir = out / f"gpu-{tag}"
        sw_dir.mkdir(exist_ok=True)
        gpu_dir.mkdir(exist_ok=True)
        sw_video = video if density == 1 else "dummy"
        sw_env = dict(base_env, SDL_VIDEODRIVER=sw_video, SDL_RENDER_DRIVER="software",
                      DAGDA_SDL_HIGH_PIXEL_DENSITY=str(density))
        gpu_env = dict(base_env, SDL_VIDEODRIVER=video, SDL_RENDER_DRIVER=gpu,
                       DAGDA_SDL_HIGH_PIXEL_DENSITY=str(density))
        subprocess.run([str(app), "--size", size, "--final-frame", str(sw_dir)],
                       env=sw_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
        subprocess.run([str(app), "--size", size, "--final-frame", str(gpu_dir)],
                       env=gpu_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
        sw_tree = json.loads((sw_dir / "tree.json").read_bytes())
        gpu_tree = json.loads((gpu_dir / "tree.json").read_bytes())
        assert sw_tree["pixels"] == gpu_tree["pixels"], (sw_tree["pixels"], gpu_tree["pixels"])
        sw_img = decode_png_rgb(sw_dir / "frame.png")
        gpu_img = decode_png_rgb(gpu_dir / "frame.png")
        scale = expected_scale if expected_scale is not None else int(round(sw_tree["scale"]["x"]))
        if scale in (1, 2):
            verify_fractional_columns(sw_img, scale)
        compare_exact(f"renderer-parity {gpu} {tag}", sw_img, gpu_img)


def check_partial_repaint(app: Path, client: Path, out: Path, base_env: dict, video: str, gpu: str):
    """Toggle the badge live under DAGDA_DAMAGE_CHECK=1 and compare GPU vs software."""
    for tag, size in (("1x", "420x280"), ("2x", "840x560")):
        caps = {}
        for name, drv, vid in (("software", "software", "dummy"), (gpu, gpu, video)):
            with tempfile.TemporaryDirectory(dir="/tmp", prefix="dg-rp-") as tmp:
                sock = Path(tmp) / "app.sock"
                env = dict(base_env, SDL_VIDEODRIVER=vid, SDL_RENDER_DRIVER=drv,
                           DAGDA_SDL_HIGH_PIXEL_DENSITY="0", DAGDA_DAMAGE_CHECK="1")
                p = subprocess.Popen([str(app), "--size", size, "--socket", str(sock)],
                                     env=env, stdout=subprocess.DEVNULL)
                try:
                    for _ in range(200):
                        if sock.is_socket() or p.poll() is not None:
                            break
                        time.sleep(0.05)
                    assert sock.is_socket(), f"{name} {tag}: socket did not appear"
                    code, reply = run_client(client, sock, "invoke", "11", "activate")
                    assert code == 0 and reply["ok"], reply
                    shot = out / f"partial-{name}-{tag}.png"
                    code, _ = run_client(client, sock, "capture", "--out", str(shot))
                    assert code == 0
                    caps[name] = decode_png_rgb(shot)
                finally:
                    stop_process(p)
        compare_exact(f"renderer-parity partial repaint {gpu} {tag}", caps["software"], caps[gpu])


def check_controls_gallery(gallery: Path, out: Path, base_env: dict, video: str, gpu: str):
    """Default controls-gallery entry: GPU matches software everywhere except label glyphs."""
    mac = sys.platform == "darwin"
    runs = [("1x", 0, 1)]
    if mac or video == "wayland":
        runs.append(("2x", 1, 2))
    for tag, density, scale in runs:
        sw_png = out / f"gallery-sw-{tag}.png"
        sw_tree_path = out / f"gallery-sw-{tag}.json"
        gpu_dir = out / f"gallery-gpu-{tag}"
        gpu_dir.mkdir(exist_ok=True)
        sw_video = video if density == 1 else "dummy"
        sw_env = dict(base_env, SDL_VIDEODRIVER=sw_video, SDL_RENDER_DRIVER="software",
                      DAGDA_SDL_HIGH_PIXEL_DENSITY=str(density))
        gpu_env = dict(base_env, SDL_VIDEODRIVER=video, SDL_RENDER_DRIVER=gpu,
                       DAGDA_SDL_HIGH_PIXEL_DENSITY=str(density))
        subprocess.run([str(gallery), "--size", "960x640", "--snap", str(sw_png), "--tree", str(sw_tree_path)],
                       env=sw_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
        subprocess.run([str(gallery), "--size", "960x640", "--final-frame", str(gpu_dir)],
                       env=gpu_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
        tree = json.loads(sw_tree_path.read_bytes())
        w1, h1, b1 = decode_png_rgb(sw_png)
        w2, h2, b2 = decode_png_rgb(gpu_dir / "frame.png")
        assert (w1, h1) == (w2, h2), ((w1, h1), (w2, h2))

        # Collect label boxes (kind == "label") as the only allowed glyph exclusion.
        sx = tree["scale"]["x"]
        sy = tree["scale"]["y"]
        label_boxes = []
        for el in tree["elements"]:
            if el["kind"] == "label":
                b = el["bounds"]
                label_boxes.append((
                    int(b["x"] * sx) - 2,
                    int(b["y"] * sy) - 2,
                    int((b["x"] + b["width"]) * sx) + 2,
                    int((b["y"] + b["height"]) * sy) + 2,
                ))

        def in_label(x: int, y: int) -> bool:
            for x0, y0, x1, y1 in label_boxes:
                if x0 <= x <= x1 and y0 <= y <= y1:
                    return True
            return False

        # Toolbar separator column x=168 (1x) must be painted and match exactly.
        if scale == 1:
            bg_col = pixel(b1, w1, 160, 15)
            sep_col = pixel(b1, w1, 168, 15)
            assert sep_col != bg_col, f"toolbar separator missing on software at (168,15): {sep_col}"

        diffs = 0
        first = None
        for y in range(h1):
            row_s = y * w1 * 3
            row_e = row_s + w1 * 3
            if b1[row_s:row_e] == b2[row_s:row_e]:
                continue
            for x in range(w1):
                i = row_s + x * 3
                if b1[i : i + 3] != b2[i : i + 3] and not in_label(x, y):
                    if first is None:
                        first = (x, y, tuple(b1[i : i + 3]), tuple(b2[i : i + 3]))
                    diffs += 1
        assert diffs == 0, f"controls-gallery {gpu} {tag}: {diffs} non-label pixels differ, first at {first}"
        print(f"PASS controls-gallery default {gpu} {tag}: 0 differing non-label pixels ({w1}x{h1})")


def main():
    out = ROOT / "build/renderer-parity-check"
    out.mkdir(parents=True, exist_ok=True)
    for name in ("renderer-parity", "dagda-client", "controls-gallery"):
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples" / name),
             f"-collection:dagda={ROOT}", f"-out:{out / name}"],
            check=True,
        )
    app = out / "renderer-parity"
    client = out / "dagda-client"
    gallery = out / "controls-gallery"
    base_env = dict(
        os.environ,
        DAGDA_FONT=str(ROOT / "tests/fonts/dejavu/DejaVuSans.ttf"),
        DAGDA_FONT_SYSTEM="0",
        SDL_AUDIODRIVER="dummy",
        DAGDA_DAMAGE_CHECK="1",
    )
    mac = sys.platform == "darwin"
    video, gpu = ("cocoa", "metal") if mac else (os.environ.get("DAGDA_GPU_VIDEO", "offscreen"), "opengl")
    check_parity_fixture(app, out, base_env, video, gpu)
    check_partial_repaint(app, client, out, base_env, video, gpu)
    check_controls_gallery(gallery, out, base_env, video, gpu)


if __name__ == "__main__":
    main()
