"""Exercise captured gestures, text input, drawing, and the driver in one live SDL host."""
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
shared = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))
EXE = shared["EXE"]


def exercise(proc, client, sock, tmp):
    reader = shared["DeadlineLineReader"](proc.stdout)
    trace = []
    assert reader.read_line("startup") == f"Listening {sock}"

    def control(cmd):
        proc.stdin.write((cmd + "\n").encode())
        proc.stdin.flush()
        deadline = time.monotonic() + 5
        while True:
            line = reader.read_line(cmd, deadline - time.monotonic())
            if line.startswith("CONTROL_"):
                assert line.startswith("CONTROL_OK"), (cmd, line)
                return line
            trace.append(line)

    def call(*args, ok=True):
        code, reply = shared["run_client"](client, sock, *args)
        assert reply["ok"] == ok and (code == 0) == ok, (args, reply)
        return reply

    def box():
        return call("inspect", "box.text")["elements"][0]

    def revision():
        return call("edits", "7")["revision"]

    def coords():
        r = box()["canvas_bounds"]
        return tuple(r[k] for k in ("x", "y", "width", "height"))

    def shape(want):
        deadline = time.monotonic() + 3
        while True:
            line = control("window-info")
            if re.search(rf"\bcursor={want}\b", line, re.IGNORECASE):
                return
            assert time.monotonic() < deadline, (want, line)

    def hover(point, target, region, cursor):
        start = len(trace)
        control(f"move {point}")
        shape(cursor)
        # Drain any callback flushed after the most recent window-info.
        control("window-info")
        expected = f"HOVER target={'true' if target else 'false'} id={target} region={region}"
        assert expected in trace[start:], (expected, trace[start:])

    def text(want):
        assert box()["text"] == want, box()

    assert coords() == (100, 80, 320, 160)
    text("abcd")
    assert revision() == 0
    elements = call("inspect")["elements"]
    frame, = [el for el in elements if el["kind"] == "frame"]
    handles = [el for el in elements if el["kind"] == "handle"]
    assert frame["canvas_bounds"] == box()["canvas_bounds"] and not frame["actions"]
    assert len(handles) == 8 and all(not el["actions"] for el in handles)
    assert call("hit-test", "103", "83")["id"] == 7

    shot = tmp / "box.png"
    control(f"screenshot {shot}")
    w, h, pixels = shared["decode_png_rgb"](shot)
    assert (w, h) == (800, 500)
    def color(x, y):
        i = 3 * (y*w+x)
        return tuple(pixels[i:i+3])
    # Distinguish the thin stroke and filled corner from the text area.
    assert color(180, 80) == color(106, 86) == (118, 176, 255)
    assert color(180, 82) != color(180, 80)

    for point, region, cursor in [
        ("102 110", "Border", "Move"), ("103 83", "NW", "Resize_NW_SE"),
        ("416 84", "NE", "Resize_NE_SW"), ("260 83", "N", "Resize_NS"),
        ("416 160", "E", "Resize_EW"), ("200 105", "Interior", "Text"),
    ]:
        hover(point, 7, region, cursor)
    hover("30 40", 0, "Interior", "Default")
    control("click 30 40")
    assert not any(el["kind"] == "handle" for el in call("inspect")["elements"])
    control("click 102 110")
    assert sum(el["kind"] == "handle" for el in call("inspect")["elements"]) == 8
    assert revision() == 0
    print("PASS border selection, painted frame and handles, hover targets and all seven pointer shapes")

    # This click is inside the text padding before the first glyph.
    control("click 110 100")
    control("text Q")
    text("Qabcd")
    primary = "cmd" if os.sys.platform == "darwin" else "ctrl"
    control(f"key {primary}+z")
    text("abcd")
    control("click 350 100")  # after the last glyph
    control("key left")
    control("key left")
    rev = revision()
    control("down 102 110")
    control("move 132 130")
    control("move 152 140")
    shape("Move")
    assert coords() == (150, 110, 320, 160) and revision() == rev
    control("up 152 140")
    assert revision() == rev + 1
    text("abcd")
    control("text X")
    text("abXcd")
    print("PASS interior click placed caret; multi-motion drag preserved ab|cd and committed once")

    # Resize and undo the SE corner. Cancel a subsequent move before button-up.
    r = revision()
    control("down 466 266")
    control("move 506 296")
    shape("Resize_NW_SE")
    control("up 506 296")
    assert coords() == (150, 110, 360, 190) and revision() == r + 1
    control(f"key {primary}+z")
    assert coords() == (150, 110, 320, 160)
    r = revision()
    control("down 152 140")
    control("move 252 190")
    assert coords() == (250, 160, 320, 160)
    control("key escape")
    control("up 252 190")
    assert coords() == (150, 110, 320, 160) and revision() == r
    text("abXcd")
    print("PASS resize, geometry undo, and Escape rollback without a revision")

    # The selected X stays marked during the drag of the composing box.
    control("key shift+left")
    control("preedit 하")
    r = revision()
    control("down 152 140")
    control("move 172 145")
    control("up 172 145")
    text("abXcd")
    assert coords() == (170, 115, 320, 160) and revision() == r + 1
    control("window-info")
    comp_lines = lambda: [s for s in trace if s.startswith("COMPOSITION")]
    assert comp_lines() == ["COMPOSITION id=7 active=true"], trace
    control("text 한")
    text("ab한cd")
    control("window-info")
    assert revision() == r + 2
    assert comp_lines() == ["COMPOSITION id=7 active=true", "COMPOSITION id=7 active=false"], trace
    assert trace.index(f"COMMIT rev={r+2}") < trace.index("COMPOSITION id=7 active=false")
    control("key enter")
    control("text Y")
    text("ab한\nYcd")
    print("PASS preedit survived moving its box, committed once, and kept the multiline caret")

    old = coords()
    r = revision()
    args = ("7", "set_rect", str(r), "rect", "90", "70", "301.5", "151")
    call("preview", *args)
    assert coords() == old and revision() == r
    call("commit", *args)
    assert coords() == (90, 70, 301.5, 151) and revision() == r + 1
    assert call("commit", *args, ok=False)["error"] == "Stale_Revision"
    control(f"key {primary}+z")
    assert coords() == old
    print("PASS driver set_rect preview/commit, stale rejection and undo")


def main():
    with tempfile.TemporaryDirectory(prefix="box-edit-") as d:
        tmp = Path(d)
        app, client = tmp / ("box-edit"+EXE), tmp / ("dagda-client"+EXE)
        odin = os.getenv("ODIN", str(ROOT / "scripts/odin.sh"))
        for package, binary in [("box-edit", app), ("dagda-client", client)]:
            subprocess.run([odin, "build", f"examples/{package}", "-collection:dagda=.", f"-out:{binary}"],
                           cwd=ROOT, check=True, timeout=90)
        sock = tmp / "box.sock"
        proc = subprocess.Popen([str(app), "--control-stdin", "--socket", str(sock)],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        try:
            exercise(proc, client, sock, tmp)
            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            assert proc.wait(timeout=5) == 0 and not sock.exists()
        finally:
            shared["stop_process"](proc)


if __name__ == "__main__":
    main()
