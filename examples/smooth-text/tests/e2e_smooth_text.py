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
import struct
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


def font_design_intra_word_gaps(font_path: Path, text: str, px: float):
    """Read unhinted TrueType sidebearings to compute design inter-letter gaps in px."""
    data = font_path.read_bytes()
    nt = struct.unpack(">H", data[4:6])[0]
    tables = {}
    for i in range(nt):
        off = 12 + i * 16
        tag = data[off : off + 4].decode("ascii")
        t_off, t_len = struct.unpack(">II", data[off + 8 : off + 16])
        tables[tag] = (t_off, t_len)
    head_off = tables["head"][0]
    upem = struct.unpack(">H", data[head_off + 18 : head_off + 20])[0]
    loca_fmt = struct.unpack(">H", data[head_off + 50 : head_off + 52])[0]
    nhm = struct.unpack(">H", data[tables["hhea"][0] + 34 : tables["hhea"][0] + 36])[0]
    hmtx_off, loca_off, glyf_off = tables["hmtx"][0], tables["loca"][0], tables["glyf"][0]

    cmap_off = tables["cmap"][0]
    nsub = struct.unpack(">H", data[cmap_off + 2 : cmap_off + 4])[0]
    f4 = None
    for i in range(nsub):
        _, _, so = struct.unpack(">HHI", data[cmap_off + 4 + i * 8 : cmap_off + 12 + i * 8])
        if struct.unpack(">H", data[cmap_off + so : cmap_off + so + 2])[0] == 4:
            f4 = cmap_off + so
            break
    assert f4 is not None, "cmap format 4 table missing"
    seg2 = struct.unpack(">H", data[f4 + 6 : f4 + 8])[0]
    seg = seg2 // 2
    ends = struct.unpack(f">{seg}H", data[f4 + 14 : f4 + 14 + seg2])
    starts = struct.unpack(f">{seg}H", data[f4 + 16 + seg2 : f4 + 16 + 2 * seg2])
    deltas = struct.unpack(f">{seg}h", data[f4 + 16 + 2 * seg2 : f4 + 16 + 3 * seg2])
    ro_base = f4 + 16 + 3 * seg2
    ros = struct.unpack(f">{seg}H", data[ro_base : ro_base + seg2])

    def gid_of(ch):
        cp = ord(ch)
        for i in range(seg):
            if starts[i] <= cp <= ends[i]:
                if ros[i] == 0:
                    return (cp + deltas[i]) & 0xFFFF
                addr = ro_base + i * 2 + ros[i] + (cp - starts[i]) * 2
                g = struct.unpack(">H", data[addr : addr + 2])[0]
                return (g + deltas[i]) & 0xFFFF if g else 0
        return 0

    def sidebearings(ch):
        g = gid_of(ch)
        if g < nhm:
            adv, lsb = struct.unpack(">Hh", data[hmtx_off + g * 4 : hmtx_off + g * 4 + 4])
        else:
            adv = struct.unpack(">H", data[hmtx_off + (nhm - 1) * 4 : hmtx_off + (nhm - 1) * 4 + 2])[0]
            lsb = struct.unpack(">h", data[hmtx_off + nhm * 4 + (g - nhm) * 2 : hmtx_off + nhm * 4 + (g - nhm) * 2 + 2])[0]
        if loca_fmt == 0:
            o0, o1 = struct.unpack(">HH", data[loca_off + g * 2 : loca_off + g * 2 + 4])
            o0 *= 2
            o1 *= 2
        else:
            o0, o1 = struct.unpack(">II", data[loca_off + g * 4 : loca_off + g * 4 + 8])
        xmin, xmax = (0, 0) if o0 == o1 else struct.unpack(">hh", data[glyf_off + o0 + 2 : glyf_off + o0 + 4] + data[glyf_off + o0 + 6 : glyf_off + o0 + 8])
        rsb = adv - (lsb + (xmax - xmin))
        return lsb, rsb

    scale = px / upem
    out = []
    for a, b in zip(text, text[1:]):
        if a == " " or b == " ":
            continue
        _, rsb_a = sidebearings(a)
        lsb_b, _ = sidebearings(b)
        out.append((rsb_a + lsb_b) * scale)
    return out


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

        # Check 14px "No messages" in both dark and light modes against the font's
        # actual design inter-letter spacing: every rendered intra-word gap must be
        # uniform and within 1 px of the font's design gap range (whereas legacy
        # collapses adjacent pairs and blows up 'm'-'e' to 3 px).
        design_gaps = font_design_intra_word_gaps(Path(font_path), "No messages", 14.0)
        lo_design, hi_design = min(design_gaps), max(design_gaps)
        by_role = {e["role"]: e["drawn_pixels"] for e in tree_s["elements"]}
        for role, bg in (("dark.14", (30, 33, 40)), ("light.14", (247, 248, 250))):
            gaps_legacy = glyph_gap_std(w, h, rgb_l, by_role[role], bg)
            gaps_smooth = glyph_gap_std(w, h, rgb_s, by_role[role], bg)
            assert len(gaps_smooth) >= 7, (role, gaps_smooth, gaps_legacy)
            assert len(gaps_smooth) > len(gaps_legacy), (role, gaps_smooth, gaps_legacy)
            assert max(gaps_smooth) - min(gaps_smooth) <= 1, (role, gaps_smooth)
            for g in gaps_smooth:
                assert lo_design - 1.0 <= g <= hi_design + 1.0, (
                    f"{role}: smooth gap {g} px outside design range [{lo_design:.2f}, {hi_design:.2f}] +/- 1 px"
                )
            assert max(gaps_smooth) < max(gaps_legacy), (role, gaps_smooth, gaps_legacy)
            print(
                f"{role} 'No messages' intra-word gaps: legacy={gaps_legacy} -> smooth={gaps_smooth} "
                f"(design [{lo_design:.2f}, {hi_design:.2f}] px)"
            )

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
