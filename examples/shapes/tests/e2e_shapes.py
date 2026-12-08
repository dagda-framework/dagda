"""Check the rendered slide and captured drag gestures at 1x and 2x."""
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
Window = runpy.run_path(str(ROOT / "examples/label-style/tests/e2e_label_style.py"))["Window"]
SHEET = (26, 31, 42)


def exercise(window, scale):
    window.wait(lambda line: line.startswith("Listening "))
    elements = window.inspect()
    assert {key: el["kind"] for key, el in elements.items()} == {
        kind: kind for kind in ("rectangle", "ellipse", "line", "image")
    }
    shot = window.shot(scale)

    def expect(x, y, rgb):
        assert shot.at(x, y) == rgb, (scale, x, y, shot.at(x, y), rgb)

    # Adjacent samples distinguish a four-point stroke from a fixed-pixel border.
    expect(50, 20, (255, 190, 0))
    expect(50, 24 - 1/scale, (255, 190, 0))
    expect(50, 24, (10, 120, 200))
    expect(20, 20, SHEET)
    expect(20, 45, (255, 190, 0))
    expect(160, 20, SHEET)
    expect(174, 28, SHEET)
    expect(181, 28, (240, 80, 90))
    # One pixel in from the ellipse's leftmost point and from the stroke's
    # inner edge: those points are anti-aliased edge pixels (#300), these are
    # fully in the stroke and fully in the fill.
    expect(161, 50, (240, 80, 90))
    expect(165, 50, (30, 180, 100))
    expect(220, 20, (240, 80, 90))
    expect(220, 24, (30, 180, 100))
    for x, y in ((30, 190), (70, 160), (110, 130)):
        expect(x, y, (230, 235, 245))
    for x, y in ((25, 194), (115, 126), (70, 168)):
        expect(x, y, SHEET)
    for x, y, color in ((190,130,(255,0,0)), (250,130,(0,255,0)),
                        (190,180,(0,0,255)), (250,180,(255,255,0))):
        expect(x, y, color)
    expect(165, 130, SHEET)  # square PNG centered in a 120x80 box
    window.send("key space")
    shot = window.shot(scale)
    expect(165, 130, (255,0,0))  # stretched across the entire box

    def drag(x, y, dx, dy, cursor):
        def send(op, px, py):
            window.send(f"{op} {px*scale} {py*scale}")
        send("move", x, y)
        deadline = time.monotonic() + 5
        while True:
            start = window.send("window-info")
            line = window.wait(lambda l: l.startswith("CONTROL_OK window-info"), start)
            if f"cursor={cursor}" in line:
                break
            assert time.monotonic() < deadline, (cursor, line)
            time.sleep(0.02)
        send("down", x, y)
        send("move", x+dx, y+dy)
        send("up", x+dx, y+dy)

    for role, el in elements.items():
        rect = el["canvas_bounds"].copy()
        x, y, w, h = (int(rect[k]) for k in ("x", "y", "width", "height"))
        drag(x+15, y+2, 6, 4, "Move")
        rect.update(x=x+6, y=y+4)
        assert window.inspect()[role]["canvas_bounds"] == rect
        drag(x+6+w-2, y+4+h-2, 7, 5, "Resize_NW_SE")
        rect.update(width=w+7, height=h+5)
        assert window.inspect()[role]["canvas_bounds"] == rect


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    compiler = env.get("ODIN", str(ROOT / "scripts/odin.sh"))
    with tempfile.TemporaryDirectory(prefix="dagda-shapes-") as tmp:
        tmp = Path(tmp)
        binary, client = tmp / "shapes", tmp / "client"
        for package, out in (("examples/shapes",binary), ("examples/dagda-client",client)):
            subprocess.run([compiler, "build", package, f"-collection:dagda={ROOT}", f"-out:{out}"],
                           cwd=ROOT, check=True)
        for scale in (1, 2):
            win = Window(binary, client, f"{320*scale}x{240*scale}", env, tmp)
            try:
                exercise(win, scale)
            finally:
                win.close()
            print(f"PASS {env['SDL_VIDEODRIVER']} {scale}x: shape pixels, PNG fit/stretch, four moves and resizes")


if __name__ == "__main__":
    main()
