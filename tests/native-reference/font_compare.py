#!/usr/bin/env python3
"""Bundled Inter next to the platform's own interface font.

    font_compare.py <out-dir> <dagda-client> <controls-gallery> <settings-form>

For each app, light and dark, it starts the app twice on a driver socket:
once with the default bundled Inter (DAGDA_UI_FONT=bundled) and once
with the platform font (DAGDA_UI_FONT=system, DAGDA_FONT_SYSTEM=1, the
font a live app on this OS would pick). It asks the running app which
face it actually loaded (the driver's appearance op: font_family,
font_style, font_path, font_source), captures the window, and writes:

    <app>-<theme>-inter.png, <app>-<theme>-system.png
    <app>-<theme>-pair.png    Inter on the left, system font on the right
    fonts.json                the resolved face for every capture

It fails when a capture is missing, when the Inter run did not load the
bundled face, or when the system run fell back to Inter. It does not
compare pixels: the captures are for people to review.
"""

import json
import os
import platform
import runpy
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
MENU = runpy.run_path(str(HERE / "dagda_menu_capture.py"))
LineReader = MENU["LineReader"]
PAIR = runpy.run_path(str(HERE / "compose_pair.py"))

THEMES = ("light", "dark")
MODES = {
    "inter": {"DAGDA_UI_FONT": "bundled"},
    "system": {"DAGDA_UI_FONT": "system", "DAGDA_FONT_SYSTEM": "1"},
}


def client(client_bin: Path, sock: Path, *args: str) -> dict:
    done = subprocess.run([str(client_bin), str(sock), *args], capture_output=True, text=True, timeout=30)
    assert done.returncode == 0, (args, done.returncode, done.stdout, done.stderr)
    return json.loads(done.stdout)


def capture(binary: Path, client_bin: Path, app: str, theme: str, mode: str, out: Path) -> dict:
    tmp = Path(tempfile.mkdtemp(prefix="dagda-font-compare."))
    sock = tmp / "app.sock"
    env = {k: v for k, v in os.environ.items() if k not in ("DAGDA_FONT", "DAGDA_UI_FONT", "DAGDA_FONT_SYSTEM")}
    env.update({"SDL_VIDEODRIVER": "dummy", "SDL_RENDER_DRIVER": "software", "SDL_AUDIODRIVER": "dummy"})
    env.update(MODES[mode])
    proc = subprocess.Popen([str(binary), "--theme", theme, "--socket", str(sock), "--control-stdin"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, env=env)
    try:
        reader = LineReader(proc)
        ready = reader.until("Listening")
        assert ready == f"Listening {sock}", ready
        ap = client(client_bin, sock, "raw", '{"op":"appearance"}')
        png = out / f"{app}-{theme}-{mode}.png"
        client(client_bin, sock, "capture", "--out", str(png))
        proc.stdin.write(b"quit\n")
        proc.stdin.flush()
        assert proc.wait(timeout=15) == 0
        assert png.is_file() and png.stat().st_size > 0, png
        return {
            "app": app, "theme": theme, "mode": mode, "capture": png.name,
            "font_family": ap.get("font_family"), "font_style": ap.get("font_style"),
            "font_path": ap.get("font_path"), "font_source": ap.get("font_source"),
        }
    finally:
        if proc.poll() is None:
            proc.kill()


def compose(left: Path, right: Path, out: Path) -> None:
    argv = sys.argv
    try:
        sys.argv = ["compose_pair.py", str(left), str(right), str(out)]
        assert PAIR["main"]() == 0
    finally:
        sys.argv = argv


def main() -> int:
    out, client_bin, gallery, settings = (Path(p) for p in sys.argv[1:5])
    out.mkdir(parents=True, exist_ok=True)
    rows = []
    for app, binary in (("gallery", gallery), ("settings-form", settings)):
        for theme in THEMES:
            for mode in MODES:
                row = capture(binary, client_bin, app, theme, mode, out)
                rows.append(row)
                print(f"{app} {theme} {mode}: {row['font_family']} {row['font_style']} "
                      f"({row['font_source']}, {row['font_path']})")
            compose(out / f"{app}-{theme}-inter.png", out / f"{app}-{theme}-system.png", out / f"{app}-{theme}-pair.png")
    (out / "fonts.json").write_text(json.dumps({
        "os": platform.platform(), "machine": platform.machine(), "captures": rows,
    }, indent=2) + "\n")
    bad = [r for r in rows if r["mode"] == "inter" and r["font_source"] != "bundled"]
    bad += [r for r in rows if r["mode"] == "system" and (r["font_source"] == "bundled" or not r["font_family"])]
    assert not bad, bad
    print(f"font comparison written: {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
