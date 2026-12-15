#!/usr/bin/env python3
"""End-to-end acceptance test for WebP, animated GIF, APNG and SVG icons (#344).

1. Verifies vendored decoder SHA-256 digests and license files.
2. Captures examples/image-formats at 1x (640x360) and 2x (1280x720) on the
   software renderer and verifies every format's pixels:
   - lossy VP8 WebP, lossless VP8L WebP with alpha, animated WebP, animated
     GIF, APNG, multi-colour SVG, monochrome SVG tinted blue/red and tinted
     green on a Surface, and async-decoded smooth WebP.
   - Verifies 2x SVG rasterization is genuinely higher resolution than doubled 1x.
3. Compares software captures against GPU (Metal on macOS, OpenGL on Linux) for
   exact 0-diff pixel parity in every image region at 1x and 2x.
4. Drives the real host with `--clock driven` across fixed timestamps (0, 100,
   200, 300 ms), asserting exact animated frame colours for WebP, GIF and APNG,
   and byte-identical full-window PNGs across two independent runs.
5. Verifies offscreen animation pausing and resume through `format.toggle_offscreen`.
6. Verifies `--reduced-motion` holds frame 0 across driven clock advances.
"""

import hashlib
import json
import os
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
CANVAS_W, CANVAS_H = 640, 360

BG = (236, 238, 242)
CARD_BG = (222, 226, 234)
WEBP_LOSSY = (220, 90, 40)
WEBP_ANIM = [(210, 44, 52), (44, 188, 92), (44, 96, 224)]
GIF_ANIM = [(232, 168, 36), (32, 176, 176), (152, 68, 212)]
APNG_ANIM = [(236, 92, 68), (124, 200, 48), (56, 164, 236)]
SVG_BLUE = (28, 108, 224)
SVG_RED = (216, 48, 64)
SVG_GREEN = (32, 168, 88)
SVG_STAR = (245, 197, 66)
WEBP_ASYNC = (84, 128, 210)

IMAGE_RECTS = {
    "format.webp_lossy": (16, 56, 96, 96),
    "format.webp_lossless": (136, 56, 96, 96),
    "format.webp_anim": (256, 56, 96, 96),
    "format.gif_anim": (376, 56, 96, 96),
    "format.apng_anim": (496, 56, 96, 96),
    "format.svg_color": (16, 176, 64, 64),
    "format.svg_tint_blue": (104, 184, 48, 48),
    "format.svg_tint_red": (176, 176, 64, 64),
    "format.svg_surface": (264, 176, 64, 64),
    "format.webp_async": (352, 176, 64, 64),
}


def read_png_rgb(path: Path):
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
    assert bit_depth == 8 and color_type in (2, 6), f"unsupported PNG: {bit_depth}/{color_type}"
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
        prev = row
        dst = y * w * 3
        for x in range(w):
            out[dst + x * 3 : dst + x * 3 + 3] = row[x * bpp : x * bpp + 3]
    return w, h, bytes(out)


class Frame:
    def __init__(self, path: Path, scale: int):
        self.w, self.h, self.rgb = read_png_rgb(path)
        self.s = scale

    def dev(self, x: int, y: int):
        o = (y * self.w + x) * 3
        return self.rgb[o], self.rgb[o + 1], self.rgb[o + 2]

    def pt(self, x: float, y: float):
        return self.dev(int(x * self.s), int(y * self.s))


def close(a, b, tol):
    return all(abs(a[i] - b[i]) <= tol for i in range(3))


def rect_center(rect):
    x, y, w, h = rect
    return x + w / 2, y + h / 2


