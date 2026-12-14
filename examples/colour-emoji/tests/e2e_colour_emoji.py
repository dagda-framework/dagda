"""Colour glyph pixels on two renderers, plus editing and chrome in the live app."""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import DeadlineLineReader, decode_png_rgb, run_client, stop_process, wait_for_role_text

FONTS = (
    "/System/Library/Fonts/Apple Color Emoji.ttc", "C:/Windows/Fonts/seguiemj.ttf",
    "/usr/share/fonts/noto/NotoColorEmoji.ttf", "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
    "/usr/share/fonts/google-noto-color-emoji-fonts/NotoColorEmoji.ttf",
)
FAMILY = "👨‍👩‍👧‍👦"


def ink_groups(image, scale, y0, y1):
    """Find the five separated glyphs against the uniform label background."""
    w, _, rgb = image
    def pixel(x, y):
        p = (y*w + x)*3
        return tuple(rgb[p:p+3])
    bg = pixel(20*scale, y0*scale)
    ink = {}
    for x in range(20*scale, 380*scale):
        colors = [pixel(x, y) for y in range(y0*scale, y1*scale)]
        if any(p != bg for p in colors):
            ink[x] = colors
    groups = []
    columns = []
    for x in ink:
        if not columns or x - columns[-1][-1] > 3*scale:
            columns.append([])
        columns[-1].append(x)
    for i, cols in enumerate(columns):
        pixels = [p for x in cols for p in ink[x] if p != bg]
        assert len(set(pixels)) >= 4, "glyph has no internal detail"
        # Some Noto releases deliberately draw the family as a neutral
        # silhouette. Its grey highlights must survive the foreground tint.
        if not any(max(p)-min(p) > 25 for p in pixels):
            assert i == 1 and any(min(p) > 110 for p in pixels), "expected intrinsic colour"
        groups.append(pixels)
    assert len(groups) == 5, f"expected five emoji, found {len(groups)}"
    return bg, groups


def pixels(app, out, env):
    video, renderer = ("cocoa", "metal") if sys.platform == "darwin" else ("offscreen", "opengl")
    for scale in (1, 2):
        size = f"{400*scale}x{192*scale}"
        sw = out / f"software-{scale}.png"
        subprocess.run([app, "--size", size, "--snap", sw], env=env, check=True, timeout=30)
        image = decode_png_rgb(sw)
        w, h, rgb = image
        assert (w, h) == (400*scale, 192*scale)
        bg, solid = ink_groups(image, scale, 10, 60)
        dim_bg, dim = ink_groups(image, scale, 72, 122)
        # Each channel's peak must obey source-over at alpha 128, including
        # the styled span's red and blue channels and the green label's red.
        assert bg == dim_bg
        for original, faded in zip(solid, dim):
            for channel in range(3):
                peak = max(p[channel] for p in original)
                actual = max(p[channel] for p in faded)
                expected = (128*peak + 127*bg[channel] + 127)//255
                assert abs(actual-expected) <= 1, (actual, expected)
        gpu = out / f"{renderer}-{scale}"
        gpu.mkdir(exist_ok=True)
        subprocess.run([app, "--size", size, "--final-frame", gpu], check=True, timeout=30,
                       env=dict(env, SDL_VIDEODRIVER=video, SDL_RENDER_DRIVER=renderer))
        gw, gh, grgb = decode_png_rgb(gpu / "frame.png")
        assert (gw, gh) == (w, h)
        for y in range(10*scale, 122*scale):
            start, end = (y*w + 20*scale)*3, (y*w + 380*scale)*3
            assert grgb[start:end] == rgb[start:end], f"{renderer} differs on row {y} at {scale}x"
        print(f"{scale}x: five colour glyphs, text opacity, exact {renderer} parity")


def edit(app, client, out, env):
    with tempfile.TemporaryDirectory(prefix="dg-emoji-", dir="/tmp") as tmp:
        sock = Path(tmp) / "app.sock"
        p = subprocess.Popen([app, "--socket", sock, "--control-stdin"], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, env=dict(env, DAGDA_EDIT_TRACE="-"))
        try:
            reader = DeadlineLineReader(p.stdout)
            def until(prefix):
                while True:
                    line = reader.read_line(prefix, timeout=10)
                    if line.startswith(prefix):
                        return line
            def command(cmd, selection=None):
                p.stdin.write((cmd+"\n").encode())
                p.stdin.flush()
                acknowledged = False
                selected = selection is None
                while not (acknowledged and selected):
                    line = reader.read_line(cmd, timeout=10)
                    if line.startswith("CONTROL_"):
                        assert line.startswith("CONTROL_OK"), line
                        acknowledged = True
                    if selection and line.startswith("EDIT "):
                        state = dict(token.split("=", 1) for token in line.split()[1:])
                        selected = (int(state["caret"]), int(state["anchor"])) == selection
            until("Listening ")
            def element(role):
                code, reply = run_client(client, sock, "inspect", role)
                assert code == 0, reply
                return reply["elements"][0]
            assert element("emoji.field")["text"] == "A"+FAMILY+"B"
            end = 1 + len(FAMILY.encode())
            command("click 350 155", (end+1, end+1))
            command("key left", (end, end))
            command("key left", (1, 1))
            command("key shift+right", (end, 1))
            command("text X")
            wait_for_role_text(client, sock, "emoji.field", "AXB")
            command("right-click 30 30")
            bounds = element("emoji.reset")["bounds"]
            shot = out / "menu.png"
            command(f"screenshot {shot}")
            w, _, rgb = decode_png_rgb(shot)
            colors = [tuple(rgb[(y*w+x)*3:(y*w+x)*3+3])
                      for y in range(int(bounds["y"])+2, int(bounds["y"]+bounds["height"])-2)
                      for x in range(int(bounds["x"])+2, int(bounds["x"]+bounds["width"])-2)]
            assert any(r > 160 and g > 100 and b < 100 for r, g, b in colors), "menu emoji absent"
            command("quit")
            assert p.wait(timeout=5) == 0
        finally:
            stop_process(p)
    print("Driver verified ZWJ selection replacement and colour in host chrome")


def main():
    if not any(Path(p).is_file() for p in FONTS):
        print("SKIP: no Apple Color Emoji, Segoe UI Emoji or Noto Color Emoji font installed")
        return
    out = ROOT / "build/colour-emoji"
    out.mkdir(parents=True, exist_ok=True)
    app, client = out / "emoji", out / "dagda-client"
    for example, binary in (("colour-emoji", app), ("dagda-client", client)):
        subprocess.run([ROOT/"scripts/odin.sh", "build", ROOT/"examples"/example,
                        f"-collection:dagda={ROOT}", f"-out:{binary}"], check=True)
    env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_RENDER_DRIVER="software",
               DAGDA_FONT=str(ROOT/"tests/fonts/dejavu/DejaVuSans.ttf"))
    pixels(app, out, env)
    edit(app, client, out, env)


if __name__ == "__main__":
    main()
