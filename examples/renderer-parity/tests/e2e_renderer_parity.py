#!/usr/bin/env python3
"""Software vs GPU pixel parity for fractional rects (#329) and bounded curve tolerance (#319).

Checks:
  1. examples/renderer-parity at 1x and 2x: opaque snapped fractional rectangle
     fills (x = n+0.25, n+0.5, n+0.75, and 1px separator at x = 207.6) and
     opaque shape interiors must have 0 differing pixels (including 1px snapped-
     edge margins); white anti-aliased rounded/ellipse edges differ by at most
     1 level per channel; all other anti-aliased edges and translucent fills
     differ by at most 2 levels per channel (SDL3 software double truncation
     vs GPU float rounding); and the dashed filled rounded rectangle paints
     visible dashes above its fill on both software and GPU.
  2. Live partial-repaint verification with DAGDA_DAMAGE_CHECK=1 via driver
     invoke on software and GPU at 1x and 2x.
  3. examples/controls-gallery Buttons page (960x640): toolbar separator at
     x=212 (1x) / x=423 (2x) and opaque background strips match software
     with 0 diff; max diff <= 2 per channel across the entire frame.
  3b. The default theme as shipped (bundled Inter) on the gallery's Overview
     and Buttons pages in light and dark: max diff <= 2 per channel, except
     stroked marks (check mark, dropdown chevron), and curved edges over
     other anti-aliased edges (illustration circles, slider track ends: <= 4).
  4. examples/dashed-strokes on GPU at 1x and 2x: dashes on filled contours
     are painted above the fill, interiors match software exactly, and total
     differing pixels stay within the 8cccaff baseline (<= 1354 px at 1x on
     Metal).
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
DASH_FILL = (16, 60, 120)
DASH_STROKE = (250, 240, 200)


def pixel(buf: bytes, w: int, x: int, y: int):
    i = (y * w + x) * 3
    return (buf[i], buf[i + 1], buf[i + 2])


def px_diff(a, b) -> int:
    return max(abs(a[0] - b[0]), abs(a[1] - b[1]), abs(a[2] - b[2]))


def assert_exact_boxes(label: str, sw_img, gpu_img, boxes):
    w1, h1, b1 = sw_img
    w2, h2, b2 = gpu_img
    assert (w1, h1) == (w2, h2), f"{label}: size mismatch {w1}x{h1} vs {w2}x{h2}"
    for name, x0, y0, x1, y1 in boxes:
        for y in range(y0, y1):
            s0 = (y * w1 + x0) * 3
            s1 = (y * w1 + x1) * 3
            if b1[s0:s1] == b2[s0:s1]:
                continue
            for x in range(x0, x1):
                p1 = pixel(b1, w1, x, y)
                p2 = pixel(b2, w2, x, y)
                if p1 != p2:
                    raise AssertionError(
                        f"{label} exact region {name}: diff at ({x},{y}): sw={p1} vs gpu={p2}"
                    )


def assert_max_diff(label: str, sw_img, gpu_img, max_tol: int, exclude_boxes=()):
    w1, h1, b1 = sw_img
    w2, h2, b2 = gpu_img
    assert (w1, h1) == (w2, h2), f"{label}: size mismatch {w1}x{h1} vs {w2}x{h2}"
    max_seen = 0
    diff1 = 0
    diff2 = 0
    excluded_gt = 0
    for y in range(h1):
        row_s = y * w1 * 3
        row_e = row_s + w1 * 3
        if b1[row_s:row_e] == b2[row_s:row_e]:
            continue
        for x in range(w1):
            i = row_s + x * 3
            if b1[i : i + 3] == b2[i : i + 3]:
                continue
            d = max(
                abs(b1[i] - b2[i]),
                abs(b1[i + 1] - b2[i + 1]),
                abs(b1[i + 2] - b2[i + 2]),
            )
            in_excl = any(x0 <= x < x1 and y0 <= y < y1 for x0, y0, x1, y1 in exclude_boxes)
            if in_excl:
                if d > max_tol:
                    excluded_gt += 1
                continue
            if d > max_seen:
                max_seen = d
            if d == 1:
                diff1 += 1
            elif d == 2:
                diff2 += 1
            if d > max_tol:
                raise AssertionError(
                    f"{label}: diff={d} > {max_tol} at ({x},{y}): "
                    f"sw={tuple(b1[i:i+3])} vs gpu={tuple(b2[i:i+3])}"
                )
    print(
        f"PASS {label}: exact regions 0 diff; rest max_diff={max_seen} "
        f"(diff1={diff1}, diff2={diff2}, excluded_geom_gt={excluded_gt})"
    )
    return excluded_gt


def verify_fractional_columns(label: str, img, scale: int):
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
        assert pixel(buf, w, x0 - 1, y) == BG, f"{label} {name} {scale}x left outside ({x0-1},{y})={pixel(buf, w, x0-1, y)}"
        assert pixel(buf, w, x0, y) == col, f"{label} {name} {scale}x left inside ({x0},{y})={pixel(buf, w, x0, y)}"
        assert pixel(buf, w, x1 - 1, y) == col, f"{label} {name} {scale}x right inside ({x1-1},{y})={pixel(buf, w, x1-1, y)}"
        assert pixel(buf, w, x1, y) == BG, f"{label} {name} {scale}x right outside ({x1},{y})={pixel(buf, w, x1, y)}"
    print(f"PASS {label} fractional rect columns at {scale}x: all boundaries exact")


def verify_dashed_rounded_visible(label: str, img, scale: int, x0: int, y_mid: int, x1: int, fill_col, stroke_col):
    """Ensure a dashed stroke painted over a filled rounded rect has both stroke dashes and fill gaps."""
    w, _, buf = img
    seen_stroke = 0
    seen_fill = 0
    transitions = 0
    prev = None
    for x in range(x0 * scale, x1 * scale):
        c = pixel(buf, w, x, y_mid * scale)
        if c == stroke_col:
            seen_stroke += 1
            cur = "S"
        elif c == fill_col:
            seen_fill += 1
            cur = "F"
        else:
            continue
        if prev is not None and cur != prev:
            transitions += 1
        prev = cur
    assert seen_stroke >= 8 * scale and seen_fill >= 6 * scale and transitions >= 2, (
        f"{label}: dashed stroke missing or overwritten by fill "
        f"(stroke={seen_stroke}, fill={seen_fill}, transitions={transitions})"
    )


def parity_exact_boxes(scale: int):
    s = scale
    return [
        # Opaque snapped fractional rectangles + 1px outside margin
        ("frac.25", 19 * s, 199 * s, 58 * s, 230 * s),
        ("frac.50", 79 * s, 199 * s, 118 * s, 230 * s),
        ("frac.75", 139 * s, 199 * s, 179 * s, 230 * s),
        ("frac.sep", 206 * s, 199 * s, 211 * s, 231 * s),
        # Opaque shape interiors (clear of AA edges and dashed border)
        ("rounded.interior", 34 * s, 30 * s, 166 * s, 102 * s),
        ("ellipse.interior", 260 * s, 40 * s, 340 * s, 92 * s),
        ("stroked.rect.interior", 30 * s, 144 * s, 120 * s, 168 * s),
        ("stroked.ell.interior", 175 * s, 146 * s, 235 * s, 166 * s),
        ("toggle.interior", 270 * s, 208 * s, 304 * s, 224 * s),
        ("dashed.interior", 340 * s, 204 * s, 396 * s, 232 * s),
    ]


def check_parity_pair(label: str, sw_img, gpu_img, scale: int):
    s = scale
    verify_fractional_columns(f"{label} sw", sw_img, scale)
    verify_fractional_columns(f"{label} gpu", gpu_img, scale)
    # Dashed filled rounded rect at {328, 196, 80, 44}, stroke_width=3, corner_radius=10
    verify_dashed_rounded_visible(f"{label} sw", sw_img, scale, 338, 197, 398, DASH_FILL, DASH_STROKE)
    verify_dashed_rounded_visible(f"{label} gpu", gpu_img, scale, 338, 197, 398, DASH_FILL, DASH_STROKE)
    assert_exact_boxes(label, sw_img, gpu_img, parity_exact_boxes(scale))
    # White rounded rect & white ellipse (src=255) must stay within <= 1 level.
    w1, h1, b1 = sw_img
    w2, h2, b2 = gpu_img
    for name, x0, y0, x1, y1 in (
        ("rounded.white", 19 * s, 15 * s, 181 * s, 117 * s),
        ("ellipse.white", 219 * s, 15 * s, 381 * s, 117 * s),
    ):
        for y in range(y0, y1):
            for x in range(x0, x1):
                d = px_diff(pixel(b1, w1, x, y), pixel(b2, w2, x, y))
                assert d <= 1, f"{label} {name} at ({x},{y}): diff={d} > 1"
    # Whole frame outside dashed triangle-strip perimeter must stay within <= 2.
    dashed_box = (327 * s, 195 * s, 409 * s, 241 * s)
    geom_gt = assert_max_diff(label, sw_img, gpu_img, max_tol=2, exclude_boxes=(dashed_box,))
    max_geom_gt = 80 if scale == 1 else 200
    assert geom_gt <= max_geom_gt, f"{label}: dashed rounded geometry diffs {geom_gt} > {max_geom_gt}"


def check_parity_fixture(app: Path, out: Path, base_env: dict, video: str, gpu: str):
    mac = sys.platform == "darwin"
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
            check_parity_pair(f"renderer-parity {gpu} {tag}", sw_img, gpu_img, scale)


def check_partial_repaint(app: Path, client: Path, out: Path, base_env: dict, video: str, gpu: str):
    """Toggle the badge live under DAGDA_DAMAGE_CHECK=1 and compare GPU vs software."""
    for tag, size, scale in (("1x", "420x280", 1), ("2x", "840x560", 2)):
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
        check_parity_pair(f"renderer-parity partial repaint {gpu} {tag}", caps["software"], caps[gpu], scale)


def check_controls_gallery(gallery: Path, out: Path, base_env: dict, video: str, gpu: str):
    """The gallery's Buttons page (text, buttons, toolbar and sidebar icons):
    separator and opaque strips exact; whole frame <= 2. The Overview's
    stroked checkbox mark and slider ends anti-alias differently on GPU
    renderers, so it is not the page compared here."""
    PAGE = ["--entry", "buttons"]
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
        subprocess.run([str(gallery), *PAGE, "--size", "960x640", "--snap", str(sw_png), "--tree", str(sw_tree_path)],
                       env=sw_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
        subprocess.run([str(gallery), *PAGE, "--size", "960x640", "--final-frame", str(gpu_dir)],
                       env=gpu_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
        sw_img = decode_png_rgb(sw_png)
        gpu_img = decode_png_rgb(gpu_dir / "frame.png")
        w1, h1, b1 = sw_img
        w2, h2, b2 = gpu_img
        assert (w1, h1) == (w2, h2), f"controls-gallery {tag}: software {w1}x{h1} vs {gpu} {w2}x{h2}"
        # A high-density request on a 1x display (such as a 1080p monitor)
        # renders at 1x, so check the coordinates of the scale actually drawn.
        scale = w1 // 960
        assert scale in (1, 2), f"controls-gallery {tag}: unexpected width {w1}"
        if tag == "2x" and scale == 1:
            print(f"NOTE renderer-parity controls-gallery {gpu} 2x: display is 1x, checked at 1x")

        # The sidebar's right divider (x=195, 1 point) and the toolbar's
        # bottom divider (y=51) must be painted and match exactly.
        if scale == 1:
            bg_col = pixel(b1, w1, 190, 300)
            sep_col = pixel(b1, w1, 195, 300)
            assert sep_col != bg_col, f"sidebar divider missing on software at (195,300): {sep_col}"
            assert pixel(b2, w2, 195, 300) == sep_col, f"sidebar divider mismatch on {gpu}"
            assert pixel(b1, w1, 600, 51) != pixel(b1, w1, 600, 46), "toolbar divider missing on software at (600,51)"
            exact_boxes = [
                ("sidebar.divider", 194, 60, 197, 580),
                ("toolbar.divider", 300, 49, 900, 54),
                ("sidebar.bg", 4, 600, 180, 630),
                ("status.bg", 620, 608, 940, 636),
            ]
        else:
            bg_col = pixel(b1, w1, 380, 600)
            sep_col = pixel(b1, w1, 391, 600)
            assert sep_col != bg_col, f"sidebar divider missing on software 2x at (391,600): {sep_col}"
            assert pixel(b2, w2, 391, 600) == sep_col, f"sidebar divider mismatch on {gpu} 2x"
            exact_boxes = [
                ("sidebar.divider.2x", 388, 120, 394, 1160),
                ("toolbar.divider.2x", 600, 98, 1800, 108),
                ("sidebar.bg.2x", 8, 1200, 360, 1260),
                ("status.bg.2x", 1240, 1216, 1880, 1272),
            ]

        assert_exact_boxes(f"controls-gallery buttons {gpu} {tag}", sw_img, gpu_img, exact_boxes)
        # The toolbar's scale menu ends in the host dropdown chevron, a
        # stroked mark that anti-aliases differently on GPU renderers (like
        # the Overview's check marks above), so its box is left out.
        chevron = (924, 18, 944, 34) if scale == 1 else (1848, 36, 1888, 68)
        assert_max_diff(f"controls-gallery buttons {gpu} {tag}", sw_img, gpu_img, max_tol=2, exclude_boxes=(chevron,))


def check_default_theme(gallery: Path, out: Path, base_env: dict, video: str, gpu: str):
    """The default theme as it ships (bundled Inter, no skin) on the gallery's
    Overview and Buttons pages, light and dark: every pixel within 2 levels
    of software. Two exceptions, both located from the tree: the stroked
    check mark and the toolbar's dropdown chevron anti-alias differently on
    GPU renderers and are left out, and curved edges blended over another
    anti-aliased edge (the illustration circles, a slider's rounded track
    ends) may differ by 4."""
    mac = sys.platform == "darwin"
    runs = [("1x", 0, 1)]
    if mac or video == "wayland":
        runs.append(("2x", 1, 2))
    env = {k: v for k, v in base_env.items() if k not in ("DAGDA_FONT", "DAGDA_FONT_SYSTEM", "DAGDA_UI_FONT")}
    for page in ("overview", "buttons"):
        for theme in ("light", "dark"):
            for tag, density, scale in runs:
                name = f"default-{page}-{theme}-{tag}"
                sw_png, sw_tree = out / f"{name}-sw.png", out / f"{name}-sw.json"
                gpu_dir = out / f"{name}-gpu"
                gpu_dir.mkdir(exist_ok=True)
                args = [str(gallery), "--entry", page, "--theme", theme, "--size", "960x640"]
                sw_env = dict(env, SDL_VIDEODRIVER=video if density == 1 else "dummy", SDL_RENDER_DRIVER="software",
                              DAGDA_SDL_HIGH_PIXEL_DENSITY=str(density))
                gpu_env = dict(env, SDL_VIDEODRIVER=video, SDL_RENDER_DRIVER=gpu, DAGDA_SDL_HIGH_PIXEL_DENSITY=str(density))
                subprocess.run([*args, "--snap", str(sw_png), "--tree", str(sw_tree)],
                               env=sw_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
                subprocess.run([*args, "--final-frame", str(gpu_dir)], env=gpu_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
                sw_img, gpu_img = decode_png_rgb(sw_png), decode_png_rgb(gpu_dir / "frame.png")
                assert sw_img[:2] == gpu_img[:2], f"{name}: software {sw_img[:2]} vs {gpu} {gpu_img[:2]}"
                # On a 1x display a high-density request renders at 1x.
                scale = sw_img[0] // 960
                assert scale in (1, 2), f"{name}: unexpected width {sw_img[0]}"
                tree = json.loads(sw_tree.read_text())

                def box(b, pad):
                    return (int(b["x"] * scale) - pad, int(b["y"] * scale) - pad,
                            int((b["x"] + b["width"]) * scale) + 1 + pad, int((b["y"] + b["height"]) * scale) + 1 + pad)

                marks = [(924 * scale, 18 * scale, 944 * scale, 34 * scale)]  # dropdown chevron
                for cb in (e for e in tree["elements"] if e["role"] in ("overview.checkbox", "gallery.checkbox")):
                    cbx = cb["bounds"]
                    for e in tree["elements"]:
                        b = e["bounds"]
                        if (e["kind"] == "rectangle" and b["width"] == b["height"] and b["width"] < 24 and
                                cbx["x"] <= b["x"] and b["x"] + b["width"] <= cbx["x"] + cbx["width"] and
                                cbx["y"] <= b["y"] and b["y"] + b["height"] <= cbx["y"] + cbx["height"]):
                            marks.append(box(b, 2 * scale))  # the checkbox's box and its mark
                # Curved edges blended over another anti-aliased edge: the
                # illustration circles, and the rounded end caps of thin pill
                # shapes (a slider's track and its fill over it).
                curved = [box(e["bounds"], scale) for e in tree["elements"] if e["kind"] == "ellipse"]
                for e in tree["elements"]:
                    b = e["bounds"]
                    if e["kind"] == "rectangle" and b["height"] <= 8 and b["width"] > 2 * b["height"]:
                        hgt = b["height"]
                        curved.append(box({**b, "width": hgt}, scale))
                        curved.append(box({**b, "x": b["x"] + b["width"] - hgt, "width": hgt}, scale))
                label = f"default theme {page} {theme} {gpu} {tag}"
                assert_max_diff(label, sw_img, gpu_img, max_tol=2, exclude_boxes=tuple(marks + curved))
                assert_max_diff(f"{label} (curved edges)", sw_img, gpu_img, max_tol=4, exclude_boxes=tuple(marks))


def check_dashed_strokes(dashed_app: Path, out: Path, base_env: dict, video: str, gpu: str):
    """examples/dashed-strokes: dashes visible above fill, diff count <= 8cccaff baseline."""
    for tag, size, scale in (("1x", "480x360", 1), ("2x", "960x720", 2)):
        sw_dir = out / f"dashed-sw-{tag}"
        gpu_dir = out / f"dashed-gpu-{tag}"
        sw_dir.mkdir(exist_ok=True)
        gpu_dir.mkdir(exist_ok=True)
        sw_env = dict(base_env, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software",
                      DAGDA_SDL_HIGH_PIXEL_DENSITY="0")
        gpu_env = dict(base_env, SDL_VIDEODRIVER=video, SDL_RENDER_DRIVER=gpu,
                       DAGDA_SDL_HIGH_PIXEL_DENSITY="0")
        subprocess.run([str(dashed_app), "--size", size, "--final-frame", str(sw_dir)],
                       env=sw_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
        subprocess.run([str(dashed_app), "--size", size, "--final-frame", str(gpu_dir)],
                       env=gpu_env, check=True, timeout=60, stdout=subprocess.DEVNULL)
        sw_img = decode_png_rgb(sw_dir / "frame.png")
        gpu_img = decode_png_rgb(gpu_dir / "frame.png")
        w1, h1, b1 = sw_img
        w2, h2, b2 = gpu_img
        assert (w1, h1) == (w2, h2)

        # Verify filled rounded rect id=1 ({20, 20, 150, 84}) paints dashes above fill on GPU.
        verify_dashed_rounded_visible(f"dashed-strokes {gpu} {tag}", gpu_img, scale, 32, 21, 158, DASH_FILL, DASH_STROKE)
        assert_exact_boxes(f"dashed-strokes {gpu} {tag}", sw_img, gpu_img, [
            ("dash.rect.interior", 34 * scale, 32 * scale, 156 * scale, 92 * scale),
        ])

        diffs = sum(1 for i in range(0, len(b1), 3) if b1[i : i + 3] != b2[i : i + 3])
        if gpu == "metal":
            # v0.18.0 (8cccaff) measured 1354 / 2780; allow 10% for other SDL
            # and macOS versions. Vanished dashes cost several thousand pixels.
            ceiling = 1490 if scale == 1 else 3060
        else:
            ceiling = 1600 if scale == 1 else 3200
        assert diffs <= ceiling, (
            f"dashed-strokes {gpu} {tag}: {diffs} differing pixels > baseline ceiling {ceiling}"
        )
        print(f"PASS dashed-strokes {gpu} {tag}: {diffs} differing pixels <= {ceiling}")


def main():
    out = ROOT / "build/renderer-parity-check"
    out.mkdir(parents=True, exist_ok=True)
    for name in ("renderer-parity", "dagda-client", "controls-gallery", "dashed-strokes"):
        subprocess.run(
            [str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples" / name),
             f"-collection:dagda={ROOT}", f"-out:{out / name}"],
            check=True,
        )
    app = out / "renderer-parity"
    client = out / "dagda-client"
    gallery = out / "controls-gallery"
    dashed_app = out / "dashed-strokes"
    base_env = dict(
        os.environ,
        DAGDA_FONT=str(ROOT / "tests/fonts/dejavu/DejaVuSans.ttf"),
        DAGDA_FONT_SYSTEM="0",
        SDL_AUDIODRIVER="dummy",
        DAGDA_DAMAGE_CHECK="1",
        # Shapes and text are compared over shadows here, so shadows take the
        # exact blend; e2e_shadows checks the GPU's own blend (docs/shadows.md).
        DAGDA_SHADOW_GPU_BLEND="0",
    )
    mac = sys.platform == "darwin"
    video, gpu = ("cocoa", "metal") if mac else (os.environ.get("DAGDA_GPU_VIDEO", "offscreen"), "opengl")
    check_parity_fixture(app, out, base_env, video, gpu)
    check_partial_repaint(app, client, out, base_env, video, gpu)
    check_controls_gallery(gallery, out, base_env, video, gpu)
    check_default_theme(gallery, out, base_env, video, gpu)
    check_dashed_strokes(dashed_app, out, base_env, video, gpu)


if __name__ == "__main__":
    main()