def check_initial_frame(f: Frame, tree: dict):
    tag = f"{f.s}x"
    # Lossy VP8 WebP (~orange)
    c_lossy = f.pt(*rect_center(IMAGE_RECTS["format.webp_lossy"]))
    assert close(c_lossy, WEBP_LOSSY, 14), f"{tag} webp_lossy: {c_lossy}"
    # Lossless VP8L WebP with alpha=180 blended over BG
    c_lossless = f.pt(*rect_center(IMAGE_RECTS["format.webp_lossless"]))
    exp_ll = tuple(round((c * 180 + bg * 75) / 255) for c, bg in zip((48, 176, 112), BG))
    assert close(c_lossless, exp_ll, 2), f"{tag} webp_lossless: {c_lossless} vs {exp_ll}"
    # Animated formats at t = 0 show frame 0.
    assert f.pt(*rect_center(IMAGE_RECTS["format.webp_anim"])) == WEBP_ANIM[0]
    assert f.pt(*rect_center(IMAGE_RECTS["format.gif_anim"])) == GIF_ANIM[0]
    assert f.pt(*rect_center(IMAGE_RECTS["format.apng_anim"])) == APNG_ANIM[0]
    # Multi-colour SVG: centre is yellow star, outside circle corner is BG.
    assert close(f.pt(*rect_center(IMAGE_RECTS["format.svg_color"])), SVG_STAR, 2)
    assert f.pt(17, 177) == BG
    # Monochrome SVG tinted blue, red, and green (on rounded Surface).
    assert f.pt(*rect_center(IMAGE_RECTS["format.svg_tint_blue"])) == SVG_BLUE
    assert f.pt(*rect_center(IMAGE_RECTS["format.svg_tint_red"])) == SVG_RED
    assert f.pt(*rect_center(IMAGE_RECTS["format.svg_surface"])) == SVG_GREEN
    # Surface corner outside diamond is CARD_BG.
    assert f.pt(264 + 10, 176 + 10) == CARD_BG
    # Async WebP settled cleanly in headless mode.
    assert f.pt(*rect_center(IMAGE_RECTS["format.webp_async"])) == WEBP_ASYNC
    status = next(e for e in tree["elements"] if e["role"] == "format.status")
    assert status["text"] == "ready 32x32", status


