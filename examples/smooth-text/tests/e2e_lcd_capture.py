#!/usr/bin/env python3
"""An explicit LCD order cannot change public headless captures."""
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[3]


def main():
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp)
        app = out / "smooth-text"
        subprocess.run([ROOT / "scripts/odin.sh", "build", ROOT / "examples/smooth-text",
                        f"-collection:dagda={ROOT}", f"-out:{app}"], check=True)
        env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software",
                   DAGDA_DAMAGE_CHECK="1", DAGDA_FONT_SYSTEM="0",
                   DAGDA_FONT=str(ROOT / "tests/fonts/adwaita/AdwaitaSans-Subset.ttf"))
        for legacy in ([], ["--legacy"]):
            reference = None
            for mode in ("grayscale", "auto", "rgb", "bgr"):
                png, tree = out / "frame.png", out / "tree.json"
                subprocess.run([app, "--lcd", *legacy, "--snap", png, "--tree", tree],
                               env=dict(env, DAGDA_TEXT_AA=mode), check=True, timeout=30)
                result = png.read_bytes(), tree.read_bytes()
                if reference is None:
                    reference = result
                assert reference == result, (legacy, mode)
        print("Smooth and legacy captures are byte-identical across all four LCD settings.")


if __name__ == "__main__":
    main()
