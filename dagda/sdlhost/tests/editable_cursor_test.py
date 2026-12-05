"""Check the default cursor of an ordinary editable app with injected SDL input."""
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
FixtureWindow = runpy.run_path(
    str(ROOT / "examples/fullscreen-present/tests/e2e_fullscreen_present.py")
)["FixtureWindow"]


def exercise(window):
    def expect_cursor(shape, fullscreen=None):
        deadline = time.monotonic() + 4
        while time.monotonic() < deadline:
            reply = window.send_control("window-info", timeout=deadline - time.monotonic())
            info = dict(part.split("=", 1) for part in reply.split()[2:])
            if info.get("cursor") == shape and (fullscreen is None or info["fullscreen"] == fullscreen):
                return
        raise AssertionError(f"expected cursor={shape}, fullscreen={fullscreen}; got {reply}")

    def invoke(object_id):
        reply = window.call_client("invoke", str(object_id), "activate")
        assert reply["ok"], reply

    def move(x, y, shape):
        assert window.send_control(f"move {x} {y}").startswith("CONTROL_OK")
        expect_cursor(shape)

    window.wait_ready()
    move(60, 50, "Text")       # single-line
    move(60, 170, "Text")      # multiline
    move(410, 160, "Default")  # button
    move(410, 230, "Default")  # read-only label
    print("PASS single-line, multiline, button and label")

    move(60, 50, "Text")
    window.send_control("key f10")
    assert window.call_client("hit-test", "60", "50")["id"] == 10
    expect_cursor("Default")
    window.send_control("key escape")
    expect_cursor("Text")      # underlying field, without moving
    for x in (20, 240):        # title, then empty space in the painted bar
        move(x, 16, "Default")
        invoke(5)
        expect_cursor("Text")
        invoke(5)
        expect_cursor("Default")
    print("PASS popup, bar background and stationary menu visibility changes")

    move(60, 50, "Text")
    invoke(3)
    assert window.call_client("hit-test", "60", "50")["id"] is None
    expect_cursor("Default")
    invoke(3)
    expect_cursor("Text")
    print("PASS stationary pointer when a driver action moves the field away and back")

    window.send_control("down 60 170")
    move(410, 230, "Text")
    window.send_control("up 410 230")
    expect_cursor("Default")
    print("PASS selection drag retains I-beam until release over a label")

    move(60, 50, "Text")
    invoke(6)
    expect_cursor("Default", fullscreen="1")
    invoke(6)
    expect_cursor("Text", fullscreen="0")
    window.send_control("resize 1200x540")
    move(40, 170, "Default")  # left letterbox
    print("PASS fullscreen enter/leave and outside the fitted canvas")


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-cursor-") as tmp:
        app = Path(tmp) / "cursor-test"
        client = Path(tmp) / "dagda-client"
        odin = os.getenv("ODIN", str(ROOT / "scripts/odin.sh"))
        for package, binary in [("dagda/sdlhost/tests/editable_cursor", app), ("examples/dagda-client", client)]:
            subprocess.run([odin, "build", package, "-collection:dagda=.", f"-out:{binary}"],
                           check=True, cwd=ROOT, timeout=90)
        window = FixtureWindow(app, client, "960x540", os.environ.copy())
        try:
            exercise(window)
        finally:
            window.close()


if __name__ == "__main__":
    main()
