#!/usr/bin/env python3
"""End-to-end acceptance test for smooth images, asynchronous decode and
avatar masks (#343).

1. Software frames at 1x and 2x: nearest images keep their source colours,
   smooth ones blend; circle and rounded avatars have anti-aliased edges;
   the 20-megapixel JPEG decoded on a worker shows its pixels (headless
   runs wait for asynchronous decodes) at its decode-time size.
2. Exact pixel parity in every image region between the software renderer
   and a GPU renderer at 1x and 2x: offscreen/opengl on Linux, cocoa/metal
   on macOS (skipped when the renderer cannot run here).
3. Frame times while the JPEG decodes, read with the driver's perf op
   from an -o:speed build. The frames between the decode being queued
   (frame 1) and the result being swapped in (the rebuild that changes
   photo.status) are compared with the --sync-decode control, which
   decodes on the host thread: the async worst must be under a quarter
   of the sync worst. The check is relative, not a fixed budget, so a
   slow shared runner scales both sides; the first paint of the large
   smooth surface is not decode work and is left out.
"""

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
SYNC_RATIO = 4  # the sync worst frame must be at least 4x the async worst
STATUS_ID = 15  # photo.status: its text changes in the rebuild that swaps the photo in

BG = (236, 238, 242)
FACE_BACK = (90, 140, 210)
FACE_SKIN = (240, 200, 160)
FACE_EYE = (40, 40, 60)
FACE_MOUTH = (150, 60, 60)
ICON = (30, 60, 140)
PLACEHOLDER = (120, 130, 150)
SUN = (255, 214, 90)
SMALL_SKINS = [(250, 220, 190), (200, 150, 110), (170, 120, 90), (245, 205, 170)]

# Canvas rectangles (x, y, w, h) of every element that paints an image.
IMAGE_RECTS = {
    "avatar.nearest": (16, 16, 72, 72),
    "avatar.smooth": (96, 16, 72, 72),
    "avatar.circle": (176, 16, 72, 72),
    "avatar.rounded": (256, 16, 72, 72),
    "avatar.photo_circle": (336, 16, 72, 72),
    "icon.nearest": (416, 16, 72, 72),
    "icon.smooth": (496, 16, 72, 72),
    "avatar.small_1": (16, 104, 32, 32),
    "avatar.small_2": (56, 104, 32, 32),
    "avatar.small_3": (96, 104, 32, 32),
    "avatar.small_4": (136, 104, 32, 32),
    "photo.fit": (16, 152, 240, 200),
    "photo.large": (272, 104, 412, 248),
}


def read_png_rgb(path: Path):
    """Minimal dependency-free PNG decoder (8-bit RGB/RGBA, non-interlaced)."""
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
    assert bit_depth == 8 and color_type in (2, 6), f"unsupported PNG format: {bit_depth}/{color_type}"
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


class Frame:
    def __init__(self, path: Path, scale: int):
        self.w, self.h, self.buf = read_png_rgb(path)
        self.s = scale

    def dev(self, x, y):
        off = (y * self.w + x) * 3
        return tuple(self.buf[off : off + 3])

    def px(self, x, y):
        """Colour at canvas point (x, y): the device pixel whose centre it is."""
        return self.dev(int(x * self.s), int(y * self.s))

    def colours(self, rect, inset=0):
        x, y, w, h = rect
        s = self.s
        out = set()
        for dy in range((y + inset) * s, (y + h - inset) * s):
            for dx in range((x + inset) * s, (x + w - inset) * s):
                out.add(self.dev(dx, dy))
        return out


def close(a, b, tol):
    return all(abs(a[i] - b[i]) <= tol for i in range(3))


def build(out: Path, *extra):
    subprocess.run(
        [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/smooth-images"),
         f"-collection:dagda={ROOT}", f"-out:{out}", *extra],
        check=True,
    )


