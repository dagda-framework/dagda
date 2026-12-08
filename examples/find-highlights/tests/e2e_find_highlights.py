#!/usr/bin/env python3
"""End-to-end test for examples/find-highlights (#291, docs/styled-text.md).

Drives the real window over --control-stdin and reads it back through the
driver (dagda-client inspect and the focus op) and window screenshots, at 1x
and 2x, on SDL_VIDEODRIVER=dummy or offscreen:

  1. Every match of the find query is highlighted in a read-only label and in
     an unfocused editable field; inspect reports each highlight's bytes,
     text, background and text colour, and the current match differs.
  2. Typing in the find field updates the highlights on every keystroke while
     the find field keeps text focus.
  3. Next moves the current match (into the other field and back around)
     without taking text focus from the find field: the next keystroke still
     edits the query.
  4. Pixels: highlight colours are painted inside the right element, follow
     the current match, and a selection in the slide field paints over its
     highlights.
"""

import json
import os
import runpy
import subprocess
import tempfile
import threading
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
DECODE_PNG = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]
TIMEOUT = 15.0

MATCH_BG = {"r": 255, "g": 226, "b": 92, "a": 255}
CURRENT_BG = {"r": 255, "g": 150, "b": 50, "a": 255}
MATCH_INK = {"r": 20, "g": 20, "b": 20, "a": 255}

# Canvas coordinates (600x360); the window is scaled by SCALE.
QUERY = (200, 42)
NEXT = (455, 42)
SLIDE = (450, 300)
NOTES_BOX = (20, 112, 300, 340)
SLIDE_BOX = (320, 112, 580, 340)


class App:
    def __init__(self, binary, client, tmp, scale):
        self.scale = scale
        self.client = client
        self.socket = tmp / f"find-{scale}.sock"
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"
        self.err = open(tmp / f"stderr-{scale}.txt", "wb")
        self.proc = subprocess.Popen(
            [str(binary), "--size", f"{600 * scale}x{360 * scale}", "--control-stdin", "--socket", str(self.socket)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, env=env)
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l == "READY")
        deadline = time.monotonic() + TIMEOUT
        while not self.socket.exists():
            assert time.monotonic() < deadline, "no driver socket"
            time.sleep(0.05)

    def _pump(self):
        fd = self.proc.stdout.fileno()
        while True:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                chunk = b""
            with self.cond:
                if not chunk:
                    self.eof = True
                    self.cond.notify_all()
                    return
                self.buf.extend(chunk)
                while (nl := self.buf.find(b"\n")) >= 0:
                    self.lines.append(bytes(self.buf[:nl]).decode("utf-8").rstrip("\r"))
                    del self.buf[: nl + 1]
                self.cond.notify_all()

    def wait(self, pred, start=0):
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                remaining = deadline - time.monotonic()
                assert remaining > 0, f"timed out; last lines {self.lines[-5:]}"
                assert not self.eof, "the app exited"
                self.cond.wait(remaining)

    def send(self, cmd):
        """Sends one control line and waits until the host has handled it and
        rebuilt (window-info is answered after)."""
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)
        return start

    def click(self, at):
        self.send(f"click {at[0] * self.scale} {at[1] * self.scale}")

    def matches(self, query, start=0):
        """Waits for the app's MATCHES line for query (a commit can arrive
        after the control reply), lets the host rebuild, and returns it."""
        line = self.wait(lambda l: l.startswith(f"MATCHES query={query} "), start)
        self.send("window-info")
        return dict(tok.split("=", 1) for tok in line[len("MATCHES "):].split(" "))

    def driver(self, *args):
        out = subprocess.run([str(self.client), str(self.socket), *args], capture_output=True,
                             timeout=TIMEOUT, encoding="utf-8")
        assert out.returncode == 0, (args, out.stdout, out.stderr)
        return json.loads(out.stdout)

    def element(self, role):
        els = self.driver("inspect", role)["elements"]
        assert len(els) == 1, (role, els)
        return els[0]

    def text_focus(self):
        reply = self.driver("raw", '{"op":"focus"}')
        assert reply["ok"], reply
        path = reply["path"]
        return path[0]["role"] if path else None

    def pixels(self, tmp, name):
        png = tmp / f"{name}-{self.scale}x.png"
        self.send(f"screenshot {png}")
        return DECODE_PNG(png)

    def close(self):
        self.proc.stdin.write(b"quit\n")
        self.proc.stdin.flush()
        self.proc.wait(timeout=TIMEOUT)
        self.err.close()
        assert self.proc.returncode == 0, f"exited {self.proc.returncode}"


def count(img, box, color, scale):
    w, _, px = img  # flat RGB bytes
    want = bytes((color["r"], color["g"], color["b"]))
    x0, y0, x1, y1 = (v * scale for v in box)
    n = 0
    for y in range(y0, y1):
        row = bytes(px[(y * w + x0) * 3:(y * w + x1) * 3])
        n += sum(1 for i in range(0, len(row), 3) if row[i:i + 3] == want)
    return n


def highlights(app, role):
    return app.element(role).get("highlights", [])


