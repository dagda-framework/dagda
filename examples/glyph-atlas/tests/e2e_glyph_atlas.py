"""Drive the 2,000 real rows and compare their text on software and a GPU."""
import json
from math import sqrt
import os
import re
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
                   check=True, env=env, timeout=60, stdout=subprocess.DEVNULL)
    tree = json.loads((directory / "tree.json").read_bytes())
    return tree, decode_png_rgb(directory / "frame.png")


def check_gallery_skin(app, client, env, out):
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="dg-skin-") as tmp:
        socket = Path(tmp) / "app.sock"
        with tempfile.TemporaryFile(mode="w+") as trace:
            p = subprocess.Popen([app, "--entry", "skins", "--socket", socket],
                                 env=env, stdout=trace)
            try:
                for _ in range(200):
                    if socket.is_socket() or p.poll() is not None:
                        break
                    time.sleep(0.05)
                for role in ("gallery.skin.flat", "gallery.skin.bevelled", "gallery.theme.dark"):
                    code, result = run_client(client, socket, "inspect", role)
                    assert code == 0 and len(result["elements"]) == 1
                    element = result["elements"][0]["id"]
                    code, reply = run_client(client, socket, "invoke", str(element), "activate")
                    assert code == 0 and reply["ok"], reply
                    code, _ = run_client(client, socket, "capture", "--out", str(out / f"{role}.png"))
                    assert code == 0
            finally:
                stop_process(p)
            trace.seek(0)
            frames = re.findall(r"atlas_frame \w+ quads=(\d+) reads=(\d+)", trace.read())
            assert len(frames) >= 3 and all(int(n) > 0 and int(r) == 0 for n,r in frames)
            assert (out/"gallery.skin.flat.png").read_bytes() != (out/"gallery.skin.bevelled.png").read_bytes()


def check_shader_fallback(out, env, video, renderers):
    binary = out / "forced-shader-failure"
    subprocess.run([ROOT / "scripts/odin.sh", "build", ROOT / "examples/glyph-atlas",
                    f"-collection:dagda={ROOT}", "-define:DAGDA_ATLAS_TRACE=true",
                    "-define:DAGDA_ATLAS_FORCE_SHADER_FAILURE=true", f"-out:{binary}"], check=True)
    for renderer in renderers:
        run = subprocess.run([binary, "--bench"], env=dict(env, SDL_VIDEODRIVER=video, SDL_RENDER_DRIVER=renderer),
                             capture_output=True, text=True, check=True, timeout=90)
        frames = re.findall(r"atlas_frame \w+ quads=(\d+) reads=(\d+).* attempts=(\d+)", run.stdout)
        assert len(frames) >= 35 and all(int(q) > 0 and r == "0" and a == "1" for q, r, a in frames), run.stdout
        print(f"{renderer}: one failed shader compilation across {len(frames)} frames")


def check_rotation(out, env, scale):
    binary = out / "element-rotation"
    if scale == 1:
        subprocess.run([ROOT / "scripts/odin.sh", "build", ROOT / "examples/element-rotation",
                        f"-collection:dagda={ROOT}", f"-out:{binary}"], check=True)
    images = []
    for renderer in ("software", "metal"):
        tree, (w, h, rgb) = frame(binary, out, dict(env, SDL_RENDER_DRIVER=renderer),
                                  f"rotation-{renderer}-{scale}", "640x400")
        assert tree["scale"] == {"x": scale, "y": scale}
        images.append(rgb)
    # The 180 x 48 field is rotated 30 degrees about (490,284). Include
    # its edges plus a two-point guard without including the diagonal line.
    cos = sqrt(3)/2
    for y in range(216*scale, 352*scale):
        for x in range(398*scale, 582*scale):
            dx, dy = (x+.5)/scale-490, (y+.5)/scale-284
            if abs(cos*dx+.5*dy) <= 92 and abs(-.5*dx+cos*dy) <= 26:
                i = 3*(y*w+x)
                assert images[0][i:i+3] == images[1][i:i+3], (scale, x, y)
    print(f"Metal: rotated field matches software at {scale}x")


def main():
    out = ROOT / "build/glyph-atlas-check"
    out.mkdir(parents=True, exist_ok=True)
    for name in ("glyph-atlas", "dagda-client", "controls-gallery"):
        subprocess.run([ROOT / "scripts/odin.sh", "build", ROOT / "examples" / name,
                        f"-collection:dagda={ROOT}", "-define:DAGDA_ATLAS_TRACE=true", f"-out:{out/name}"], check=True)
    app, client = out / "glyph-atlas", out / "dagda-client"
    env = dict(os.environ, DAGDA_FONT=str(ROOT / "tests/fonts/dejavu/DejaVuSans.ttf"),
               DAGDA_FONT_SYSTEM="0", SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software")
    mac = sys.platform == "darwin"
    video, gpu = ("cocoa", "metal") if mac else (os.environ.get("DAGDA_GPU_VIDEO", "offscreen"), "opengl")
    # A headless Weston output at scale 2 supplies the CI backing buffer.
    # SDL offscreen has no scaled display and can only exercise density 1.
    for renderer in ("software", gpu):
        run = subprocess.run([out/"controls-gallery", "--final-frame", out/f"gallery-{renderer}"],
                             env=dict(env, SDL_VIDEODRIVER=video, SDL_RENDER_DRIVER=renderer),
                             text=True, capture_output=True, check=True, timeout=60)
        frames = re.findall(rf"atlas_frame {renderer} quads=(\d+) reads=(\d+)", run.stdout)
        # A frame that only repaints icons (the GPU renderers' second frame
        # once vector icons are drawn) submits no glyphs; none may read back.
        assert frames and any(int(quads) > 0 for quads, _ in frames) and all(int(reads) == 0 for _, reads in frames), run.stdout
        print(f"{renderer}: gallery submitted glyph quads with zero text read-backs")
    check_shader_fallback(out, env, video, [gpu, "opengl"] if mac else [gpu])
    check_gallery_skin(out/"controls-gallery", client, env, out)
    scales = (1, 2) if mac or video == "wayland" else (1,)
    for scale in scales:
        size = "640x400"
        backend = dict(env, SDL_VIDEODRIVER=video, DAGDA_SDL_HIGH_PIXEL_DENSITY=str(scale-1))
        if scale == 2:
            run = subprocess.run([app, "--bench", "--cjk"], text=True, capture_output=True, timeout=90,
                                 env=dict(backend, SDL_RENDER_DRIVER=gpu), check=True)
            pages = re.findall(r"pages=(\d+) created=(\d+) evicted=(\d+)", run.stdout)
            assert len(pages) >= 35 and all(int(n) > 8 and new == evicted == "0"
                                           for n, new, evicted in pages[-30:]), run.stdout
            print(f"{gpu}: dense CJK retained {pages[-1][0]} pages with zero warm replacements")
        if mac:
            check_rotation(out, backend, scale)
        sw, image = frame(app, out, backend, f"sw-{scale}", size)
        hw, actual = frame(app, out, dict(backend, SDL_RENDER_DRIVER=gpu), f"gpu-{scale}", size)
        assert sw["scale"] == {"x": scale, "y": scale}, sw["scale"]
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
        p = subprocess.Popen([app, "--socket", socket], env=live_env, stdout=subprocess.DEVNULL)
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
