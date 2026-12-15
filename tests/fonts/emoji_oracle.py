#!/usr/bin/env python3
"""Compare Dagda's OpenType emoji shaper against HarfBuzz in font units (#362).

Shapes U+1F468 U+200D U+1F469 U+200D U+1F467 U+200D U+1F466 (family),
U+1F44D U+1F3FD (thumbs up medium skin tone), and
U+1F3F3 U+FE0F U+200D U+1F308 (rainbow flag) with both HarfBuzz
(uharfbuzz or hb-shape) and Dagda's emoji_ot_shape_cluster, writes JSON with
gid, cluster, x_offset, y_offset and x_advance in font units, and fails on
any GID mismatch or >1 font-unit offset/advance divergence.

If the target colour emoji font is not installed, prints SKIP clearly and
exits 0 instead of passing silently.
"""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]

SAMPLES = [
    ("1F468,200D,1F469,200D,1F467,200D,1F466", "\U0001F468\u200D\U0001F469\u200D\U0001F467\u200D\U0001F466"),
    ("1F44D,1F3FD", "\U0001F44D\U0001F3FD"),
    ("1F3F3,FE0F,200D,1F308", "\U0001F3F3\uFE0F\u200D\U0001F308"),
]

WINDOWS_FONT_CANDIDATES = [
    "C:/Windows/Fonts/seguiemj.ttf",
]

LINUX_FONT_CANDIDATES = [
    "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
    "/usr/share/fonts/noto/NotoColorEmoji.ttf",
    "/usr/share/fonts/google-noto-color-emoji-fonts/NotoColorEmoji.ttf",
]

MACOS_FONT_CANDIDATES = [
    "/Library/Fonts/NotoColorEmoji.ttf",
    "/opt/homebrew/share/fonts/NotoColorEmoji.ttf",
]


def resolve_font(arg: str | None) -> tuple[str | None, list[str]]:
    if arg and arg != "auto":
        return (arg if os.path.isfile(arg) else None), [arg]
    if sys.platform == "win32":
        candidates = WINDOWS_FONT_CANDIDATES
    elif sys.platform == "darwin":
        candidates = MACOS_FONT_CANDIDATES
    else:
        candidates = LINUX_FONT_CANDIDATES
    for path in candidates:
        if os.path.isfile(path):
            return path, candidates
    return None, candidates


def shape_with_uharfbuzz(font_path: str) -> tuple[str, int, dict[str, list[dict]]]:
    import uharfbuzz as hb  # type: ignore

    blob = hb.Blob.from_file_path(font_path)
    face = hb.Face(blob)
    font = hb.Font(face)
    upem = int(face.upem)
    out: dict[str, list[dict]] = {}
    for key, text in SAMPLES:
        buf = hb.Buffer()
        buf.add_str(text)
        buf.guess_segment_properties()
        buf.direction = "ltr"
        buf.script = "Zyyy"
        buf.flags = hb.BufferFlags.REMOVE_DEFAULT_IGNORABLES
        hb.shape(font, buf)
        out[key] = [
            {
                "gid": int(info.codepoint),
                "cluster": int(info.cluster),
                "x_offset": int(pos.x_offset),
                "y_offset": int(pos.y_offset),
                "x_advance": int(pos.x_advance),
            }
            for info, pos in zip(buf.glyph_infos, buf.glyph_positions)
        ]
    return f"uharfbuzz {getattr(hb, '__version__', 'unknown')}", upem, out


def shape_with_hb_shape(font_path: str, hb_shape_bin: str) -> tuple[str, int, dict[str, list[dict]]]:
    out: dict[str, list[dict]] = {}
    for key, _ in SAMPLES:
        cmd = [
            hb_shape_bin,
            "--no-glyph-names",
            "--remove-default-ignorables",
            "--output-format=json",
            "--direction=ltr",
            "--script=Zyyy",
            font_path,
            "-u",
            key,
        ]
        res = subprocess.run(cmd, check=True, capture_output=True, text=True)
        raw = json.loads(res.stdout)
        out[key] = [
            {
                "gid": int(g["g"]),
                "cluster": int(g["cl"]),
                "x_offset": int(g["dx"]),
                "y_offset": int(g["dy"]),
                "x_advance": int(g["ax"]),
            }
            for g in raw
        ]
    ver = subprocess.run([hb_shape_bin, "--version"], capture_output=True, text=True)
    ver_line = ver.stdout.splitlines()[0].strip() if ver.stdout else "hb-shape"
    return ver_line, 0, out


def shape_with_harfbuzz(font_path: str) -> tuple[str, int, dict[str, list[dict]]]:
    try:
        return shape_with_uharfbuzz(font_path)
    except ImportError:
        hb_shape_bin = shutil.which("hb-shape")
        if hb_shape_bin:
            return shape_with_hb_shape(font_path, hb_shape_bin)
        raise SystemExit(
            "FAIL: neither uharfbuzz nor hb-shape is available; "
            "install uharfbuzz (e.g. pip install uharfbuzz==0.57.0)"
        )


