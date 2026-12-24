#!/usr/bin/env python3
"""End-to-end test for skins (#314) on the control gallery's skins page.

  * Each of the four skins (the built-in default and the gallery's flat,
    bevelled and textured skins, built from token sets alone) is snapped
    headlessly at UI scale 1 and 2. Pixels inside the Save button, the
    field, the panel, the picker bar, the gallery's own entry list and the
    sheet are each skin's: flat colours, raised and inset bevels over
    gradients, tiled paper and nine-slice art (linen panels, buttons, fields). Bevels scale with
    the UI scale; nine-slice corners keep their natural size.
  * The tree reports the role surfaces (#312 "surface" key) for a skin and
    none for the default skin.
  * A running gallery switches skins live through the driver: one invoke
    per skin, then a window capture matches a fresh --snap of that skin in
    the content area, so every control (the chrome's entry list too)
    restyled in the frame after the invoke, without reopening the window.
  * The skin drives the host chrome (#313): with the page's size dropdown
    open, the list is painted with the skin's surface_raised (bevel and
    gradient, nine-slice card art), the tree reports "chrome":"popup" on
    its rows, the lit row stays the flat selection colour, and the
    default skin paints flat chrome. The audit measures that text on the
    surface.
  * GPU parity (cocoa/metal on macOS, offscreen/opengl elsewhere) is exact
    at 1x and 2x inside regions the surface raster paints: the sheet, the
    Save button's face clear of its label, the field's face clear of its
    text and the panel below its label. For the bevelled and textured
    skins it includes the anti-aliased rounded edges of the Save button and
    the field (CPU coverage, composited exactly); glyphs and #300 flat
    contours are left out (#319).

Usage: python3 tests/controls/gallery_skins_e2e.py   (builds what it needs)
"""

import json
import math
import os
import platform
import runpy
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXE = ".exe" if os.name == "nt" else ""
READ_PNG = runpy.run_path(str(ROOT / "examples/surfaces/tests/e2e_surfaces.py"))["read_png_rgb"]

SKINS = ["default", "flat", "bevelled", "textured"]
ENTRY = "skins"
ENTRY_INDEX = 10
PICK = {skin: 10000 + 100 * ENTRY_INDEX + 1 + i for i, skin in enumerate(SKINS)}
W, H = 960, 640
# At UI scale 2 the sample controls need a wider window for their two
# columns (a taller one would not fit some screens for the GPU run).
WIDTH = {1: W, 2: 1400}

PAPER = {(0xDC, 0xCF, 0xB1), (0xE4, 0xD9, 0xBF), (0xE9, 0xDF, 0xC8)}
LINEN = {(0xF1, 0xE9, 0xD6), (0xEB, 0xE2, 0xCC)}

FAILS = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + ("" if cond else f": {detail}"), flush=True)
    if not cond:
        FAILS.append(name)


