#!/usr/bin/env python3
"""Capture every control gallery entry headlessly, per theme, scale and
window width (#151), and check each capture.

For each entry (controls-gallery --list), theme (light, dark), UI scale
(1, 1.5, 2) and window width (480, 960; height 640) it runs

    controls-gallery --entry E --theme T --scale S --size Wx640 --snap PNG --tree JSON

twice and checks:
  - both runs exit 0 and write byte-identical PNGs and trees (deterministic);
  - the tree names the entry (title) and has unique element IDs;
  - the entry's own controls (IDs 10000 + 100 * entry + n) are present;
  - nothing is left out at narrow widths or large scales: the gallery's
    browsing, theme and scale controls (IDs 11-17) and the toolbar demo's
    commands are in every tree, and every element that can be activated lies
    wholly inside the window;
  - the picture is not blank and its sheet colour is the theme's (the
    scrim's tint for an open dialog), checked on the 480-wide captures:
    decoding PNGs in pure Python is slow, and the 960-wide ones are already
    covered by the determinism and tree checks.

Captures land in build/gallery-captures/<entry>/<theme>-<scale>x-<width>.png
with their trees and a manifest.json (SHA-256 per capture) for CI to upload.

Usage: python3 tests/controls/gallery_capture.py [--no-build] [--out DIR]
"""

import concurrent.futures
import hashlib
import json
import os
import runpy
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXE = ".exe" if os.name == "nt" else ""
GALLERY = ROOT / "build" / ("controls-gallery" + EXE)
DECODE_PNG = runpy.run_path(str(ROOT / "examples/label-style/tests/e2e_label_style.py"))["decode_png_rgb"]

THEMES = {"light": (0xF4, 0xF5, 0xF7), "dark": (0x16, 0x19, 0x1F)}
# The sheet seen through an open dialog's scrim.
SCRIMMED = {"light": (144, 148, 158), "dark": (9, 11, 13)}
SCALES = ["1", "1.5", "2"]
PIXEL_WIDTH = 480
CHROME_IDS = [11, 12, 13, 14, 15, 16, 17]
# Stable IDs an entry must always expose, wherever it wraps.
ENTRY_IDS = {"toolbar/commands": [10402, 10403, 10404, 10405, 10406]}
WIDTHS = [480, 960]
HEIGHT = 640


def odin():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        return ["powershell", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts/odin.ps1")]
    return [str(ROOT / "scripts/odin.sh")]


def snap(entry, theme, scale, width, png, tree):
    env = dict(os.environ, SDL_VIDEODRIVER=os.environ.get("SDL_VIDEODRIVER", "dummy"), SDL_AUDIODRIVER="dummy")
    p = subprocess.run([str(GALLERY), "--entry", entry, "--theme", theme, "--scale", scale,
                        "--size", f"{width}x{HEIGHT}", "--snap", str(png), "--tree", str(tree)],
                       capture_output=True, text=True, env=env, timeout=60)
    return p.returncode, p.stderr


def one(job):
    index, entry, theme, scale, width, out, scratch = job
    name = f"{theme}-{scale}x-{width}"
    dst = out / entry.replace("/", "-")
    dst.mkdir(parents=True, exist_ok=True)
    png, tree = dst / f"{name}.png", dst / f"{name}.json"
    png2, tree2 = scratch / f"{entry.replace('/', '-')}-{name}.png", scratch / f"{entry.replace('/', '-')}-{name}.json"
    problems = []
    for p, t in ((png, tree), (png2, tree2)):
        rc, err = snap(entry, theme, scale, width, p, t)
        if rc != 0:
            problems.append(f"exit {rc}: {err.strip()}")
            return entry, name, None, problems
    if png.read_bytes() != png2.read_bytes():
        problems.append("two runs wrote different PNGs")
    if tree.read_bytes() != tree2.read_bytes():
        problems.append("two runs wrote different trees")
    els = json.loads(tree.read_text(encoding="utf-8"))["elements"]
    ids = [e["id"] for e in els]
    if len(ids) != len(set(ids)):
        problems.append("duplicate element IDs")
    if not any(e.get("role") == "gallery.entry.title" and e.get("text") == entry for e in els):
        problems.append("tree does not name the entry")
    for want in CHROME_IDS + ENTRY_IDS.get(entry, []):
        if want not in ids:
            problems.append(f"ID {want} is not reachable")
    for e in els:
        if "activate" in (e.get("actions") or []) and e.get("role") != "menu.title":
            b = e["bounds"]
            if b["x"] < -0.01 or b["y"] < -0.01 or b["x"] + b["width"] > width + 0.01 or b["y"] + b["height"] > HEIGHT + 0.01 or b["width"] <= 0:
                problems.append(f"{e['id']} ({e.get('role')}) lies outside the window: {b}")
        own = [i for i in ids if 10000 + 100 * index <= i < 10000 + 100 * (index + 1)]
    if not own:
        problems.append("none of the entry's own controls are in the tree")
    if width == PIXEL_WIDTH:
        w, h, px = DECODE_PNG(png)
        if (w, h) != (width, HEIGHT):
            problems.append(f"capture is {w}x{h}")
        colours = {bytes(px[o:o + 3]) for o in range(0, len(px), 3 * 97)}
        if len(colours) < 4:
            problems.append("capture is nearly blank")
        corner = tuple(px[((h - 3) * w + (w - 3)) * 3:((h - 3) * w + (w - 3)) * 3 + 3])
        want = SCRIMMED[theme] if any(e.get("role") == "dialog.scrim" for e in els) else THEMES[theme]
        if corner != want:
            problems.append(f"sheet colour {corner} is not the {theme} theme's {want}")
    return entry, name, hashlib.sha256(png.read_bytes()).hexdigest(), problems


def main():
    out = ROOT / "build" / "gallery-captures"
    if "--out" in sys.argv:
        out = Path(sys.argv[sys.argv.index("--out") + 1]).resolve()
    if "--no-build" not in sys.argv:
        (ROOT / "build").mkdir(exist_ok=True)
        subprocess.run(odin() + ["build", "examples/controls-gallery", "-collection:dagda=.", f"-out:{GALLERY}"], cwd=ROOT, check=True)
    entries = subprocess.run([str(GALLERY), "--list"], capture_output=True, text=True, check=True).stdout.split()
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir(parents=True)
    scratch = Path(tempfile.mkdtemp(prefix="dagda-gallery-"))
    jobs = [(i, e, t, s, w, out, scratch) for i, e in enumerate(entries) for t in THEMES for s in SCALES for w in WIDTHS]
    manifest, failed = {}, 0
    try:
        with concurrent.futures.ProcessPoolExecutor(max_workers=os.cpu_count() or 2) as pool:
            for entry, name, digest, problems in pool.map(one, jobs):
                manifest.setdefault(entry, {})[name] = digest
                if problems:
                    failed += 1
                    print(f"FAIL {entry} {name}: {'; '.join(problems)}", flush=True)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    (out / "manifest.json").write_text(json.dumps(manifest, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    print(f"{len(jobs)} captures of {len(entries)} entries ({len(THEMES)} themes x {len(SCALES)} scales x {len(WIDTHS)} widths), "
          f"each taken twice: {failed} failed. Output: {out}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
