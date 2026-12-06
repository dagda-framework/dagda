#!/usr/bin/env python3
"""gallery_capture.py --out must keep what it did not write (#227 review).

Seeds an output directory with unrelated files (at the top, in a directory
of its own, and inside a directory the captures also use), runs the capture
script into it twice for one entry, then a third time for another entry, and
checks that every sentinel survives byte-for-byte, that the second run
replaced the first run's captures, and that the third removed the captures
the earlier runs wrote but no longer lists.

Usage: python3 tests/controls/gallery_capture_out_test.py [--no-build]
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tests/controls/gallery_capture.py"


def run(out, entry, build):
    args = [sys.executable, str(SCRIPT), "--out", str(out), "--entry", entry]
    if not build:
        args.append("--no-build")
    env = dict(os.environ, SDL_VIDEODRIVER=os.environ.get("SDL_VIDEODRIVER", "dummy"))
    p = subprocess.run(args, cwd=ROOT, env=env, capture_output=True, text=True, timeout=600)
    if p.returncode != 0:
        raise AssertionError(f"capture failed: {p.stdout}\n{p.stderr}")


def main():
    tmp = Path(tempfile.mkdtemp(prefix="dagda-capture-out-"))
    fails = []
    try:
        out = tmp / "out"
        sentinels = {
            out / "KEEP.txt": b"top-level sentinel\n",
            out / "notes" / "keep.md": b"a directory of its own\n",
            out / "button-standard" / "keep.txt": b"inside a capture directory\n",
            out / "slider-stepped" / "keep.bin": bytes(range(256)),
        }
        for f, data in sentinels.items():
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_bytes(data)

        run(out, "button/standard", "--no-build" not in sys.argv)
        first = json.loads((out / "manifest.json").read_text())
        run(out, "button/standard", False)
        second = json.loads((out / "manifest.json").read_text())
        if first != second:
            fails.append("two runs of the same entry wrote different captures")
        shots = list(second["button/standard"])
        if not shots or not all((out / "button-standard" / f"{s}.png").is_file() for s in shots):
            fails.append("button/standard captures missing")

        run(out, "toolbar/commands", False)
        third = json.loads((out / "manifest.json").read_text())
        if list(third) != ["toolbar/commands"]:
            fails.append(f"third manifest lists {list(third)}")
        left = [p.name for p in (out / "button-standard").glob("*.png")] if (out / "button-standard").exists() else []
        if left:
            fails.append(f"stale captures from the earlier run remain: {left}")

        for f, data in sentinels.items():
            if not f.is_file() or f.read_bytes() != data:
                fails.append(f"sentinel {f.relative_to(out)} was removed or changed")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    for f in fails:
        print("FAIL", f)
    print("gallery_capture --out keeps unrelated files" if not fails else f"{len(fails)} failed")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