def check_frame(f: Frame, tree: dict):
    s = f.s
    tag = f"{s}x"
    # Nearest: only the face's own colours, at every scale.
    nearest = f.colours(IMAGE_RECTS["avatar.nearest"])
    palette = {FACE_BACK, FACE_SKIN, FACE_EYE, FACE_MOUTH}
    assert nearest <= palette, f"{tag}: nearest avatar has blended colours {sorted(nearest - palette)[:5]}"
    # Smooth: the same face, blended between its colours.
    smooth = f.colours(IMAGE_RECTS["avatar.smooth"])
    assert len(smooth - palette) >= 40, f"{tag}: smooth avatar blends only {len(smooth - palette)} colours"
    assert f.px(132, 52) == f.px(52, 52) == FACE_SKIN, (f.px(132, 52), f.px(52, 52))
    # Icon: nearest keeps two colours; smooth blends them.
    icon_n = f.colours(IMAGE_RECTS["icon.nearest"])
    assert icon_n <= {BG, ICON}, f"{tag}: nearest icon {sorted(icon_n)[:5]}"
    icon_s = f.colours(IMAGE_RECTS["icon.smooth"])
    assert len(icon_s - {BG, ICON}) >= 20, f"{tag}: smooth icon blends only {len(icon_s - {BG, ICON})} colours"
    # Circle and rounded avatars: the corner of the box is background, the
    # middle is the face, and the edge has partly covered pixels between
    # the background and the face's back colour.
    for name in ("avatar.circle", "avatar.rounded"):
        x, y, w, h = IMAGE_RECTS[name]
        assert f.px(x + 0.5, y + 0.5) == BG, f"{tag} {name}: corner {f.px(x + 0.5, y + 0.5)}"
        assert close(f.px(x + w / 2, y + h / 2), FACE_SKIN, 6), f"{tag} {name}: centre {f.px(x + w / 2, y + h / 2)}"
    cx, cy, cw, ch = IMAGE_RECTS["avatar.circle"]
    edge = set()
    for dy in range(cy * s, (cy + ch) * s):
        for dx in range(cx * s, (cx + cw) * s):
            p = f.dev(dx, dy)
            if p in (BG, FACE_BACK):
                continue
            # A blend of the two: every channel between them.
            if all(min(BG[i], FACE_BACK[i]) - 2 <= p[i] <= max(BG[i], FACE_BACK[i]) + 2 for i in range(3)):
                edge.add((dx, dy))
    assert len(edge) >= 40 * s, f"{tag}: circle avatar has only {len(edge)} anti-aliased edge pixels"
    # Small avatars: 64-pixel faces drawn at 32 points; the middle is skin.
    for i, skin in enumerate(SMALL_SKINS):
        x, y, w, h = IMAGE_RECTS[f"avatar.small_{i + 1}"]
        c = f.px(x + w / 2, y + h / 2 - 3)
        assert close(c, skin, 12), f"{tag} small_{i + 1}: {c} vs {skin}"
    # The 20 MP JPEG: decoded, not the placeholder, and its sun where the
    # Cover crop puts it (aspect 1600:1067 into 412x248, cropped at the
    # sides).
    x, y, w, h = IMAGE_RECTS["photo.large"]
    centre = f.px(x + w / 2, y + h / 2)
    assert not close(centre, PLACEHOLDER, 4), f"{tag}: photo still shows the placeholder"
    fitted_w = h * 1600 / 1067
    sun_x = x - (fitted_w - w) / 2 + 0.72 * fitted_w
    sun_y = y + 0.3 * h
    assert close(f.px(sun_x, sun_y), SUN, 10), f"{tag}: sun {f.px(sun_x, sun_y)}"
    # The fitted photo letterboxes over the background.
    fx, fy, fw, fh = IMAGE_RECTS["photo.fit"]
    assert f.px(fx + fw / 2, fy + 1) == BG
    status = next(e for e in tree["elements"] if e["role"] == "photo.status")
    assert status["text"] == "ready 1600x1067", status


# Nearest Stretch and Fit images keep the texture path they had before
# #343 (the renderer's own NEAREST filter), so they are left out of the
# parity check; every smooth image and every avatar is painted on the CPU.
GPU_NEAREST = {"avatar.nearest", "icon.nearest"}


def compare_regions(sw: Frame, gpu: Frame, what: str):
    assert (gpu.w, gpu.h) == (sw.w, sw.h), f"{what} size {(gpu.w, gpu.h)} vs software {(sw.w, sw.h)}"
    s = sw.s
    for name, (x, y, w, h) in IMAGE_RECTS.items():
        if name in GPU_NEAREST:
            continue
        for dy in range(y * s, (y + h) * s):
            for dx in range(x * s, (x + w) * s):
                a, b = sw.dev(dx, dy), gpu.dev(dx, dy)
                if a != b:
                    raise AssertionError(f"{name}: software {a} vs {what} {b} at device ({dx},{dy}), {s}x")


