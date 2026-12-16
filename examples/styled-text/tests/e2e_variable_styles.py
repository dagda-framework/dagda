#!/usr/bin/env python3
"""Compare regular, bold, italic and bold italic ink in a single glyph atlas."""

import itertools
import os
import subprocess
import tempfile
from pathlib import Path

from e2e_styled_text import DECODE_PNG, EXAMPLE, FixtureWindow, ODIN, ROOT


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-variable-styles-") as directory:
        tmp = Path(directory)
        app = tmp / "styled-text"
        subprocess.run([ODIN, "build", EXAMPLE, f"-collection:dagda={ROOT}", f"-out:{app}"], check=True)
        env = dict(os.environ, DAGDA_FONT=str(ROOT / "tests/fonts/adwaita/AdwaitaSans-Regular.ttf"))
        for size in ("480x220", "960x440"):
            png = tmp / "styles.png"
            subprocess.run([app, "--weights", "--present", "--size", size, "--snap", png], env=env, check=True)
            w, h, rgb = DECODE_PNG(png)
            # Four rows of light text on the canvas label's dark background.
            rows = [bytes(v if v > 100 else 0 for v in rgb[y*w*3:(y+1)*w*3:3]) for y in range(h)]
            bands = [list(group) for ink, group in itertools.groupby(rows, key=any) if ink]
            assert len(bands) == 4, (size, len(bands))
            regular, bold, italic, bold_italic = [sum(map(sum, band)) for band in bands]
            assert bold > regular * 1.25 and bold_italic > italic * 1.25, (size, regular, bold, italic, bold_italic)
            assert bands[0] != bands[2] and bands[1] != bands[3], size
            print(f"PASS {size}: upright and italic bold stems carry more ink")

        window = FixtureWindow(app, "480x220", env.get("SDL_VIDEODRIVER", "dummy"),
                               extra_args=["--weights"], env=env)
        try:
            window.send(["click 55 80"])  # Inside the second (bold) row at 480x220.
            window.send(["text H"])
            assert window.commits[-1] == r"HHHH\nHHHHH\nHHHH\nHHHH", window.commits
            window.send(["key backspace"])
            assert window.commits[-1] == r"HHHH\nHHHH\nHHHH\nHHHH", window.commits
        finally:
            window.close()
        print("PASS live bold row insertion and backspace")


if __name__ == "__main__":
    main()