def check_scale(binary, client, tmp, scale):
    app = App(binary, client, tmp, scale)
    try:
        # 1. Initial query "harbour": two matches in each field.
        notes, slide = highlights(app, "doc.notes"), highlights(app, "doc.slide")
        assert [h["text"] for h in notes] == ["harbour", "harbour"], notes
        assert [h["text"] for h in slide] == ["Harbour", "harbour"], slide
        assert notes[0]["background"] == CURRENT_BG and notes[1]["background"] == MATCH_BG, notes
        assert all(h["background"] == MATCH_BG for h in slide), slide
        assert all(h["color"] == MATCH_INK for h in notes + slide)
        text = app.element("doc.notes")["text"]
        assert all(text[h["start"]:h["end"]] == h["text"] for h in notes), "byte ranges index the text"
        assert "highlights" not in app.element("find.query"), "the find field has no highlights"

        img = app.pixels(tmp, "initial")
        assert count(img, NOTES_BOX, CURRENT_BG, scale) > 0, "current match painted in the notes"
        assert count(img, NOTES_BOX, MATCH_BG, scale) > 0, "second notes match painted"
        assert count(img, SLIDE_BOX, MATCH_BG, scale) > 0, "slide matches painted"
        assert count(img, SLIDE_BOX, CURRENT_BG, scale) == 0, "no current match in the slide"

        # 2. Type a new query a key at a time; the highlights follow each key
        # and the find field keeps focus.
        app.click(QUERY)
        assert app.text_focus() == "find.query", app.text_focus()
        app.send("key ctrl+a")
        start = app.send("key backspace")
        app.matches("", start)
        assert highlights(app, "doc.notes") == [] and highlights(app, "doc.slide") == []
        seen = []
        for ch in "cran":
            start = app.send(f"text {ch}")
            m = app.matches(seen[-1] + ch if seen else ch, start)
            seen.append(m["query"])
            want = int(m["notes"]) + int(m["slide"])
            got = highlights(app, "doc.notes") + highlights(app, "doc.slide")
            assert len(got) == want, (m, got)
            assert all(h["text"].lower() == m["query"] for h in got), got
            assert app.text_focus() == "find.query"
        assert seen == ["c", "cr", "cra", "cran"], seen
        notes, slide = highlights(app, "doc.notes"), highlights(app, "doc.slide")
        assert [h["text"] for h in notes] == ["cran"] and [h["text"] for h in slide] == ["cran"], (notes, slide)
        assert notes[0]["background"] == CURRENT_BG and slide[0]["background"] == MATCH_BG

        # 3. Next moves the current match into the slide and keeps focus in
        # the find field: the next key still edits the query.
        start = app.send("text e")
        app.matches("crane", start)
        start = app.send(f"click {NEXT[0] * scale} {NEXT[1] * scale}")
        app.matches("crane", start)
        assert app.text_focus() == "find.query", "Next keeps text focus in the find field"
        notes, slide = highlights(app, "doc.notes"), highlights(app, "doc.slide")
        assert notes[0]["background"] == MATCH_BG and slide[0]["background"] == CURRENT_BG, (notes, slide)
        img = app.pixels(tmp, "next")
        assert count(img, SLIDE_BOX, CURRENT_BG, scale) > 0 and count(img, NOTES_BOX, CURRENT_BG, scale) == 0
        start = app.send(f"click {NEXT[0] * scale} {NEXT[1] * scale}")  # wraps to the first match
        assert app.matches("crane", start)["current"] == "0"
        assert highlights(app, "doc.notes")[0]["background"] == CURRENT_BG
        start = app.send("text s")
        m = app.matches("cranes", start)
        assert m["notes"] == "0" and m["slide"] == "0", m
        assert highlights(app, "doc.notes") == [] and highlights(app, "doc.slide") == []
        start = app.send("key backspace")
        app.matches("crane", start)
        assert len(highlights(app, "doc.notes")) == 1 and app.text_focus() == "find.query"

        # 4. A selection in the slide paints over its highlights.
        app.click(SLIDE)
        assert app.text_focus() == "doc.slide"
        app.send("key ctrl+a")
        img = app.pixels(tmp, "selected")
        assert count(img, SLIDE_BOX, MATCH_BG, scale) == 0, "selection covers the slide highlight"
        assert count(img, NOTES_BOX, CURRENT_BG, scale) > 0, "the notes highlight stays"
        assert len(highlights(app, "doc.slide")) == 1, "selecting does not change the highlights"
    finally:
        app.close()


def main():
    driver_name = os.environ.get("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-find-e2e-") as tmp:
        tmp = Path(tmp)
        binary, client = tmp / "find-highlights", tmp / "dagda-client"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"], check=True)
        subprocess.run([ODIN, "build", str(ROOT / "examples/dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client}"], check=True)
        for scale in (1, 2):
            check_scale(binary, client, tmp, scale)
            print(f"PASS [{driver_name}] {scale}x: highlights in label and field, per-keystroke updates, Next keeps find focus, pixels, selection on top")


if __name__ == "__main__":
    main()