def shape_with_dagda(font_path: str, repo_root: Path) -> tuple[int, dict[str, dict]]:
    sdlhost_dir = repo_root / "dagda" / "sdlhost"
    exe_suffix = ".exe" if os.name == "nt" else ""
    with tempfile.TemporaryDirectory(prefix="dagda-emoji-oracle-") as tmpdir:
        out_bin = str(Path(tmpdir) / f"emoji_oracle_test{exe_suffix}")
        odin_args = [
            "test",
            str(sdlhost_dir),
            f"-collection:dagda={repo_root}",
            f"-out:{out_bin}",
            "-define:ODIN_TEST_NAMES=sdlhost.test_color_emoji_oracle_dump",
        ]
        if os.name == "nt":
            odin_env = os.environ.get("ODIN")
            if odin_env:
                cmd = [odin_env] + odin_args
            else:
                # `pwsh -File` would bind "-collection:..." to a script parameter,
                # so call the script from -Command with every argument quoted.
                pwsh = shutil.which("pwsh") or "powershell"
                def ps_quote(s: str) -> str:
                    return "'" + s.replace("'", "''") + "'"
                script = str(ROOT / "scripts" / "odin.ps1")
                command = "& " + " ".join(ps_quote(a) for a in [script] + odin_args) + "; exit $LASTEXITCODE"
                cmd = [pwsh, "-NoProfile", "-Command", command]
        else:
            cmd = [str(ROOT / "scripts" / "odin.sh")] + odin_args

        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = "dummy"
        env["SDL_AUDIODRIVER"] = "dummy"
        env["DAGDA_EMOJI_ORACLE_FONT"] = font_path

        res = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True)
        combined = (res.stdout or "") + "\n" + (res.stderr or "")
        if res.returncode != 0:
            sys.stderr.write(combined)
            raise SystemExit(f"FAIL: Dagda oracle dump exited with code {res.returncode}")

    upem = 0
    parsed: dict[str, dict] = {}
    prefix = "[emoji-oracle] "
    for line in combined.splitlines():
        idx = line.find(prefix)
        if idx < 0:
            continue
        rec = json.loads(line[idx + len(prefix) :])
        upem = int(rec.get("upem", upem))
        parsed[rec["sample"]] = rec
    return upem, parsed


def compare_results(
    hb_results: dict[str, list[dict]],
    dagda_results: dict[str, dict],
    tol: int = 1,
) -> list[str]:
    errors: list[str] = []
    for key, _ in SAMPLES:
        hb_glyphs = hb_results[key]
        d_rec = dagda_results.get(key)
        if d_rec is None:
            errors.append(f"{key}: missing from Dagda [emoji-oracle] output")
            continue
        d_glyphs = d_rec["glyphs"]
        if not d_rec.get("ok", False):
            errors.append(f"{key}: Dagda emoji_ot_shape_cluster returned ok=false (glyphs={d_glyphs}, hb={hb_glyphs})")
            continue
        if len(d_glyphs) != len(hb_glyphs):
            errors.append(
                f"{key}: glyph count mismatch: dagda={len(d_glyphs)} ({d_glyphs}) vs harfbuzz={len(hb_glyphs)} ({hb_glyphs})"
            )
            continue
        for i, (dg, hg) in enumerate(zip(d_glyphs, hb_glyphs)):
            if dg["gid"] != hg["gid"]:
                errors.append(f"{key}[{i}]: gid mismatch: dagda={dg['gid']} vs harfbuzz={hg['gid']}")
            for field in ("x_offset", "y_offset", "x_advance"):
                diff = abs(dg[field] - hg[field])
                if diff > tol:
                    errors.append(
                        f"{key}[{i}] (gid={hg['gid']}): {field} mismatch: "
                        f"dagda={dg[field]} vs harfbuzz={hg[field]} (diff={diff} > {tol})"
                    )
    return errors


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--font", default="auto", help="Path to colour emoji font (or 'auto')")
    ap.add_argument("--repo-root", default=str(ROOT), help="Root directory containing dagda/sdlhost")
    ap.add_argument("--json-out", default="", help="Optional path to write full JSON comparison")
    ap.add_argument("--oracle-only", action="store_true", help="Only run HarfBuzz and print JSON")
    ap.add_argument("--tolerance", type=int, default=1, help="Max allowed font-unit delta for offsets/advances")
    args = ap.parse_args()

    font_path, tried = resolve_font(args.font)
    if font_path is None:
        print(f"SKIP: colour emoji font not found (checked: {', '.join(tried)})")
        return 0

    oracle_name, hb_upem, hb_results = shape_with_harfbuzz(font_path)
    payload: dict = {
        "font": font_path,
        "oracle": oracle_name,
        "upem": hb_upem,
        "samples": {},
    }

    if args.oracle_only:
        for key, _ in SAMPLES:
            payload["samples"][key] = {"harfbuzz": hb_results[key]}
        out_text = json.dumps(payload, indent=2)
        if args.json_out:
            Path(args.json_out).write_text(out_text + "\n", encoding="utf-8")
        print(out_text)
        return 0

    d_upem, dagda_results = shape_with_dagda(font_path, Path(args.repo_root).resolve())
    if payload["upem"] == 0:
        payload["upem"] = d_upem
    for key, _ in SAMPLES:
        payload["samples"][key] = {
            "harfbuzz": hb_results[key],
            "dagda": dagda_results.get(key, {}).get("glyphs", []),
            "dagda_ok": dagda_results.get(key, {}).get("ok", False),
        }

    out_text = json.dumps(payload, indent=2)
    if args.json_out:
        Path(args.json_out).write_text(out_text + "\n", encoding="utf-8")
    print(out_text)

    errors = compare_results(hb_results, dagda_results, tol=args.tolerance)
    if errors:
        print(f"FAIL: emoji oracle mismatch against {oracle_name} on {font_path}:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(f"PASS: Dagda matches {oracle_name} within {args.tolerance} font unit(s) on {font_path} ({len(SAMPLES)} samples)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
