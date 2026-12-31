#!/usr/bin/env python3
"""End-to-end acceptance test for chrome surfaces (#313), on
examples/chrome-surfaces.

Each state is a real run of the app with --script and --final-frame: an
open menu with its submenu, an open dropdown list, the colour picker, a
tooltip, KeyTips and the command palette. For each it checks:

  - the audit's chrome_text: every expected run of text is measured on the
    expected surface (bar, popup, highlight) and meets 4.5:1;
  - pixels: the bar's gradient, the popup's tiled texture under its bevel,
    the highlight's gradient and bevel, the popup surface's own shadow;
  - the driver tree: menu titles, rows, options and swatches report
    "surface" with "chrome";

at 1x on dummy/software, and at true 2x (a high-density window) where the
platform has one (cocoa on macOS). Then:

  - --surfaces none paints the flat chrome colours and reports no chrome;
  - DAGDA_APPEARANCE_CONTRAST=high ignores the surfaces: the capture and
    tree are byte-identical to --surfaces none;
  - software vs GPU parity (cocoa/metal on macOS, offscreen/opengl
    elsewhere) bit-exact in regions only the surface raster paints, at 1x,
    and at 2x where a high-density window exists;
  - `dagda verify` passes the example and fails it built with
    -define:CHROME_LOW_CONTRAST=true (text_contrast on the popup surface).

    SDL_VIDEODRIVER=dummy python3 examples/chrome-surfaces/tests/e2e_chrome_surfaces.py
"""

import json
import math
import os
import platform
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples" / "gradients" / "tests"))
from e2e_gradients import read_png_rgb  # noqa: E402  (dependency-free PNG decoder)