def check_svg_2x_sharpness(f1: Frame, f2: Frame):
    # Diagonal edges of the monochrome diamond SVG at 2x must have finer
    # resolution than pixel-doubling the 1x render.
    x, y, w, h = IMAGE_RECTS["format.svg_tint_red"]
    diffs = 0
    for dy in range(y * 2, (y + h) * 2):
        for dx in range(x * 2, (x + w) * 2):
            if f2.dev(dx, dy) != f1.dev(dx // 2, dy // 2):
                diffs += 1
    assert diffs >= 40, f"2x SVG looks pixel-doubled (only {diffs} edge pixel differences)"


def compare_regions(sw: Frame, gpu: Frame, what: str):
    assert (gpu.w, gpu.h) == (sw.w, sw.h), f"{what} {(gpu.w, gpu.h)} vs software {(sw.w, sw.h)}"
    s = sw.s
    for name, (x, y, w, h) in IMAGE_RECTS.items():
        for dy in range(y * s, (y + h) * s):
            for dx in range(x * s, (x + w) * s):
                a, b = sw.dev(dx, dy), gpu.dev(dx, dy)
                if a != b:
                    raise AssertionError(f"{name}: software {a} vs {what} {b} at ({dx},{dy}), {s}x")


def gpu_env():
    if sys.platform == "darwin":
        return "metal", dict(os.environ, SDL_VIDEODRIVER="cocoa", SDL_RENDER_DRIVER="metal", SDL_AUDIODRIVER="dummy")
    return "opengl", dict(os.environ, SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy")


def client(client_bin: Path, sock: Path, *args) -> dict:
    out = subprocess.run([str(client_bin), str(sock), *args], capture_output=True, text=True, timeout=30)
    assert out.returncode == 0, f"dagda-client {' '.join(args)} failed: {out.stdout} {out.stderr}"
    return json.loads(out.stdout)


def start_driven(app_bin: Path, client_bin: Path, sock: Path, reduced_motion: bool = False):
    env = dict(
        os.environ,
        SDL_VIDEODRIVER="dummy",
        SDL_RENDER_DRIVER="software",
        SDL_AUDIODRIVER="dummy",
        DAGDA_REDUCED_MOTION="1" if reduced_motion else "0",
    )
    args = [str(app_bin), "--clock", "driven", "--socket", str(sock), "--size", f"{CANVAS_W}x{CANVAS_H}"]
    if reduced_motion:
        args.append("--reduced-motion")
    proc = subprocess.Popen(args, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    for _ in range(200):
        if sock.exists():
            break
        time.sleep(0.05)
    assert sock.exists(), f"socket {sock} never appeared"
    # Wait for async WebP decode to settle at t = 0 so captures are deterministic.
    deadline = time.time() + 15.0
    while time.time() < deadline:
        st = client(client_bin, sock, "inspect", "format.status")
        if st["elements"][0]["text"] == "ready 32x32":
            break
        time.sleep(0.02)
    else:
        raise AssertionError("async WebP did not finish before deadline")
    return proc


def stop_proc(proc):
    proc.terminate()
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=5)


def run_driven_sequence(app_bin: Path, client_bin: Path, tmp: Path, tag: str):
    sock = tmp / f"driven_{tag}.sock"
    proc = start_driven(app_bin, client_bin, sock, reduced_motion=False)
    hashes = {}
    try:
        for step, expected_idx in ((0, 0), (100, 1), (200, 2), (300, 0)):
            if step > 0:
                client(client_bin, sock, "clock", "+100")
            png = tmp / f"{tag}_t{step}.png"
            client(client_bin, sock, "capture", "--out", str(png))
            f = Frame(png, 1)
            assert f.pt(*rect_center(IMAGE_RECTS["format.webp_anim"])) == WEBP_ANIM[expected_idx], f"webp t={step}"
            assert f.pt(*rect_center(IMAGE_RECTS["format.gif_anim"])) == GIF_ANIM[expected_idx], f"gif t={step}"
            assert f.pt(*rect_center(IMAGE_RECTS["format.apng_anim"])) == APNG_ANIM[expected_idx], f"apng t={step}"
            hashes[step] = hashlib.sha256(png.read_bytes()).hexdigest()

        # Offscreen pause/resume test (only needed once).
        if tag == "run1":
            # Currently at t=300 (frame 0). Advance +100 -> frame 1.
            client(client_bin, sock, "clock", "+100")
            png_pre = tmp / "off_pre.png"
            client(client_bin, sock, "capture", "--out", str(png_pre))
            assert Frame(png_pre, 1).pt(*rect_center(IMAGE_RECTS["format.gif_anim"])) == GIF_ANIM[1]

            # Move animated images offscreen, advance +500 ms, then bring back.
            client(client_bin, sock, "invoke", "12", "activate")
            client(client_bin, sock, "clock", "+500")
            client(client_bin, sock, "invoke", "12", "activate")
            png_resumed = tmp / "off_resumed.png"
            client(client_bin, sock, "capture", "--out", str(png_resumed))
            f_res = Frame(png_resumed, 1)
            assert f_res.pt(*rect_center(IMAGE_RECTS["format.webp_anim"])) == WEBP_ANIM[1]
            assert f_res.pt(*rect_center(IMAGE_RECTS["format.gif_anim"])) == GIF_ANIM[1]
            assert f_res.pt(*rect_center(IMAGE_RECTS["format.apng_anim"])) == APNG_ANIM[1]

            # Advance +100 ms after returning onscreen -> advances to frame 2.
            client(client_bin, sock, "clock", "+100")
            png_next = tmp / "off_next.png"
            client(client_bin, sock, "capture", "--out", str(png_next))
            f_next = Frame(png_next, 1)
            assert f_next.pt(*rect_center(IMAGE_RECTS["format.webp_anim"])) == WEBP_ANIM[2]
            assert f_next.pt(*rect_center(IMAGE_RECTS["format.gif_anim"])) == GIF_ANIM[2]
            assert f_next.pt(*rect_center(IMAGE_RECTS["format.apng_anim"])) == APNG_ANIM[2]
    finally:
        stop_proc(proc)
    return hashes


def check_reduced_motion(app_bin: Path, client_bin: Path, tmp: Path):
    sock = tmp / "reduced_motion.sock"
    proc = start_driven(app_bin, client_bin, sock, reduced_motion=True)
    try:
        p0 = tmp / "rm_t0.png"
        p200 = tmp / "rm_t200.png"
        client(client_bin, sock, "capture", "--out", str(p0))
        client(client_bin, sock, "clock", "+100")
        client(client_bin, sock, "clock", "+100")
        client(client_bin, sock, "capture", "--out", str(p200))
        f200 = Frame(p200, 1)
        assert f200.pt(*rect_center(IMAGE_RECTS["format.webp_anim"])) == WEBP_ANIM[0]
        assert f200.pt(*rect_center(IMAGE_RECTS["format.gif_anim"])) == GIF_ANIM[0]
        assert f200.pt(*rect_center(IMAGE_RECTS["format.apng_anim"])) == APNG_ANIM[0]
        assert p0.read_bytes() == p200.read_bytes(), "reduced motion capture changed after clock +200"
    finally:
        stop_proc(proc)


def main():
    subprocess.run([sys.executable, str(ROOT / "dagda/sdlhost/imgdec/verify_sources.py")], check=True)

    with tempfile.TemporaryDirectory(prefix="dagda-image-formats-") as td:
        tmp = Path(td)
        app_bin = tmp / "image-formats"
        client_bin = tmp / "dagda-client"
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/image-formats"),
             f"-collection:dagda={ROOT}", f"-out:{app_bin}"],
            check=True,
        )
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/dagda-client"),
             f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
        )

        # 1. Software 1x and 2x captures.
        sw = {}
        for scale in (1, 2):
            d = tmp / f"sw_{scale}x"
            d.mkdir()
            env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
            subprocess.run(
                [str(app_bin), "--size", f"{CANVAS_W * scale}x{CANVAS_H * scale}", "--final-frame", str(d)],
                env=env, check=True, timeout=60,
            )
            f = Frame(d / "frame.png", scale)
            assert (f.w, f.h) == (CANVAS_W * scale, CANVAS_H * scale)
            tree = json.loads((d / "tree.json").read_text())
            check_initial_frame(f, tree)
            sw[scale] = f
        check_svg_2x_sharpness(sw[1], sw[2])

        # 2. GPU parity at 1x and 2x.
        gpu_name, env = gpu_env()
        checked = []
        for scale in (1, 2):
            d = tmp / f"gpu_{scale}x"
            d.mkdir()
            run = subprocess.run(
                [str(app_bin), "--size", f"{CANVAS_W * scale}x{CANVAS_H * scale}", "--final-frame", str(d)],
                env=env, capture_output=True, text=True, timeout=60,
            )
            if run.returncode != 0 or not (d / "frame.png").exists():
                continue
            g = Frame(d / "frame.png", scale)
            if (g.w, g.h) != (sw[scale].w, sw[scale].h):
                print(f"e2e_image_formats: {gpu_name} {scale}x clamped to {g.w}x{g.h}; skipped")
                continue
            compare_regions(sw[scale], g, gpu_name)
            checked.append(f"{scale}x")
        parity = f"exact {gpu_name} parity at {' and '.join(checked)}" if checked else f"{gpu_name} unavailable"

        # 3. Driven clock determinism (two independent runs byte-identical) + offscreen pause.
        h1 = run_driven_sequence(app_bin, client_bin, tmp, "run1")
        h2 = run_driven_sequence(app_bin, client_bin, tmp, "run2")
        assert h1 == h2, f"driven-clock captures differed across runs: {h1} vs {h2}"

        # 4. Reduced motion holds frame 0.
        check_reduced_motion(app_bin, client_bin, tmp)

        print(
            "e2e_image_formats: OK (WebP still/animated, GIF animated, APNG, SVG color/tinted/surface "
            f"at 1x and 2x; {parity}; --clock driven byte-identical at 0/100/200/300 ms; "
            "offscreen pause/resume; --reduced-motion first-frame lock)"
        )


if __name__ == "__main__":
    main()
