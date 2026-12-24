#!/usr/bin/env python3
"""Approved reference screenshots of the default theme.

    reference_check.py [--no-build] [--update] [OUT_DIR]

Renders each screen in REFERENCES headlessly (--snap: bundled Inter,
software renderer) and compares it with tests/controls/references/<name>.png,
the screenshots approved for the default-theme redesign. A pixel differs
when any channel is more than TOL apart; a screen fails when more than
MAX_FRACTION of its pixels differ, or when its size changed. That allows
for anti-aliasing differences between FreeType builds while any moved,
missing or recoloured control fails. Failures write
OUT_DIR/<name>-actual.png and OUT_DIR/<name>-diff.png (differing pixels
in magenta over a faded copy).

--update rewrites the references from the current build. Do that only
for a change whose new look has been reviewed and approved, and say so
in the commit.
"""

import runpy
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
REFS = ROOT / "tests" / "controls" / "references"
SB = runpy.run_path(str(ROOT / "tests/native-reference/side_by_side.py"))
DECODE_PNG, encode_png = SB["DECODE_PNG"], SB["encode_png"]
EXE = ".exe" if sys.platform == "win32" else ""

TOL = 24
MAX_FRACTION = 0.001

# name: (app, arguments)
REFERENCES = {
    "overview-light": ("controls-gallery", ["--theme", "light"]),
    "overview-dark": ("controls-gallery", ["--theme", "dark"]),
    "overview-narrow-light": ("controls-gallery", ["--theme", "light", "--size", "480x640"]),
    "buttons-light": ("controls-gallery", ["--entry", "buttons", "--theme", "light"]),
    "buttons-dark": ("controls-gallery", ["--entry", "buttons", "--theme", "dark"]),
    "settings-form-light": ("settings-form", ["--theme", "light"]),
    "settings-form-dark": ("settings-form", ["--theme", "dark"]),
}


def main() -> int:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    out = Path(args[0] if args else ROOT / "build" / "reference-check").resolve()
    out.mkdir(parents=True, exist_ok=True)
    update = "--update" in sys.argv
    if "--no-build" not in sys.argv:
        for app in sorted({a for a, _ in REFERENCES.values()}):
            subprocess.run([str(ROOT / "scripts/odin.sh"), "build", str(ROOT / "examples" / app),
                            f"-collection:dagda={ROOT}", f"-out:{ROOT / 'build' / (app + EXE)}"], check=True)
    failures = []
    for name, (app, app_args) in REFERENCES.items():
        actual = out / f"{name}-actual.png"
        subprocess.run([str(ROOT / "build" / (app + EXE)), *app_args, "--snap", str(actual)],
                       check=True, timeout=60, stdout=subprocess.DEVNULL)
        ref = REFS / f"{name}.png"
        if update:
            REFS.mkdir(parents=True, exist_ok=True)
            ref.write_bytes(actual.read_bytes())
            print(f"updated {ref.relative_to(ROOT)}")
            continue
        if not ref.is_file():
            failures.append(f"{name}: no reference (run with --update after review)")
            continue
        aw, ah, a = DECODE_PNG(actual)
        rw, rh, r = DECODE_PNG(ref)
        if (aw, ah) != (rw, rh):
            failures.append(f"{name}: size {aw}x{ah}, reference {rw}x{rh}")
            continue
        diff = bytearray(len(a))
        n = 0
        for i in range(0, len(a), 3):
            if max(abs(a[i] - r[i]), abs(a[i + 1] - r[i + 1]), abs(a[i + 2] - r[i + 2])) > TOL:
                n += 1
                diff[i:i + 3] = b"\xff\x00\xff"
            else:
                diff[i:i + 3] = bytes(200 + (c * 55) // 255 for c in a[i:i + 3])
        frac = n / (aw * ah)
        status = "ok  " if frac <= MAX_FRACTION else "FAIL"
        print(f"{status} {name}: {n} pixels differ ({frac:.3%}, limit {MAX_FRACTION:.1%})")
        if frac > MAX_FRACTION:
            (out / f"{name}-diff.png").write_bytes(encode_png(aw, ah, bytes(diff)))
            failures.append(f"{name}: {frac:.2%} of pixels differ; see {out / (name + '-diff.png')}")
    for f in failures:
        print("FAIL", f)
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
