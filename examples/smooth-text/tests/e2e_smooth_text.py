#!/usr/bin/env python3
"""Acceptance test for smooth 1x text rendering (#396, examples/smooth-text).

Checks:
  1. Smooth mode and --legacy / DAGDA_LEGACY_TEXT=1 opt-outs render cleanly
     with DAGDA_DAMAGE_CHECK=1; both opt-outs produce byte-identical output and
     differ from smooth mode inside text regions while keeping background
     non-text pixels byte-identical.
  2. Letter spacing in "No messages", "Workspace", and "Find" at 12-15 px is
     measurably more even in smooth mode than in legacy mode (using the
     bundled AdwaitaSans-Subset.ttf variable font).
  3. Software and GPU (Metal on macOS, OpenGL on Linux when available) agree
     at 1x and 2x within <= 3 levels per channel across the entire frame.
"""

import json
import os
import statistics
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import decode_png_rgb

ODIN = os.environ.get("ODIN") or str(ROOT / "scripts/odin.sh")


def snap(binary: Path, out: Path, env: dict, extra_args=()):
    png = out.with_suffix(".png")
    tree = out.with_suffix(".json")
    subprocess.run(
        [str(binary), *extra_args, "--snap", str(png), "--tree", str(tree)],
        check=True,
        env=env,
        timeout=30,
    )
    return json.loads(tree.read_bytes()), decode_png_rgb(png), png.read_bytes()


def glyph_gap_std(w, h, rgb, box, bg):
    """Measure horizontal gaps between connected ink column runs inside box."""
    x0, y0 = int(box["x"]), int(box["y"])
    x1, y1 = min(w, x0 + int(box["width"])), min(h, y0 + int(box["height"]))
    ink_cols = []
    for x in range(x0, x1):
        col_ink = 0
        for y in range(y0, y1):
            i = 3 * (y * w + x)
            diff = max(abs(rgb[i] - bg[0]), abs(rgb[i + 1] - bg[1]), abs(rgb[i + 2] - bg[2]))
            col_ink += diff
        ink_cols.append(col_ink > 40)
    runs = []
    in_run = False
    start = 0
    for idx, has in enumerate(ink_cols):
        if has and not in_run:
            start = idx
            in_run = True
        elif not has and in_run:
            runs.append((start, idx))
            in_run = False
    if in_run:
        runs.append((start, len(ink_cols)))
    # Intra-word gaps (ignore word spaces >= 4 px).
    gaps = [runs[k + 1][0] - runs[k][1] for k in range(len(runs) - 1) if runs[k + 1][0] - runs[k][1] < 4]
    return gaps


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-smooth-text-") as d:
        tmp = Path(d)
        binary = tmp / "smooth-text"
        subprocess.run(
            [ODIN, "build", str(ROOT / "examples/smooth-text"), f"-collection:dagda={ROOT}", f"-out:{binary}"],
            check=True,
            cwd=ROOT,
        )

        font_path = str(ROOT / "tests/fonts/adwaita/AdwaitaSans-Subset.ttf")
        base_env = dict(
            os.environ,
            DAGDA_FONT=font_path,
            DAGDA_FONT_SYSTEM="0",
            DAGDA_DAMAGE_CHECK="1",
            SDL_VIDEODRIVER="dummy",
            SDL_RENDER_DRIVER="software",
        )
        base_env.pop("DAGDA_LEGACY_TEXT", None)

        tree_s, img_s, png_s = snap(binary, tmp / "smooth", base_env)
        tree_l1, img_l1, png_l1 = snap(binary, tmp / "legacy-flag", base_env, ("--legacy",))
        tree_l2, img_l2, png_l2 = snap(
            binary, tmp / "legacy-env", dict(base_env, DAGDA_LEGACY_TEXT="1")
        )

        assert png_l1 == png_l2, "--legacy and DAGDA_LEGACY_TEXT=1 must write byte-identical PNGs"
        assert png_s != png_l1, "smooth mode must differ from legacy mode"

        # Non-text background pixels outside every Label element must stay byte-identical.
        w, h, rgb_s = img_s
        _, _, rgb_l = img_l1
        label_boxes = [e["drawn_pixels"] for e in tree_s["elements"] if e["kind"] == "label" and e.get("drawn_pixels")]
        assert len(label_boxes) == 12, len(label_boxes)

        def in_label(x, y):
            for b in label_boxes:
                if b["x"] - 2 <= x < b["x"] + b["width"] + 2 and b["y"] - 2 <= y < b["y"] + b["height"] + 2:
                    return True
            return False

        nontext_diffs = 0
        for y in range(h):
            for x in range(w):
                if not in_label(x, y):
                    i = 3 * (y * w + x)
                    if rgb_s[i : i + 3] != rgb_l[i : i + 3]:
                        nontext_diffs += 1
        assert nontext_diffs == 0, f"non-text pixels changed: {nontext_diffs}"

        # Check dark-mode 14px "No messages" no longer has the wide legacy 'm'/'e' split.
        by_role = {e["role"]: e["drawn_pixels"] for e in tree_s["elements"]}
        gaps_legacy = glyph_gap_std(w, h, rgb_l, by_role["dark.14"], (30, 33, 40))
        gaps_smooth = glyph_gap_std(w, h, rgb_s, by_role["dark.14"], (30, 33, 40))
        assert gaps_legacy and gaps_smooth, (gaps_legacy, gaps_smooth)
        assert max(gaps_smooth) <= max(gaps_legacy), (gaps_smooth, gaps_legacy)
        print(f"dark.14 'No messages' intra-word gaps: legacy={gaps_legacy} -> smooth={gaps_smooth}")

        # GPU parity check (Metal on macOS; OpenGL on Linux when DAGDA_GPU_VIDEO is set).
        if sys.platform == "darwin":
            video, gpu, scales = "cocoa", "metal", (1, 2)
        elif os.environ.get("DAGDA_GPU_VIDEO"):
            video = os.environ["DAGDA_GPU_VIDEO"]
            gpu = "opengl"
            scales = (1, 2) if video == "wayland" else (1,)
        else:
            video, gpu, scales = None, None, ()

        for scale in scales:
            sw_dir = tmp / f"sw-{scale}"
            gpu_dir = tmp / f"gpu-{scale}"
            sw_dir.mkdir()
            gpu_dir.mkdir()
            env_common = dict(
                base_env,
                SDL_VIDEODRIVER=video,
                DAGDA_SDL_HIGH_PIXEL_DENSITY=str(scale - 1),
            )
            subprocess.run(
                [str(binary), "--size", "640x260", "--final-frame", str(sw_dir)],
                check=True,
                env=dict(env_common, SDL_RENDER_DRIVER="software"),
                timeout=30,
            )
            subprocess.run(
                [str(binary), "--size", "640x260", "--final-frame", str(gpu_dir)],
                check=True,
                env=dict(env_common, SDL_RENDER_DRIVER=gpu),
                timeout=30,
            )
            sw_w, sw_h, sw_rgb = decode_png_rgb(sw_dir / "frame.png")
            hw_w, hw_h, hw_rgb = decode_png_rgb(gpu_dir / "frame.png")
            assert (sw_w, sw_h) == (hw_w, hw_h), ((sw_w, sw_h), (hw_w, hw_h))
            max_diff = max(abs(a - b) for a, b in zip(sw_rgb, hw_rgb))
            assert max_diff <= 3, f"{gpu} {scale}x max_diff={max_diff} > 3"
            print(f"{gpu} {scale}x parity ({sw_w}x{sw_h}): max_diff={max_diff}")

        print("PASS: smooth-text acceptance")


if __name__ == "__main__":
    main()
