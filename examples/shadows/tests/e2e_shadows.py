#!/usr/bin/env python3
"""End-to-end acceptance test for drop shadows (#310), on examples/shadows.

Covers:
  - --snap at 1x (960x600) and 2x (1920x1200) on dummy/software: a hard
    shadow in exactly its colour, a soft shadow fading out, the shadowless
    rectangle untouched, and a byte-identical second snap
  - the --tree file and driver inspect report each shadow as a property
  - capture <id> is the element alone; capture <id> --shadow widens to it
  - hit-test in a shadow reaches what is beneath; invoke lifts the card
  - an open menu with the palette's popup shadow (a script, then a snap)
  - software vs GPU parity of every shadow pixel when a GPU renderer is
    available (offscreen/opengl on Linux, cocoa/metal on macOS; 2x only
    where the display can hold a 1920x1200 window)
"""

import json
import os
import platform
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples" / "gradients" / "tests"))
from e2e_gradients import read_png_rgb  # noqa: E402  (dependency-free PNG decoder)

BG = (232, 236, 242)
HARD = (40, 48, 70)
PLAIN = (150, 196, 165)
SOFTWARE = dict(SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")


def pixel(img, x, y):
    w, _, buf = img
    off = (y * w + x) * 3
    return tuple(buf[off:off + 3])


def lum(c):
    return sum(c)


def build(tmp):
    app = tmp / "shadows"
    client = tmp / "dagda-client"
    for src, out in (("examples/shadows", app), ("examples/dagda-client", client)):
        subprocess.run([str(ROOT / "scripts/odin.sh"), "build", str(ROOT / src),
                        f"-collection:dagda={ROOT}", f"-out:{out}"], check=True)
    return app, client


def snap(app, tmp, name, size, env=SOFTWARE):
    png, tree = tmp / f"{name}.png", tmp / f"{name}.json"
    subprocess.run([str(app), "--size", size, "--snap", str(png), "--tree", str(tree)],
                   env=dict(os.environ, **env), check=True, timeout=60)
    return png, tree


def check_pixels(img, k):
    def at(x, y):
        return pixel(img, int(x * k), int(y * k))

    # Background away from every shadow; the shadowless rectangle and its
    # surroundings are untouched.
    assert at(940, 580) == BG, at(940, 580)
    assert at(810, 410) == PLAIN, at(810, 410)
    for x, y in ((715, 410), (905, 410), (810, 335), (810, 485)):
        assert at(x, y) == BG, ((x, y), at(x, y))
    # Hard shadow: (10, 10) offset, no blur, exactly its colour.
    assert at(645, 150) == HARD, at(645, 150)
    assert at(550, 215) == HARD, at(550, 215)
    assert at(651, 150) == BG and at(465, 215) == BG
    # Soft card shadow: darkest just below the card, fading out.
    below = [at(230, 260 + d) for d in (2, 10, 20)]
    assert lum(below[0]) < lum(below[1]) < lum(below[2]) < lum(BG), below
    assert at(230, 320) == BG, at(230, 320)
    # Ellipse shadow below it; the bounding box corner stays clear.
    assert lum(at(810, 228)) < lum(BG)
    assert at(722, 82) == BG, at(722, 82)


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-shadows-e2e-") as td:
        tmp = Path(td)
        app, client = build(tmp)

        # 1. Software snaps at 1x and 2x.
        imgs = {}
        for k, size in ((1, "960x600"), (2, "1920x1200")):
            png, tree = snap(app, tmp, f"sw{k}", size)
            img = read_png_rgb(png)
            assert img[:2] == (960 * k, 600 * k), img[:2]
            check_pixels(img, k)
            again, _ = snap(app, tmp, f"sw{k}-again", size)
            assert again.read_bytes() == png.read_bytes(), "snapshots of the same state differ"
            els = {e["role"]: e for e in json.loads(tree.read_text())["elements"]}
            assert els["shadow.hard"]["shadow"] == {"offset": {"x": 10, "y": 10}, "blur": 0, "spread": 0,
                                                     "color": "#283046", "rgba": [40, 48, 70, 255]}
            assert els["shadow.card"]["shadow"]["blur"] == 20
            assert "shadow" not in els["shadow.none"] and "shadow" not in els["shadow.lift"]
            # The shadow is not part of the element's bounds or drawn box.
            assert els["shadow.card"]["drawn"] == els["shadow.card"]["bounds"]
            assert els["shadow.card"]["canvas_bounds"] == {"x": 80, "y": 80, "width": 300, "height": 180}
            imgs[k] = img

        # 2. The driver: inspect, capture with and without the shadow,
        # hit-test, invoke.
        sock = tmp / "shadows.sock"
        proc = subprocess.Popen([str(app), "--socket", str(sock)], env=dict(os.environ, **SOFTWARE),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            for _ in range(200):
                if sock.exists():
                    break
                time.sleep(0.05)

            def client_json(*args):
                out = subprocess.check_output([str(client), str(sock), *args], text=True, timeout=20)
                return json.loads(out)

            card = client_json("inspect", "shadow.card")["elements"][0]
            assert card["shadow"]["offset"] == {"x": 0, "y": 8}, card
            plain = client_json("capture", str(card["id"]), "--out", str(tmp / "card.png"))
            assert plain["rect_pixels"] == {"x": 80, "y": 80, "width": 300, "height": 180}, plain["rect_pixels"]
            wide = client_json("capture", str(card["id"]), "--shadow", "--out", str(tmp / "card-shadow.png"))
            r = wide["rect_pixels"]
            assert r["x"] < 80 and r["y"] < 80 and r["x"] + r["width"] > 380 and r["y"] + r["height"] > 268, r
            cw, ch, cbuf = read_png_rgb(tmp / "card-shadow.png")
            assert (cw, ch) == (r["width"], r["height"])
            assert lum(pixel((cw, ch, cbuf), 230 - r["x"], 262 - r["y"])) < lum(BG)
            # No shadow: --shadow changes nothing.
            none = client_json("inspect", "shadow.none")["elements"][0]
            none_cap = client_json("capture", str(none["id"]), "--shadow", "--out", str(tmp / "none.png"))
            assert none_cap["rect_pixels"] == {"x": 720, "y": 340, "width": 180, "height": 140}
            # A point in the card's shadow hits the background.
            hit = client_json("hit-test", "230", "266")
            assert hit["id"] == 1, hit
            lift = client_json("inspect", "shadow.lift")["elements"][0]
            assert client_json("invoke", str(lift["id"]), "activate")["ok"] is True
            card = client_json("inspect", "shadow.card")["elements"][0]
            assert card["shadow"]["blur"] == 40 and card["shadow"]["offset"]["y"] == 22, card["shadow"]
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()

        # 3. An open menu with the palette's popup shadow.
        menu_png = tmp / "menu.png"
        script = tmp / "menu.json"
        script.write_text(json.dumps({"steps": [
            {"click": {"text": "View"}},
            {"expect": {"role": "menu.lift", "drawn": {}}},
            {"snap": str(menu_png)},
        ]}))
        subprocess.run([str(app), "--script", str(script)], env=dict(os.environ, **SOFTWARE),
                       check=True, timeout=60)
        menu = read_png_rgb(menu_png)
        closed = imgs[1]
        # The popup is about (8, 32)-(188, 100); its shadow falls below and
        # to its sides, over the background and the card.
        for x, y in ((100, 104), (191, 70), (5, 70)):
            assert lum(pixel(menu, x, y)) < lum(pixel(closed, x, y)), ((x, y), pixel(menu, x, y), pixel(closed, x, y))
        assert pixel(menu, 300, 140) == pixel(closed, 300, 140)

        # 4. Software vs a GPU renderer.
        if platform.system() == "Darwin":
            gpu = dict(SDL_VIDEODRIVER="cocoa", SDL_RENDER_DRIVER="metal", SDL_AUDIODRIVER="dummy")
        else:
            gpu = dict(SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy")
        checked = []
        for k, size in ((1, "960x600"), (2, "1920x1200")):
            out = tmp / f"gpu{k}"
            out.mkdir()
            run = subprocess.run([str(app), "--size", size, "--final-frame", str(out)],
                                 env=dict(os.environ, **gpu), capture_output=True, text=True, timeout=60)
            if run.returncode != 0 or not (out / "frame.png").exists():
                print(f"e2e_shadows: {gpu['SDL_RENDER_DRIVER']} unavailable: {run.stderr.strip()[:200]}")
                break
            g = read_png_rgb(out / "frame.png")
            if g[:2] != imgs[k][:2]:
                print(f"e2e_shadows: {gpu['SDL_RENDER_DRIVER']} {k}x skipped: the window was {g[0]}x{g[1]}")
                continue
            # Shadow-only regions: below and beside the card, the hard
            # shadow, below the ellipse, around the arrow. A GPU renderer
            # blends each shadow's cached raster itself, which can differ
            # from the exact software blend by one level per channel. Glyph
            # and anti-aliased shape edges are blended by each renderer's
            # own arithmetic (#300) and are compared within 2 levels.
            exact = [(80, 262, 380, 300), (382, 90, 410, 260), (50, 90, 78, 260),
                     (462, 212, 650, 222), (642, 100, 652, 222),
                     (720, 222, 900, 250), (100, 480, 380, 520), (440, 330, 700, 370)]
            for x0, y0, x1, y1 in exact:
                for y in range(y0 * k, y1 * k):
                    for x in range(x0 * k, x1 * k):
                        d = max(abs(a - b) for a, b in zip(pixel(g, x, y), pixel(imgs[k], x, y)))
                        assert d <= 1, (
                            f"{gpu['SDL_RENDER_DRIVER']} {k}x at ({x},{y}): {pixel(g, x, y)} vs software {pixel(imgs[k], x, y)}")
            # Outside those regions, glyph and anti-aliased shape edges differ
            # by each renderer's rounding (#300, #319): drivers such as Mesa's
            # software OpenGL in CI reach 3 levels. That is not shadow
            # behaviour, so report it without failing.
            w, h, gb = g
            sb = imgs[k][2]
            worst, at, over2 = 0, None, 0
            for i in range(0, len(gb), 3):
                d = max(abs(gb[i + c] - sb[i + c]) for c in range(3))
                if d > 2:
                    over2 += 1
                if d > worst:
                    worst, at = d, ((i // 3) % w, (i // 3) // w)
            print(f"e2e_shadows: {gpu['SDL_RENDER_DRIVER']} {k}x edges: worst {worst} at {at}, {over2} pixels over 2 (#319)")
            checked.append(f"{k}x")
        parity = f"{gpu['SDL_RENDER_DRIVER']} parity at {', '.join(checked)}" if checked else "no GPU parity on this host"
        print(f"e2e_shadows: OK (1x/2x software snaps, driver inspect/capture/hit-test, menu popup shadow, {parity})")


if __name__ == "__main__":
    main()