EXE = ".exe" if os.name == "nt" else ""
SOFTWARE = dict(SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy")

# examples/chrome-surfaces/main.odin
BAR_TOP = (252, 244, 226)
PAPER_LIGHT = (252, 245, 230)
PAPER_DARK = (240, 228, 204)
POPUP_LIGHT = (255, 255, 255)
HI_TOP = (232, 190, 120)
HI_BOTTOM = (204, 150, 72)
HI_LIGHT = (246, 220, 168)
HI_DARK = (160, 110, 46)
FLAT_BAR = (236, 222, 194)
FLAT_HIGHLIGHT = (214, 166, 92)
SWATCHES = {"fill.red": (200, 40, 30), "fill.green": (30, 140, 60), "fill.blue": (30, 70, 200)}

STATES = {
    "menu": [
        {"click": {"role": "menu.title", "text": "Format"}},
        {"key": "down"},
        {"key": "right"},
        {"wait": {"role": "align.left", "drawn": {}}},
    ],
    "dropdown": [
        {"click": {"role": "tb.size"}},
        {"key": "down"},
        {"wait": {"role": "size.12", "drawn": {}}},
    ],
    "picker": [
        {"click": {"role": "tb.fill"}},
        {"wait": {"role": "fill.red", "drawn": {}}},
        {"key": "right"}, {"key": "right"}, {"key": "right"},
    ],
    "tooltip": [
        {"move": {"role": "tb.bold"}},
        {"wait": {"role": "tb.bold", "tooltip": {"visible": True}}, "timeout_ms": 3000},
    ],
    "keytips": [{"driver": {"op": "hint-type", "open": True}}],
    "palette": [{"driver": {"op": "palette-set", "surface": "commands"}}],
}

# (surface, role, text) the audit must measure, open, in each state.
EXPECT_TEXT = {
    "menu": [("bar", "menu.title", "File"), ("highlight", "menu.title", "Format"),
             ("highlight", "menu.item", "Align"), ("popup", "menu.item", "Clear Formatting"),
             ("highlight", "menu.item", "Left"), ("popup", "menu.item", "Center")],
    "dropdown": [("popup", "dropdown.option", "12"), ("popup", "dropdown.option", "14"),
                 ("highlight", "dropdown.option", "18")],
    "picker": [("highlight", "color.more", "More colours...")],
    "tooltip": [("popup", "tooltip", "Bold")],
    "keytips": [("popup", "keytip", "S"), ("popup", "keytip", "B"), ("popup", "keytip", "I"),
                ("highlight", "menu.title", "File")],
    "palette": [("highlight", "palette.row", "Bold"), ("popup", "palette.row", "Italic")],
}

# role -> chrome slot the tree must report in each state.
EXPECT_TREE = {
    "menu": {"format.clear": "popup", "format.align": "highlight", "align.left": "highlight",
             "align.center": "popup"},
    "dropdown": {"size.12": "popup", "size.14": "popup", "size.18": "highlight"},
    "picker": {"fill.red": "popup", "fill.green": "popup", "fill.blue": "popup"},
}


def pixel(img, x, y):
    w, _, buf = img
    off = (y * w + x) * 3
    return tuple(buf[off:off + 3])


def lum(c):
    return sum(c)


def build(src, out, *extra):
    subprocess.run([str(ROOT / "scripts" / "odin.sh"), "build", str(ROOT / src),
                    f"-collection:dagda={ROOT}", f"-out:{out}", *extra], check=True)


def capture(app, tmp, name, steps, env, *args):
    """Runs the app through steps and returns (img, tree, audit) of the frame
    it ends on, or None when the run cannot happen here."""
    script = tmp / f"{name}.json"
    script.write_text(json.dumps({"steps": steps}))
    out = tmp / name
    if out.exists():
        shutil.rmtree(out)
    run = subprocess.run([str(app), *args, "--final-frame", str(out), "--script", str(script)],
                         env=dict(os.environ, **env), capture_output=True, text=True, timeout=90)
    if run.returncode != 0 or not (out / "frame.png").exists():
        return None, run.stderr.strip()[-300:]
    img = read_png_rgb(out / "frame.png")
    tree = json.loads((out / "tree.json").read_text())
    audit = json.loads((out / "audit.json").read_text())
    return (img, tree, audit), ""


def px_range(lo, hi, scale):
    """Output pixels whose centres lie in [lo, hi) logical points."""
    return range(math.ceil(lo * scale - 0.5), math.ceil(hi * scale - 0.5))


def strip(entry):
    """A strip of the surface just above the text, inside its edges: only
    the surface raster paints there (no glyph, border or mark)."""
    t, s = entry["bounds"], entry["surface_bounds"]
    x0, x1 = max(t["x"], s["x"] + 3), min(t["x"] + t["width"], s["x"] + s["width"] - 3)
    y0, y1 = max(t["y"] - 5, s["y"] + 3), t["y"] - 1
    return x0, y0, x1, y1


def check_state(label, state, cap, scale):
    img, tree, audit = cap
    assert tree["scale"] == {"x": scale, "y": scale}, (label, tree["scale"])
    texts = [c for c in audit.get("chrome_text", []) if c["open"]]
    have = {(c["surface"], c["role"], c["text"]) for c in texts}
    for want in EXPECT_TEXT[state]:
        assert want in have, f"{label}: {want} not measured; have {sorted(have)}"
    for c in audit.get("chrome_text", []):
        assert c["contrast"] >= c["required"], f"{label}: low contrast {c}"

    for c in texts:
        x0, y0, x1, y1 = strip(c)
        xs, ys = px_range(x0, x1, scale), px_range(y0, y1, scale)
        seen = {pixel(img, x, y) for y in ys for x in xs}
        if not seen:
            continue
        where = f"{label} {c['surface']} {c['role']} {c['text']!r}"
        if c["surface"] == "popup":
            assert seen <= {PAPER_LIGHT, PAPER_DARK}, f"{where}: texture {seen}"
            if len(xs) >= 8 * scale:
                assert seen == {PAPER_LIGHT, PAPER_DARK}, f"{where}: texture not tiled {seen}"
        elif c["surface"] == "highlight":
            for p in seen:
                assert all(min(a, b) <= v <= max(a, b) for v, a, b in zip(p, HI_TOP, HI_BOTTOM)), f"{where}: {p}"
            s = c["surface_bounds"]
            mid = math.floor((s["y"] + s["height"] / 2) * scale)
            left = math.ceil(s["x"] * scale - 0.5)
            right = math.ceil((s["x"] + s["width"]) * scale - 0.5) - 1
            assert pixel(img, left, mid) == HI_LIGHT, f"{where}: left bevel {pixel(img, left, mid)}"
            if c["text"] != "Align":  # its right end lies under the open submenu
                assert pixel(img, right, mid) == HI_DARK, f"{where}: right bevel {pixel(img, right, mid)}"
        elif c["surface"] == "bar" and state != "palette":  # the palette's scrim covers the bar
            x = math.ceil(c["bounds"]["x"] * scale)
            assert pixel(img, x, 0) == BAR_TOP, f"{where}: bar top {pixel(img, x, 0)}"
            assert lum(pixel(img, x, math.floor(28 * scale))) < lum(BAR_TOP), f"{where}: bar gradient"

    # The popup bevel: light just inside the 1-point border of a menu or list.
    for c in texts:
        if c["surface"] == "popup" and c["role"] in ("menu.item", "dropdown.option"):
            s = c["surface_bounds"]
            x = math.floor(s["x"] * scale) + 1
            y = math.floor((s["y"] + s["height"] / 2) * scale)
            assert pixel(img, x, y) == POPUP_LIGHT, f"{label} popup bevel {c['text']!r}: {pixel(img, x, y)}"

    by_role = {e["role"]: e for e in tree["elements"]}
    for role, slot in EXPECT_TREE.get(state, {}).items():
        surf = by_role[role].get("surface")
        assert surf and surf.get("chrome") == slot, f"{label}: {role} reports {surf}"
        assert surf["state"] == "normal", surf
        if slot == "popup":
            assert surf["image"]["fit"] == "tile" and surf["bevel"]["width"] == 2, surf
            assert surf["shadow"]["blur"] == 10, surf
        else:
            assert "gradient" in surf and surf["bevel"]["kind"] == "raised", surf
    if state == "menu":
        titles = [e for e in tree["elements"] if e["role"] == "menu.title"]
        assert [t["surface"]["chrome"] for t in titles] == ["bar", "highlight"], titles
    if state == "picker":
        for role, rgb in SWATCHES.items():
            d = by_role[role]["drawn"]
            x = math.floor((d["x"] + d["width"] / 2) * scale)
            y = math.floor((d["y"] + d["height"] / 2) * scale)
            assert pixel(img, x, y) == rgb, f"{label}: swatch {role} {pixel(img, x, y)}"


def gpu_regions(state, cap):
    """The strips check_state reads, and one below each text. Under the
    command palette's scrim the bar is blended by the renderer, so it is
    left out there."""
    _, _, audit = cap
    out = []
    for c in audit.get("chrome_text", []):
        if not c["open"] or (state == "palette" and c["surface"] == "bar"):
            continue
        x0, y0, x1, y1 = strip(c)
        out.append((x0, y0, x1, y1))
        # And a strip below the text, clear of descenders.
        t, sb = c["bounds"], c["surface_bounds"]
        out.append((x0, t["y"] + t["height"] + 4, x1, min(t["y"] + t["height"] + 8, sb["y"] + sb["height"] - 3)))
    return out


def compare_regions(label, gpu, sw, regions, scale):
    gi, si = gpu[0], sw[0]
    assert gi[:2] == si[:2], (label, gi[:2], si[:2])
    n = 0
    for x0, y0, x1, y1 in regions:
        for y in px_range(y0, y1, scale):
            for x in px_range(x0, x1, scale):
                g, s = pixel(gi, x, y), pixel(si, x, y)
                assert g == s, f"{label} at ({x},{y}): {g} vs software {s}"
                n += 1
    return n


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-chrome-surfaces-e2e-") as td:
        tmp = Path(td)
        app = tmp / f"chrome-surfaces{EXE}"
        build("examples/chrome-surfaces", app)

        # 1. Every state at 1x on software.
        sw1 = {}
        for state, steps in STATES.items():
            cap, err = capture(app, tmp, f"sw1-{state}", steps, SOFTWARE)
            assert cap, f"{state}: {err}"
            check_state(f"{state} 1x", state, cap, 1)
            sw1[state] = cap

        # The popup surface's own shadow (Palette.popup_shadow is unset).
        flat, err = capture(app, tmp, "flat-menu", STATES["menu"], SOFTWARE, "--surfaces", "none")
        assert flat, err
        img, tree, audit = sw1["menu"]
        clear = next(c for c in audit["chrome_text"] if c["open"] and c["text"] == "Clear Formatting")
        s = clear["surface_bounds"]
        below = (math.floor(s["x"] + s["width"] / 2), math.floor(s["y"] + s["height"] + 4))
        assert lum(pixel(img, *below)) < lum(pixel(flat[0], *below)), (pixel(img, *below), pixel(flat[0], *below))

        # 2. No surfaces: the flat chrome colours, no chrome reports.
        fimg, ftree, faudit = flat
        assert pixel(fimg, 500, 4) == FLAT_BAR, pixel(fimg, 500, 4)
        left = next(e for e in ftree["elements"] if e["role"] == "align.left")["drawn"]
        assert pixel(fimg, math.floor(left["x"] + left["width"] - 4), math.floor(left["y"] + 3)) == FLAT_HIGHLIGHT
        assert "chrome_text" not in faudit
        assert not any("chrome" in e.get("surface", {}) for e in ftree["elements"])

        # 3. High contrast ignores the surfaces: identical to no surfaces.
        hc = dict(SOFTWARE, DAGDA_APPEARANCE_CONTRAST="high")
        on, err = capture(app, tmp, "hc-on", STATES["menu"], hc)
        assert on, err
        off, err = capture(app, tmp, "hc-off", STATES["menu"], hc, "--surfaces", "none")
        assert off, err
        assert (tmp / "hc-on" / "frame.png").read_bytes() == (tmp / "hc-off" / "frame.png").read_bytes()
        assert (tmp / "hc-on" / "tree.json").read_bytes() == (tmp / "hc-off" / "tree.json").read_bytes()
        assert "chrome_text" not in on[2]

        # 4. True 2x (a high-density window) and GPU parity. A GPU frame is
        # compared with a software frame from the same video driver, so the
        # window, its fonts and its density match.
        notes = []
        sw2 = {}
        if platform.system() == "Darwin":
            video, name = "cocoa", "metal"
            for state, steps in STATES.items():
                env = dict(SDL_VIDEODRIVER=video, SDL_RENDER_DRIVER="software", SDL_AUDIODRIVER="dummy",
                           DAGDA_SDL_HIGH_PIXEL_DENSITY="1")
                cap, err = capture(app, tmp, f"sw2-{state}", steps, env)
                if not cap or cap[1]["scale"]["x"] != 2:
                    notes.append(f"no 2x window here ({err or 'the display is 1x'})")
                    sw2 = {}
                    break
                check_state(f"{state} 2x", state, cap, 2)
                sw2[state] = cap
        else:
            video, name = "offscreen", "opengl"
            notes.append("2x needs a high-density window (dagda/sdlhost/chrome_surface_test.odin covers 2x)")
        checked = []
        for scale in (1, 2):
            if scale == 2 and not sw2:
                continue
            base = dict(SDL_VIDEODRIVER=video, SDL_AUDIODRIVER="dummy")
            if scale == 2:
                base["DAGDA_SDL_HIGH_PIXEL_DENSITY"] = "1"
            pixels, ok = 0, True
            for state, steps in STATES.items():
                if scale == 2:
                    ref = sw2[state]
                else:
                    ref, err = capture(app, tmp, f"ref1-{state}", steps, dict(base, SDL_RENDER_DRIVER="software"))
                    if not ref or ref[1]["scale"]["x"] != 1:
                        notes.append(f"{video}/software 1x unavailable: {err or 'the window is not 1x'}")
                        ok = False
                        break
                # Surface regions are compared exactly. A surface's edge is
                # blended over the shadows beneath it, which a GPU renderer
                # otherwise blends itself within one level (docs/shadows.md).
                cap, err = capture(app, tmp, f"gpu{scale}-{state}", steps,
                                   dict(base, SDL_RENDER_DRIVER=name, DAGDA_SHADOW_GPU_BLEND="0"))
                if not cap:
                    notes.append(f"{name} unavailable: {err}")
                    ok = False
                    break
                if cap[0][:2] != ref[0][:2]:
                    notes.append(f"{name} {scale}x skipped: the window was {cap[0][0]}x{cap[0][1]}")
                    ok = False
                    break
                pixels += compare_regions(f"{name} {scale}x {state}", cap, ref, gpu_regions(state, ref), scale)
            if ok:
                checked.append(f"{scale}x ({pixels} px)")
        if checked:
            notes.append(f"exact {name} parity in surface regions at {', '.join(checked)}")
        else:
            notes.append(f"no GPU parity on this host ({name})")

        # 5. dagda verify: passes as shipped, fails a low-contrast popup surface.
        dagda = tmp / f"dagda{EXE}"
        build("tools/dagda", dagda)
        common = ["verify", str(ROOT / "examples" / "chrome-surfaces"), "--widths", "app",
                  "--schemes", "light", "--text-scales", "1", "--json", "--dagda", str(ROOT)]
        ok = subprocess.run([str(dagda), *common, "--out", str(tmp / "verify-ok")],
                            capture_output=True, text=True, timeout=600)
        assert ok.returncode == 0, ok.stdout[-2000:] + ok.stderr[-2000:]
        low = subprocess.run([str(dagda), *common, "--out", str(tmp / "verify-low"),
                              "--define", "CHROME_LOW_CONTRAST=true"],
                             capture_output=True, text=True, timeout=600)
        assert low.returncode == 1, low.stdout[-2000:] + low.stderr[-2000:]
        result = json.loads(low.stdout)["result"]
        found = [f for f in result["findings"] if f["check"] == "text_contrast"]
        assert found, result["findings"]
        assert all("chrome popup surface" in f["message"] and f["element"]["role"] == "menu.item" for f in found), found
        assert all(s["contrast"] < 4.5 for f in found for s in f["seen"]), found

        print(f"e2e_chrome_surfaces: OK (6 states at 1x{' and 2x' if sw2 else ''}, flat and high contrast, "
              f"verify; {'; '.join(notes)})")


if __name__ == "__main__":
    main()
