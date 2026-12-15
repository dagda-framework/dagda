"""Drive the 2,000 real rows and compare their text on software and a GPU."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import decode_png_rgb, run_client, stop_process


def frame(app, out, env, name, size):
    directory = out / name
    directory.mkdir(exist_ok=True)
    subprocess.run([app, "--size", size, "--final-frame", directory],
                   check=True, env=env, timeout=60)
    tree = json.loads((directory / "tree.json").read_bytes())
    return tree, decode_png_rgb(directory / "frame.png")


def main():
    out = ROOT / "build/glyph-atlas-check"
    out.mkdir(parents=True, exist_ok=True)
    for name in ("glyph-atlas", "dagda-client"):
        subprocess.run([ROOT / "scripts/odin.sh", "build", ROOT / "examples" / name,
                        f"-collection:dagda={ROOT}", f"-out:{out/name}"], check=True)
    app, client = out / "glyph-atlas", out / "dagda-client"
    env = dict(os.environ, DAGDA_FONT=str(ROOT / "tests/fonts/dejavu/DejaVuSans.ttf"),
               DAGDA_FONT_SYSTEM="0", SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software")
    mac = sys.platform == "darwin"
    video, gpu = ("cocoa", "metal") if mac else ("offscreen", "opengl")
    for scale in (1, 2):
        # Cocoa provides a real Retina backing buffer on a Retina display.
        # On Linux offscreen, fit the canvas to both output resolutions.
        size = "640x400" if mac else f"{640*scale}x{400*scale}"
        backend = dict(env, SDL_VIDEODRIVER=video, DAGDA_SDL_HIGH_PIXEL_DENSITY=str(scale-1))
        sw, image = frame(app, out, backend, f"sw-{scale}", size)
        hw, actual = frame(app, out, dict(backend, SDL_RENDER_DRIVER=gpu), f"gpu-{scale}", size)
        assert sw["scale"] == hw["scale"] and sw["pixels"] == hw["pixels"]
        assert len([e for e in sw["elements"] if e["role"] == "atlas.row"]) == 2000
        assert sw["elements"][0]["drawn"] and sw["elements"][1999]["drawn"] is None
        w, h, rgb = image
        assert (w, h) == actual[:2]
        # The central columns contain every text pixel. The scrollbar at
        # the right edge has separate renderer parity coverage.
        for y in range(h):
            span = slice(3*(y*w+w//4), 3*(y*w+3*w//4))
            assert rgb[span] == actual[2][span], (gpu, scale, y)
        assert len(set(rgb[:w*min(h,64)*3])) > 16
        print(f"{gpu}: exact row pixels at {w}x{h}, backing scale {sw['scale']}")

    with tempfile.TemporaryDirectory(dir="/tmp", prefix="dg-atlas-") as tmp:
        socket = Path(tmp) / "app.sock"
        live_env = dict(env, SDL_VIDEODRIVER=video) if mac else dict(env)
        live_env.pop("DAGDA_SDL_HIGH_PIXEL_DENSITY", None)
        p = subprocess.Popen([app, "--socket", socket], env=live_env)
        try:
            for _ in range(200):
                if socket.is_socket() or p.poll() is not None:
                    break
                time.sleep(0.05)
            code, tree = run_client(client, socket, "tree")
            expected_scale = hw["scale"] if mac else {"x": 1, "y": 1}
            assert code == 0 and tree["scale"] == expected_scale
            code, hit = run_client(client, socket, "hit-test", "320", "16")
            assert code == 0 and hit["id"] == 1
            code, shot = run_client(client, socket, "capture", "1", "--out", str(out / "row.png"))
            assert code == 0 and shot["height"] == 32 * expected_scale["y"]
            assert tree["elements"][1999]["id"] == 2000
            code, reply = run_client(client, socket, "raw", '{"op":"scroll-into-view","id":2000}')
            assert code == 0 and reply["ok"], reply
            code, tree = run_client(client, socket, "tree")
            assert code == 0 and tree["elements"][0]["drawn"] is None
            assert tree["elements"][1999]["drawn"]
            code, _ = run_client(client, socket, "capture", "2000", "--out", str(out / "last.png"))
            assert code == 0
            assert decode_png_rgb(out / "last.png")[2] != decode_png_rgb(out / "row.png")[2]
        finally:
            stop_process(p)


if __name__ == "__main__":
    main()
