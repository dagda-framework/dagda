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
    browsing, theme and scale controls (IDs 11-18 and the scale menu, 25)
    and the toolbar demo's commands are in every tree, and every element
    that can be activated lies wholly inside the window, or inside the
    page's scroll viewport (its clip, itself inside the window) that scrolls
    it into view;
  - the picture is not blank and its corner is the theme's surface (the
    status strip; the scrim's tint over it for an open dialog), checked on
    the 480-wide captures:
    decoding PNGs in pure Python is slow, and the 960-wide ones are already
    covered by the determinism and tree checks.

Captures land in build/gallery-captures/<entry>/<theme>-<scale>x-<width>.png
with their trees and a manifest.json (SHA-256 per capture) for CI to upload.

The output directory may hold other files: the script writes only its own
captures and manifest, and removes only what its previous manifest there
lists, never anything else.

Usage: python3 tests/controls/gallery_capture.py [--no-build] [--out DIR] [--entry NAME]...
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

THEMES = {"light": (0xF4, 0xF5, 0xF7), "dark": (0x1E, 0x20, 0x26)}
# The sheet seen through an open dialog's scrim.
SCRIMMED = {"light": (144, 148, 158), "dark": (13, 14, 17)}
SCALES = ["1", "1.5", "2"]
PIXEL_WIDTH = 480
CHROME_IDS = [11, 12, 13, 14, 15, 16, 17, 18, 25]
# Stable IDs an entry must always expose, wherever it wraps.
ENTRY_IDS = {"toolbar": [10202, 10203, 10204, 10205, 10206]}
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
    index, entry, title, theme, scale, width, out, scratch = job
    name = f"{theme}-{scale}x-{width}"
    dst = out / slug(entry)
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
    if not any(e.get("role") == "gallery.entry.title" and e.get("text") == title for e in els):
        problems.append("tree does not name the entry")
    for want in CHROME_IDS + ENTRY_IDS.get(entry, []):
        if want not in ids:
            problems.append(f"ID {want} is not reachable")
    for e in els:
        # Menu titles, and the options of a closed dropdown list (which have
        # no bounds until the list opens), are reached through their opener.
        closed_option = e.get("option") is not None and e.get("drawn") is None
        if "activate" in (e.get("actions") or []) and e.get("role") != "menu.title" and not closed_option:
            b = e["bounds"]
            # A control below the fold of a scrolling page is reachable when
            # its scroll viewport (its clip) is wholly in the window and it
            # fits that viewport's width.
            box = b
            c = e.get("clip")
            if c is not None and (b["y"] < c["y"] or b["y"] + b["height"] > c["y"] + c["height"]):
                box = {"x": b["x"], "y": c["y"], "width": b["width"], "height": min(b["height"], c["height"])}
                if b["x"] < c["x"] - 0.01 or b["x"] + b["width"] > c["x"] + c["width"] + 0.01:
                    problems.append(f"{e['id']} ({e.get('role')}) is wider than its scroll viewport: {b} in {c}")
            if box["x"] < -0.01 or box["y"] < -0.01 or box["x"] + box["width"] > width + 0.01 or box["y"] + box["height"] > HEIGHT + 0.01 or box["width"] <= 0:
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


def slug(entry):
    return entry.replace("/", "-")


def generated_files(out, manifest):
    """The files a manifest says this script wrote under out."""
    files = []
    if not isinstance(manifest, dict):
        return files
    for entry, shots in manifest.items():
        if not isinstance(entry, str) or not isinstance(shots, dict):
            continue
        for name in shots:
            if not isinstance(name, str):
                continue
            for ext in (".png", ".json"):
                f = (out / slug(entry) / (name + ext)).resolve()
                if f.parent.parent == out:  # never outside out/<entry>/
                    files.append(f)
    return files


def remove_previous(out):
    """Remove the captures the previous run's manifest lists, and the entry
    directories it emptied; leave everything else in out alone."""
    path = out / "manifest.json"
    if not path.is_file():
        return
    try:
        manifest = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return
    dirs = set()
    for f in generated_files(out, manifest):
        if f.is_file():
            f.unlink()
        dirs.add(f.parent)
    for d in dirs:
        try:
            d.rmdir()  # only if now empty
        except OSError:
            pass
    path.unlink()


def main():
    out = ROOT / "build" / "gallery-captures"
    if "--out" in sys.argv:
        out = Path(sys.argv[sys.argv.index("--out") + 1]).resolve()
    if "--no-build" not in sys.argv:
        (ROOT / "build").mkdir(exist_ok=True)
        subprocess.run(odin() + ["build", "examples/controls-gallery", "-collection:dagda=.", f"-out:{GALLERY}"], cwd=ROOT, check=True)
    listing = subprocess.run([str(GALLERY), "--list"], capture_output=True, text=True, check=True).stdout.splitlines()
    titles = dict(line.split("\t", 1) for line in listing)
    entries = list(titles)
    wanted = [sys.argv[i + 1] for i, a in enumerate(sys.argv[:-1]) if a == "--entry"]
    unknown = [w for w in wanted if w not in entries]
    if unknown:
        print(f"unknown entries: {unknown}", file=sys.stderr)
        return 2
    if out.exists() and not out.is_dir():
        print(f"--out {out} is not a directory", file=sys.stderr)
        return 2
    out.mkdir(parents=True, exist_ok=True)
    remove_previous(out)
    scratch = Path(tempfile.mkdtemp(prefix="dagda-gallery-"))
    jobs = [(i, e, titles[e], t, s, w, out, scratch) for i, e in enumerate(entries) if not wanted or e in wanted
            for t in THEMES for s in SCALES for w in WIDTHS]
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
    print(f"{len(jobs)} captures of {len(manifest)} entries ({len(THEMES)} themes x {len(SCALES)} scales x {len(WIDTHS)} widths), "
          f"each taken twice: {failed} failed. Output: {out}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