def odin():
    if os.name == "nt":
        return ["powershell", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts/odin.ps1")]
    return [str(ROOT / "scripts/odin.sh")]


class Img:
    def __init__(self, path):
        self.w, self.h, self.buf = READ_PNG(Path(path))

    def at(self, x, y):
        o = (int(y) * self.w + int(x)) * 3
        return tuple(self.buf[o:o + 3])


def near(a, b, tol=3):
    return all(abs(x - y) <= tol for x, y in zip(a, b))


def snap(gallery, skin, scale, out, env=None):
    png, tree = out / f"{skin}-{scale}x.png", out / f"{skin}-{scale}x.json"
    e = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
    e.pop("DAGDA_SKIN", None)
    subprocess.run([str(gallery), "--entry", ENTRY, "--skin", skin, "--theme", "light", "--scale", str(scale),
                    "--size", f"{WIDTH[scale]}x{H}", "--snap", str(png), "--tree", str(tree)],
                   env=e, check=True, timeout=60, stdout=subprocess.DEVNULL)
    return Img(png), json.loads(tree.read_text())


def bounds(tree, role=None, id=None):
    for e in tree["elements"]:
        if (role is not None and e["role"] == role) or (id is not None and e["id"] == id):
            b = e["bounds"]
            return b["x"], b["y"], b["width"], b["height"], e
    raise AssertionError(f"no element {role or id}")


def field_face(tree):
    fx, fy, fw, fh, _ = bounds(tree, role="skins.field")
    for e in tree["elements"]:
        b = e["bounds"]
        if e["role"] == "" and (b["x"], b["y"], b["width"], b["height"]) == (fx, fy, fw, fh):
            return fx, fy, fw, fh, e
    return fx, fy, fw, fh, None


def check_skin(img, tree, skin, scale):
    tag = f"{skin} {scale}x"
    sx, sy, sw, sh, save = bounds(tree, role="skins.save")
    px, py, pw, ph, _ = bounds(tree, role="panel")
    fx, fy, fw, fh, face = field_face(tree)
    bx, by, bw, bh, _ = bounds(tree, role="gallery.skins")
    sheet = img.at(img.w - 10, 320)
    mid = img.at(sx + 8, sy + sh / 2)
    field = img.at(fx + 4, fy + fh / 2)
    panel = img.at(px + 6, py + ph - 4)
    bar = img.at(bx + bw - 8, by + bh / 2)
    entries = img.at(20, 600)  # the gallery's own entry list, below its rows
    if skin == "default":
        check(f"{tag}: sheet, button, field, panel are the built-in light tokens",
              # sheet, control, sunken field, surface panel, the bar on the sheet, the surface sidebar
              (sheet, mid, field, panel, bar, entries) == ((255, 255, 255), (255, 255, 255), (255, 255, 255), (0xF4, 0xF5, 0xF7), (255, 255, 255), (0xF4, 0xF5, 0xF7)),
              (sheet, mid, field, panel, bar, entries))
        check(f"{tag}: no surface in the tree", "surface" not in save and face is None and
              not any(e["role"] == "sheet" for e in tree["elements"]), save)
    elif skin == "flat":
        check(f"{tag}: flat faces", (sheet, mid, field, panel) == ((0xF7, 0xF7, 0xF5), (0xEE, 0xEE, 0xE8), (0xEF, 0xEF, 0xEA), (255, 255, 255)),
              (sheet, mid, field, panel))
        check(f"{tag}: flat control surface in the tree", save["surface"]["color"] == {"r": 0xEE, "g": 0xEE, "b": 0xE8, "a": 255}, save.get("surface"))
    elif skin == "bevelled":
        bevel = 2 * scale
        check(f"{tag}: sheet gradient", near(sheet, (0xC0, 0xC0, 0xC0), 4), sheet)
        check(f"{tag}: raised bevel lit top-left", img.at(sx + 1, sy + bevel + 3) == (255, 255, 255) and img.at(sx + bevel - 1, sy + sh / 2) == (255, 255, 255),
              (img.at(sx + 1, sy + bevel + 3), img.at(sx + bevel - 1, sy + sh / 2)))
        # The border token is transparent, so the bevel's outer pixel shows.
        check(f"{tag}: no border over the bevel", img.at(sx, sy + sh / 2) == (255, 255, 255) and img.at(sx + 8, sy + sh - 1) == (0x40, 0x40, 0x40),
              (img.at(sx, sy + sh / 2), img.at(sx + 8, sy + sh - 1)))
        check(f"{tag}: raised bevel dark bottom", img.at(sx + 8, sy + sh - 2) == (0x40, 0x40, 0x40), img.at(sx + 8, sy + sh - 2))
        check(f"{tag}: bevel is {bevel}px wide", img.at(sx + 8, sy + sh - 1 - bevel) != (0x40, 0x40, 0x40), img.at(sx + 8, sy + sh - 1 - bevel))
        check(f"{tag}: gradient face", near(mid, (0xD4, 0xD0, 0xC8), 3) and img.at(sx + 8, sy + bevel + 1) != mid, (mid, img.at(sx + 8, sy + bevel + 1)))
        check(f"{tag}: inset field (dark top-left, white face)", img.at(fx + bevel - 1, fy + fh / 2) == (0x80, 0x80, 0x80) and field == (255, 255, 255),
              (img.at(fx + bevel - 1, fy + fh / 2), field))
        # A toolbar sits on the window's own sheet; panels and the sidebar are the surface role.
        check(f"{tag}: panel and entry list are the surface role, the bar is the sheet",
              panel == entries == (0xD4, 0xD0, 0xC8) and near(bar, (0xC0, 0xC0, 0xC0), 4), (panel, bar, entries))
        s = save["surface"]
        check(f"{tag}: tree surface has gradient and a scaled raised bevel", "gradient" in s and s["bevel"]["kind"] == "raised" and s["bevel"]["width"] == bevel, s)
    elif skin == "textured":
        run = {img.at(img.w - 24 + i, 560) for i in range(16)}
        check(f"{tag}: sheet is tiled paper", run <= PAPER and len(run) >= 2, run)
        check(f"{tag}: panel and entry list are linen (a nine-slice with a tiled centre), the bar is paper",
              {panel, entries} <= LINEN and bar in PAPER, (panel, bar, entries))
        # Nine-slice corners keep their natural size at every UI scale: the
        # lit line is the second pixel at 1x and 2x.
        check(f"{tag}: nine-slice lit line", img.at(sx + 1, sy + sh / 2) == (0xF6, 0xEB, 0xD2) and img.at(sx + 2, sy + sh / 2) != (0xF6, 0xEB, 0xD2),
              (img.at(sx + 1, sy + sh / 2), img.at(sx + 2, sy + sh / 2)))
        check(f"{tag}: no border over the nine-slice rims", img.at(sx, sy + sh / 2) == (0x5A, 0x46, 0x32) and img.at(px, py + ph / 2) == (0xB9, 0xA2, 0x7C),
              (img.at(sx, sy + sh / 2), img.at(px, py + ph / 2)))
        check(f"{tag}: two-tone button face", img.at(sx + 8, sy + sh * 0.3) == (0xE6, 0xD0, 0xA4) and img.at(sx + 8, sy + sh * 0.8) == (0xDC, 0xC2, 0x8F),
              (img.at(sx + 8, sy + sh * 0.3), img.at(sx + 8, sy + sh * 0.8)))
        check(f"{tag}: field face", field == (0xFF, 0xFB, 0xF0), field)
        check(f"{tag}: tree surface is a nine-slice image", save["surface"]["image"]["fit"] == "nine_slice", save.get("surface"))


def gpu_regions(tree, scale):
    """Logical-pixel boxes [x0, y0, x1, y1) painted only by the surface
    raster: no glyph, no stroke and no anti-aliased contour inside."""
    sx, sy, sw, sh, _ = bounds(tree, role="skins.save")
    fx, fy, fw, fh, _ = field_face(tree)
    px, py, pw, ph, _ = bounds(tree, role="panel")
    r = 6 * scale  # past rounded corners and the bevel's corner joins
    return [
        (WIDTH[scale] - 16, 60, WIDTH[scale] - 2, 560),            # sheet
        (int(sx) + 1, int(sy + r), int(sx) + 20, int(sy + sh - r)),  # button face, left of its label
        (int(fx) + 1, int(fy + r), int(fx) + 9, int(fy + fh - r)),   # field face, left of its text
        (int(px) + 2, int(py + 32 * scale), int(px + pw) - 2, int(py + ph - 5 * scale)),  # panel below its label
    ]


def edge_regions(tree, scale):
    """Boxes over the rounded corners and sides of the Save button and the
    field, one pixel beyond their bounds: the surface raster's edge
    coverage, with no border stroke over it in these skins."""
    out = []
    for x, y, w, h in (bounds(tree, role="skins.save")[:4], field_face(tree)[:4]):
        x0, y0, x1, y1 = int(x) - 1, int(y) - 1, int(x + w) + 1, int(y + h) + 1
        d = 6 * scale  # clear of the field text, which starts 8 points in
        out += [
            (x0, y0, x0 + d, y1),  # left side and both left corners
            (x1 - d, y0, x1, y1),  # right side and both right corners
            (x0, y0, x0 + 2 * d, y0 + d),  # top-left run
            (x0, y1 - d, x0 + 2 * d, y1),  # bottom-left run
        ]
    return out


def gpu_parity(gallery, tmp, shots):
    if platform.system() == "Darwin":
        gpu = dict(SDL_VIDEODRIVER="cocoa", SDL_RENDER_DRIVER="metal", SDL_AUDIODRIVER="dummy")
    else:
        gpu = dict(SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy")
    name = gpu["SDL_RENDER_DRIVER"]
    done = []
    for skin in ("flat", "bevelled", "textured"):
        for scale in (1, 2):
            out = tmp / f"gpu-{skin}-{scale}"
            out.mkdir()
            env = dict(os.environ, **gpu)
            env.pop("DAGDA_SKIN", None)
            run = subprocess.run([str(gallery), "--entry", ENTRY, "--skin", skin, "--theme", "light", "--scale", str(scale),
                                  "--size", f"{WIDTH[scale]}x{H}", "--final-frame", str(out)],
                                 env=env, capture_output=True, text=True, timeout=60)
            if run.returncode != 0 or not (out / "frame.png").exists():
                print(f"gallery_skins_e2e: {name} unavailable: {run.stderr.strip()[:200]}")
                return f"no GPU parity on this host ({name})"
            g = Img(out / "frame.png")
            s, tree = shots[(skin, scale)]
            if (g.w, g.h) != (s.w, s.h):
                print(f"gallery_skins_e2e: {name} {skin} {scale}x skipped: the window was {g.w}x{g.h}")
                continue
            bad = None
            regions = gpu_regions(tree, scale) + (edge_regions(tree, scale) if skin != "flat" else [])
            for x0, y0, x1, y1 in regions:
                for y in range(y0, y1):
                    for x in range(x0, x1):
                        if g.at(x, y) != s.at(x, y):
                            bad = bad or (x, y, g.at(x, y), s.at(x, y))
            check(f"{name} {skin} {scale}x: surface regions and edges match software exactly", bad is None, bad)
            # The open dropdown: its popup surface strips (#313 chrome).
            cap, err = open_dropdown(gallery, tmp, skin, scale, gpu, f"gpu-dd-{skin}-{scale}")
            soft = shots.get(("dropdown", skin, scale))
            if cap is None or soft is None:
                check(f"{name} {skin} {scale}x: dropdown frame", False, err)
                continue
            g, s = cap[0], soft[0]
            strips = chrome_strips(soft[2])
            n, bad = 0, None
            for x0, y0, x1, y1 in strips:
                for y in range(y0, y1):
                    for x in range(x0, x1):
                        n += 1
                        if g.at(x, y) != s.at(x, y):
                            bad = bad or (x, y, g.at(x, y), s.at(x, y))
            check(f"{name} {skin} {scale}x: chrome popup surface matches software exactly ({n} pixels)", bad is None and n > 0, bad)
            done.append(f"{skin} {scale}x")
    return f"exact {name} parity: {', '.join(done)}" if done else f"no GPU parity on this host ({name})"


def live_switch(gallery, client, tmp, shots):
    sock = tmp / "g.sock"
    env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
    env.pop("DAGDA_SKIN", None)
    proc = subprocess.Popen([str(gallery), "--entry", ENTRY, "--theme", "light", "--socket", str(sock), "--size", f"{W}x{H}"],
                            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

    def cli(*args):
        out = subprocess.check_output([str(client), str(sock), *args], text=True, timeout=10)
        return json.loads(out) if out.strip().startswith("{") else out

    try:
        deadline = time.monotonic() + 20
        while not sock.exists():
            assert proc.poll() is None and time.monotonic() < deadline, "gallery did not open its socket"
            time.sleep(0.05)
        for skin in ["textured", "bevelled", "flat", "default"]:
            cli("invoke", str(PICK[skin]), "activate")
            png = tmp / f"live-{skin}.png"
            cli("capture", "--out", str(png))
            live = Img(png)
            want, tree = shots[(skin, 1)]
            # The content area and the chrome's entry list, below the picker
            # (whose focus ring follows the invoke) and above the status line.
            bad = None
            for y in range(168, 590, 3):
                for x in range(12, 940, 3):
                    if live.at(x, y) != want.at(x, y):
                        bad = bad or (x, y, live.at(x, y), want.at(x, y))
            check(f"live switch to {skin}: the next frame matches a fresh {skin} snap", bad is None, bad)
            els = {e["role"]: e for e in cli("inspect")["elements"]}
            picked = els[f"gallery.skin.{skin}"]
            check(f"live switch to {skin}: its picker is on", picked.get("toggle") == "on", picked)
            check(f"live switch to {skin}: status says so", els["gallery.status"]["text"] == f"Skin {skin}", els["gallery.status"]["text"])
    finally:
        proc.terminate()
        proc.wait(timeout=10)


DROPDOWN = {"steps": [
    {"click": {"role": "skins.size"}},
    {"key": "down"},
    {"wait": {"role": "skins.size.option", "text": "Size 18", "drawn": {}}},
]}
SELECTION = {"default": (0xE2, 0xEA, 0xFF), "flat": (0xCC, 0xED, 0xE9), "bevelled": (0x00, 0x00, 0x80), "textured": (0xE9, 0xD3, 0xA6)}


def open_dropdown(gallery, tmp, skin, scale, env, name):
    """The final frame with the size dropdown open: (img, tree, audit), or
    None when this renderer cannot run here."""
    script = tmp / "dropdown.json"
    script.write_text(json.dumps(DROPDOWN))
    out = tmp / name
    e = dict(os.environ, **env)
    e.pop("DAGDA_SKIN", None)
    run = subprocess.run([str(gallery), "--entry", ENTRY, "--skin", skin, "--theme", "light", "--scale", str(scale),
                          "--size", f"{WIDTH[scale]}x{H}", "--final-frame", str(out), "--script", str(script)],
                         env=e, capture_output=True, text=True, timeout=90)
    if run.returncode != 0 or not (out / "frame.png").exists():
        return None, run.stderr.strip()[-300:]
    return (Img(out / "frame.png"), json.loads((out / "tree.json").read_text()), json.loads((out / "audit.json").read_text())), ""


def chrome_strips(audit):
    """Strips of the popup surface just above and below each open text
    (inside its edges): only the surface raster paints there."""
    out = []
    for c in audit.get("chrome_text", []):
        if not c["open"]:
            continue
        t, sb = c["bounds"], c["surface_bounds"]
        x0, x1 = max(t["x"], sb["x"] + 3), min(t["x"] + t["width"], sb["x"] + sb["width"] - 3)
        out.append((x0, max(t["y"] - 5, sb["y"] + 3), x1, t["y"] - 1))
        out.append((x0, t["y"] + t["height"] + 4, x1, min(t["y"] + t["height"] + 8, sb["y"] + sb["height"] - 3)))
        # The popup's left edge beside the text: with an alpha-0 chrome
        # border the surface raster paints it too (the rim or bevel).
        out.append((sb["x"], t["y"], sb["x"] + 3, t["y"] + t["height"]))
    return [(math.ceil(a), math.ceil(b), math.ceil(c), math.ceil(d)) for a, b, c, d in out if c > a and d > b]


def check_chrome(cap, skin, scale):
    img, tree, audit = cap
    tag = f"{skin} {scale}x dropdown"
    rows = {e["text"]: e for e in tree["elements"] if e["role"] == "skins.size.option"}
    check(f"{tag}: the list is open", sorted(rows) == ["Size 12", "Size 14", "Size 18"], sorted(rows))
    lit = rows["Size 18"]["bounds"]
    hl = img.at(lit["x"] + lit["width"] - 6, lit["y"] + lit["height"] / 2)
    check(f"{tag}: the lit row is the flat selection colour", hl == SELECTION[skin] and "surface" not in rows["Size 18"], (hl, rows["Size 18"].get("surface")))
    texts = [c for c in audit.get("chrome_text", []) if c["open"]]
    if skin == "default":
        check(f"{tag}: flat chrome, no chrome surface", all("surface" not in r for r in rows.values()) and not texts,
              [r.get("surface") for r in rows.values()])
        b = rows["Size 12"]["bounds"]
        check(f"{tag}: popup is the surface_raised token", img.at(b["x"] + b["width"] - 6, b["y"] + 4) == (255, 255, 255), img.at(b["x"] + b["width"] - 6, b["y"] + 4))
        return
    pops = [rows[t].get("surface", {}) for t in ("Size 12", "Size 14")]
    check(f"{tag}: rows report the popup chrome surface", all(p.get("chrome") == "popup" for p in pops), pops)
    check(f"{tag}: the audit measures its text on the surface", len(texts) >= 2 and all(c["surface"] == "popup" and c["contrast"] >= 4.5 for c in texts),
          [(c["text"], c["surface"], c.get("contrast")) for c in texts])
    sb = texts[0]["surface_bounds"]
    x, y, w, h = sb["x"], sb["y"], sb["width"], sb["height"]
    mid = img.at(x + w - 8, y + 4 + 2)
    if skin == "flat":
        check(f"{tag}: flat raised surface", pops[0]["color"] == {"r": 255, "g": 255, "b": 255, "a": 255} and "shadow" in pops[0], pops[0])
    elif skin == "bevelled":
        # The chrome border is alpha 0, so the bevel is the popup's edge.
        check(f"{tag}: no chrome border: the bevel is the outer pixel", img.at(x, y + h / 2) == (255, 255, 255) and img.at(x + w / 2, y + h - 1) == (0x40, 0x40, 0x40),
              (img.at(x, y + h / 2), img.at(x + w / 2, y + h - 1)))
        check(f"{tag}: raised bevel inside the popup", img.at(x + 1, y + h / 2) == (255, 255, 255) and img.at(x + w / 2, y + h - 2) == (0x40, 0x40, 0x40),
              (img.at(x + 1, y + h / 2), img.at(x + w / 2, y + h - 2)))
        check(f"{tag}: gradient popup face", near(img.at(x + w - 8, y + h / 2), (0xD4, 0xD0, 0xC8), 6) and "gradient" in pops[0], img.at(x + w - 8, y + h / 2))
    elif skin == "textured":
        check(f"{tag}: no chrome border: the card's own rim is the outer pixel", img.at(x, y + h / 2) == (0x6B, 0x54, 0x35) and img.at(x + w / 2, y + h - 1) == (0x6B, 0x54, 0x35),
              (img.at(x, y + h / 2), img.at(x + w / 2, y + h - 1)))
        check(f"{tag}: nine-slice card art (gold inner line, paper face)", img.at(x + 1, y + h / 2) == (0xC9, 0xA8, 0x6A) and mid == (0xF6, 0xF0, 0xE1),
              (img.at(x + 1, y + h / 2), mid))
        check(f"{tag}: tree names the card image", pops[0]["image"]["fit"] == "nine_slice", pops[0])


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-skins-e2e-") as td:
        tmp = Path(td)
        gallery, client = tmp / f"controls-gallery{EXE}", tmp / f"dagda-client{EXE}"
        for src, out in (("examples/controls-gallery", gallery), ("examples/dagda-client", client)):
            subprocess.run(odin() + ["build", src, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)
        shots = {}
        for skin in SKINS:
            for scale in (1, 2):
                img, tree = snap(gallery, skin, scale, tmp)
                check_skin(img, tree, skin, scale)
                shots[(skin, scale)] = (img, tree)
        live_switch(gallery, client, tmp, shots)
        soft = dict(SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")
        for skin in SKINS:
            for scale in (1, 2):
                cap, err = open_dropdown(gallery, tmp, skin, scale, soft, f"dd-{skin}-{scale}")
                check(f"{skin} {scale}x: the dropdown script runs", cap is not None, err)
                if cap:
                    check_chrome(cap, skin, scale)
                    shots[("dropdown", skin, scale)] = cap
        note = gpu_parity(gallery, tmp, shots)
        print(f"gallery_skins_e2e: {note}")
    print(f"{len(FAILS)} failed" if FAILS else "all passed")
    raise SystemExit(1 if FAILS else 0)


if __name__ == "__main__":
    main()
