#!/usr/bin/env python3
"""Process acceptance for issue #238 (examples/themed-chrome).

Runs the real window through --control-stdin (pointer and keys) and
screenshots it, finding each control through dagda-client inspect, in five
themes: the host's built-in dark and light chrome (DAGDA_APPEARANCE_SCHEME),
controls tokens for light and dark (App.palette = controls.palette_of), and
a custom sepia App.palette. In each it reads the pixels of:

  closed    the menu bar; Off, On and Mixed toggles (distinct, On's bar); a
            dropdown trigger and its border; a narrow Button_Style trigger's
            own fill; the colour picker's value bar in the app's red.
  hover     an On toggle and the styled trigger take their hover colours.
  list      an open list: surface, border, keyboard highlight, the selected
            option's mark, the trigger's open (accent) edge.
  picker    an open colour picker: themed surface and swatch outline, the
            accent ring on the current colour, and every swatch in exactly
            the app's colour.
  menus     the open menu title, the menu surface and border, and a submenu
            with its keyboard highlight.

Every theme runs at 1x and 2x window size.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/themed-chrome/tests/e2e_themed_chrome.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/themed-chrome/tests/e2e_themed_chrome.py
"""

import json
import os
import runpy
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
TIMEOUT = 5.0
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]

RED, GREEN, BLUE = (255, 0, 0), (0, 160, 0), (0, 0, 255)
STYLE_FILL, STYLE_HOVER = (200, 60, 40), (220, 90, 60)


def mix(a, b, t=0.5):
    return tuple(int(min(max(x + (y - x) * t + 0.5, 0), 255)) for x, y in zip(a, b))


def hexc(v):
    return ((v >> 16) & 255, (v >> 8) & 255, v & 255)


def theme(bar, popup, border, highlight, accent, control, control_border, off, on, mixed, on_bar,
          swatch_border, mark=None, swatch_sel=None, open_border=None, on_hover=None):
    return dict(bar=bar, popup=popup, border=border, highlight=highlight, title_open=highlight,
                mark=mark or accent, swatch_sel=swatch_sel or accent, open_border=open_border or accent,
                control=control, control_border=control_border, off=off, on=on, mixed=mixed,
                on_bar=on_bar, swatch_border=swatch_border, on_hover=on_hover)


# The host's dark chrome, unchanged since before #238.
DARK = theme(bar=(20, 24, 33), popup=(30, 35, 46), border=(92, 108, 138), highlight=(58, 118, 212),
             accent=(146, 224, 255), open_border=(118, 176, 255), control=(42, 49, 64),
             control_border=(86, 98, 122), off=(42, 49, 64), on=(38, 118, 168), mixed=(78, 66, 118),
             on_bar=(146, 224, 255), swatch_border=(92, 108, 138), on_hover=(48, 134, 186))
DARK["title_open"] = (56, 108, 196)
LIGHT = theme(bar=(250, 251, 253), popup=(255, 255, 255), border=(178, 186, 200), highlight=(214, 228, 252),
              accent=(37, 99, 235), control=(255, 255, 255), control_border=(178, 186, 200),
              off=(255, 255, 255), on=(214, 228, 252), mixed=(234, 228, 251), on_bar=(37, 99, 235),
              swatch_border=(150, 158, 172), on_hover=(200, 218, 250))


def tokens(sheet_surface, raised, border, selection, sel_text, accent, control):
    on_hover = mix(selection, sel_text, 0.08)
    return theme(bar=sheet_surface, popup=raised, border=border, highlight=selection, accent=accent,
                 control=control, control_border=border, off=control, on=selection,
                 mixed=mix(control, selection), on_bar=accent, swatch_border=border, on_hover=on_hover)


# dagda/controls tokens (theme.odin) through palette_of.
TOKENS_LIGHT = tokens(hexc(0xFFFFFF), hexc(0xFFFFFF), hexc(0xD5D9E0), hexc(0xDBE7FE), hexc(0x1E3A8A), hexc(0x2563EB), hexc(0xFFFFFF))
TOKENS_DARK = tokens(hexc(0x1E222A), hexc(0x262B35), hexc(0x343B48), hexc(0x1E3A6E), hexc(0xDCE8FF), hexc(0x2F6BE0), hexc(0x2A303B))
# The example's SEPIA palette.
CUSTOM = theme(bar=(240, 230, 210), popup=(250, 244, 230), border=(170, 140, 100), highlight=(200, 160, 90),
               accent=(160, 80, 20), control=(236, 224, 200), control_border=(150, 120, 80),
               off=(236, 224, 200), on=(200, 160, 90), mixed=mix((236, 224, 200), (200, 160, 90)),
               on_bar=(160, 80, 20), swatch_border=(170, 140, 100), on_hover=mix((200, 160, 90), (30, 20, 10), 0.08))