def gpu_env():
    if sys.platform == "darwin":
        return "metal", dict(os.environ, SDL_VIDEODRIVER="cocoa", SDL_RENDER_DRIVER="metal", SDL_AUDIODRIVER="dummy")
    return "opengl", dict(os.environ, SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy")


def client(client_bin: Path, sock: Path, *args) -> dict:
    out = subprocess.run([str(client_bin), str(sock), *args], capture_output=True, text=True, timeout=30)
    assert out.returncode == 0, f"dagda-client {' '.join(args)} failed: {out.stdout} {out.stderr}"
    return json.loads(out.stdout)


def decode_frames(app_bin: Path, client_bin: Path, tmp: Path, sync: bool):
    """Run the app on a socket and collect every perf frame until the photo
    is ready (or, for --sync-decode, for two seconds). Returns frames by
    serial and the status text."""
    sock = tmp / ("sync.sock" if sync else "async.sock")
    env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
    args = [str(app_bin), "--socket", str(sock)] + (["--sync-decode"] if sync else [])
    proc = subprocess.Popen(args, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    frames = {}
    status = ""
    try:
        for _ in range(200):
            if sock.exists():
                break
            time.sleep(0.05)
        assert sock.exists(), "app socket never appeared"
        deadline = time.time() + (2.0 if sync else 60.0)
        ready_seen = None
        while time.time() < deadline:
            perf = client(client_bin, sock, "perf", "--limit", "64")
            for fr in perf.get("frames", []):
                frames[fr["frame_serial"]] = fr
            st = client(client_bin, sock, "inspect", "photo.status")
            status = st["elements"][0]["text"]
            if status.startswith("ready") and ready_seen is None:
                ready_seen = time.time()
            if ready_seen is not None and time.time() - ready_seen > 0.3:
                break
            time.sleep(0.05)
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
    return frames, status


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-smooth-images-") as td:
        tmp = Path(td)
        app_bin = tmp / "smooth-images"
        fast_bin = tmp / "smooth-images-fast"
        client_bin = tmp / "dagda-client"
        build(app_bin)
        build(fast_bin, "-o:speed")
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples/dagda-client"),
             f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
        )

        # 1. Software frames at 1x and 2x.
        sw = {}
        for scale in (1, 2):
            d = tmp / f"sw_{scale}x"
            d.mkdir()
            env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
            subprocess.run(
                [str(app_bin), "--size", f"{700 * scale}x{400 * scale}", "--final-frame", str(d)],
                env=env, check=True, timeout=120,
            )
            f = Frame(d / "frame.png", scale)
            assert (f.w, f.h) == (700 * scale, 400 * scale), (f.w, f.h)
            tree = json.loads((d / "tree.json").read_text())
            check_frame(f, tree)
            sw[scale] = f

        # 2. Exact GPU parity in every image region.
        name, env = gpu_env()
        checked = []
        for scale in (1, 2):
            d = tmp / f"gpu_{scale}x"
            d.mkdir()
            run = subprocess.run(
                [str(app_bin), "--size", f"{700 * scale}x{400 * scale}", "--final-frame", str(d)],
                env=env, capture_output=True, text=True, timeout=120,
            )
            if run.returncode != 0 or not (d / "frame.png").exists():
                continue
            g = Frame(d / "frame.png", scale)
            if (g.w, g.h) != (sw[scale].w, sw[scale].h):
                print(f"e2e_smooth_images: {name} frame at {scale}x is {g.w}x{g.h} (window clamped by the display); skipped")
                continue
            compare_regions(sw[scale], g, name)
            checked.append(f"{scale}x")
        parity = f"exact {name} parity at {' and '.join(checked)}" if checked else f"{name} unavailable on this host"

        # 3. Frame times while the 20 MP JPEG decodes (-o:speed build).
        frames, status = decode_frames(fast_bin, client_bin, tmp, sync=False)
        assert status.startswith("ready"), f"photo never became ready: {status}"
        serials = sorted(frames)
        assert serials and serials[0] <= 2, f"perf missed the first frames: {serials[:5]}"
        # Frame 1 builds the canvas and queues the decode. The rebuild that
        # swaps the result in changes photo.status; it also first paints the
        # large smooth surface, so it and everything after are left out.
        swap = next((sr for sr in serials if sr >= 2 and any(
            c["id"] == STATUS_ID for c in frames[sr].get("changed", []))), None)
        assert swap is not None, "no perf frame shows the photo being swapped in"
        decoding = [frames[sr] for sr in serials if 2 <= sr < swap]
        assert len(decoding) >= 5, f"only {len(decoding)} frames while decoding (swap at {swap})"
        worst = max(decoding, key=lambda fr: fr["total_us"])

        sync_frames, _ = decode_frames(fast_bin, client_bin, tmp, sync=True)
        assert sync_frames, "no frames from the --sync-decode control"
        sync_worst = max(sync_frames.values(), key=lambda fr: fr["total_us"])
        # Negative control: decoding on the host thread stalls a frame well
        # beyond any frame of the asynchronous run.
        assert sync_worst["total_us"] >= SYNC_RATIO * worst["total_us"], (
            f"async worst {worst['total_us']} us (frame {worst['frame_serial']}) is not under "
            f"1/{SYNC_RATIO} of the sync worst {sync_worst['total_us']} us")

        print(
            "e2e_smooth_images: OK (nearest vs smooth, circle and rounded avatars with anti-aliased edges, "
            f"20 MP JPEG decoded at 1600x1067 at 1x and 2x; {parity}; "
            f"async decode: {len(decoding)} frames before the swap at frame {swap}, worst {worst['total_us']} us; "
            f"sync control: worst {sync_worst['total_us']} us, {sync_worst['total_us'] / max(worst['total_us'], 1):.0f}x)")


if __name__ == "__main__":
    main()