THEMES = [
    ("dark", "dark", "none", DARK),
    ("light", "light", "none", LIGHT),
    ("tokens-light", "light", "tokens", TOKENS_LIGHT),
    ("tokens-dark", "dark", "tokens", TOKENS_DARK),
    ("custom", "light", "custom", CUSTOM),
]


class Window:
    def __init__(self, binary, client, env, tmp, name, scale, palette):
        self.client, self.tmp, self.name, self.shots = client, Path(tmp), f"{name}-{scale}x", 0
        self.size = (480 * scale, 240 * scale)
        self.sock = Path(tmp) / f"{self.name}.sock"
        self.proc = subprocess.Popen(
            [str(binary), "--palette", palette, "--size", f"{self.size[0]}x{self.size[1]}",
             "--control-stdin", "--socket", str(self.sock)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.buf, self.lines = bytearray(), []
        self.wait(lambda l: l == "READY")
        deadline = time.monotonic() + TIMEOUT
        while not self.sock.exists():
            assert time.monotonic() < deadline, "no socket"
            time.sleep(0.05)

    def _pump(self, wait):
        ready, _, _ = select.select([self.proc.stdout.fileno()], [], [], max(0.0, wait))
        if ready:
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                raise EOFError(f"window exited: {self.proc.stderr.read().decode(errors='replace')}")
            self.buf.extend(chunk)
            while (nl := self.buf.find(b"\n")) >= 0:
                self.lines.append(self.buf[:nl].decode())
                del self.buf[: nl + 1]

    def wait(self, pred, start=0):
        deadline = time.monotonic() + TIMEOUT
        while True:
            for line in self.lines[start:]:
                if pred(line):
                    return line
            if time.monotonic() > deadline:
                raise TimeoutError(f"no matching line in {self.lines[start:]}")
            self._pump(deadline - time.monotonic())

    def send(self, *cmds):
        for cmd in cmds:
            start = len(self.lines)
            self.proc.stdin.write((cmd + "\n").encode())
            self.proc.stdin.flush()
            line = self.wait(lambda l: l.startswith("CONTROL_"), start)
            assert line.startswith("CONTROL_OK"), (cmd, line)

    def elements(self):
        out = subprocess.run([str(self.client), str(self.sock), "inspect"],
                             capture_output=True, text=True, timeout=TIMEOUT).stdout
        resp = json.loads(out)
        assert resp.get("ok") is True, resp
        return resp["elements"]

    def bounds(self, role=None, text=None):
        for e in self.elements():
            if (role and e["role"] == role) or (text and e.get("text") == text and e["bounds"]["width"] > 0):
                b = e["bounds"]
                assert b["width"] > 0, (role, text, b)
                return b
        raise AssertionError(f"no element {role or text}")

    def click(self, b):
        self.send(f"click {b['x'] + b['width'] / 2} {b['y'] + b['height'] / 2}")

    def shot(self):
        self.shots += 1
        path = self.tmp / f"{self.name}-{self.shots}.png"
        self.send(f"screenshot {path}")
        w, h, px = decode_png_rgb(path)
        assert (w, h) == self.size, (w, h, self.size)

        def at(x, y):
            x, y = int(x), int(y)
            i = (y * w + x) * 3
            return tuple(px[i:i + 3])
        return at

    def close(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
            self.proc.wait(timeout=TIMEOUT)
        except Exception:
            self.proc.kill()
            self.proc.wait()


def expect(what, got, want):
    assert got == want, f"{what}: got {got}, want {want}"


def near_edge(at, x, y, want, what):
    """A 1-point border may land on either neighbouring pixel when the canvas
    scale is not a whole number."""
    got = [at(x + d, y) for d in (-1, 0, 1)]
    assert want in got, f"{what}: {got}, want {want}"


def run(binary, client, env, tmp, name, scheme, palette, want, scale):
    e = dict(env, DAGDA_APPEARANCE_SCHEME=scheme)
    w = Window(binary, client, e, tmp, name, scale, palette)
    try:
        at = w.shot()
        expect("menu bar", at(w.size[0] - 4, 4), want["bar"])
        fills = []
        for role, key in (("tb.italic", "off"), ("tb.bold", "on"), ("tb.underline", "mixed")):
            b = w.bounds(role)
            fills.append(at(b["x"] + 4, b["y"] + 4))
            expect(f"{key} toggle", fills[-1], want[key])
        assert len(set(fills)) == 3, f"toggle states look alike: {fills}"
        bold = w.bounds("tb.bold")
        expect("On bar", at(bold["x"] + 4, bold["y"] + bold["height"] - 3), want["on_bar"])
        size = w.bounds("tb.size")
        expect("dropdown trigger", at(size["x"] + 4, size["y"] + 4), want["control"])
        near_edge(at, size["x"], size["y"] + size["height"] / 2, want["control_border"], "dropdown border")
        font = w.bounds("tb.font")
        expect("styled trigger", at(font["x"] + font["width"] / 2, font["y"] + 3), STYLE_FILL)
        fill = w.bounds("tb.fill")
        expect("picker value", at(fill["x"] + 10, fill["y"] + fill["height"] - 7), RED)

        w.send(f"move {bold['x'] + 4} {bold['y'] + 4}")
        expect("On toggle hover", w.shot()(bold["x"] + 4, bold["y"] + 4), want["on_hover"])
        w.send(f"move {font['x'] + font['width'] / 2} {font['y'] + 3}")
        expect("styled trigger hover", w.shot()(font["x"] + font["width"] / 2, font["y"] + 3), STYLE_HOVER)

        # An open list, the keyboard highlight moved to 18.
        w.click(size)
        w.send("key down")
        at = w.shot()
        rows = {r: w.bounds(f"size.{r}") for r in ("12", "14", "18")}
        expect("list surface", at(rows["12"]["x"] + rows["12"]["width"] - 6, rows["12"]["y"] + 3), want["popup"])
        expect("list highlight", at(rows["18"]["x"] + rows["18"]["width"] - 6, rows["18"]["y"] + 3), want["highlight"])
        expect("selected mark", at(rows["14"]["x"] + 5, rows["14"]["y"] + rows["14"]["height"] / 2), want["mark"])
        near_edge(at, size["x"], size["y"] + size["height"] / 2, want["open_border"], "open trigger edge")
        w.send("key escape")

        # An open colour picker.
        w.click(fill)
        at = w.shot()
        for role, color in (("fill.red", RED), ("fill.green", GREEN), ("fill.blue", BLUE)):
            sw = w.bounds(role)
            expect(f"{role} keeps the app's colour", at(sw["x"] + sw["width"] / 2, sw["y"] + sw["height"] / 2), color)
        red = w.bounds("fill.red")
        expect("picker surface", at(red["x"] + red["width"] / 2, red["y"] - 5), want["popup"])
        expect("swatch outline", at(red["x"], red["y"] + red["height"] / 2), want["swatch_border"])
        expect("current colour ring", at(red["x"] - 2, red["y"] + red["height"] / 2), want["swatch_sel"])
        w.send("key escape")

        # The menu and its submenu.
        title = w.bounds(text="Format")
        w.click(title)
        w.send("key down", "key right")
        at = w.shot()
        expect("open title", at(title["x"] + 2, title["y"] + 2), want["title_open"])
        clear = w.bounds("format.clear")
        expect("menu surface", at(clear["x"] + clear["width"] - 4, clear["y"] + 2), want["popup"])
        left = w.bounds("align.left")
        expect("submenu highlight", at(left["x"] + left["width"] - 4, left["y"] + 2), want["highlight"])
        center = w.bounds("align.center")
        expect("submenu surface", at(center["x"] + center["width"] - 4, center["y"] + 2), want["popup"])
        w.send("key escape", "key escape")
    finally:
        w.close()


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "dummy")
    env = dict(os.environ, SDL_VIDEODRIVER=driver, SDL_AUDIODRIVER=os.environ.get("SDL_AUDIODRIVER", "dummy"))
    (ROOT / "build").mkdir(exist_ok=True)
    binary, client = ROOT / "build" / "themed-chrome", ROOT / "build" / "dagda-client"
    for target, out in (("examples/themed-chrome", binary), ("examples/dagda-client", client)):
        subprocess.run([ODIN, "build", target, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)
    with tempfile.TemporaryDirectory(prefix="dagda-chrome-") as tmp:
        for name, scheme, palette, want in THEMES:
            for scale in (1, 2):
                run(binary, client, env, tmp, name, scheme, palette, want, scale)
                print(f"ok {driver} {name} {scale}x")
    print("All themed-chrome checks passed.")


if __name__ == "__main__":
    sys.exit(main())
