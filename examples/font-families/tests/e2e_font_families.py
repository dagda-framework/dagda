#!/usr/bin/env python3
"""Per-run and default font families (#219), in the real window.

examples/font-families registers DejaVu Serif and DejaVu Sans from the
vendored files in tests/fonts/dejavu. Its editable caption "Caption credit"
takes DejaVu Serif from its default family and a span sets "credit" in
DejaVu Sans; a read-only copy shows the same in presentation; editable
references are all Serif and all Sans; a label whose default family does not
exist sits beside one with no family. Every element uses the same size.

The test drives the window through --control-stdin, reads the caret and
preedit geometry from DAGDA_EDIT_TRACE, and captures elements through the
driver (dagda-client capture):

  pixels    "Caption" in the caption (editable) and in the read-only copy is
            pixel for pixel the Serif reference's, "credit" the Sans
            reference's; Serif and Sans "credit" differ; the missing family
            paints exactly like no family (the UI font).
  caret     Home then Right through the caption: each step's width is the
            Serif reference's over "Caption ", the Sans reference's over
            "credit".
  preedit   a preedit at the end of the caption is measured in Sans (as at
            the end of the Sans reference), at its start in Serif.
  hit       a click on a caret stop inside "credit" lands on that offset.
  edit      text typed there joins the Sans run: after the same insertion in
            the Sans reference, the two words match pixel for pixel; the
            commit reaches the app.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/font-families/tests/e2e_font_families.py [--no-build]
"""

import os
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = ROOT / "scripts" / "odin.sh"
APP = ROOT / "build" / "font-families"
CLIENT = ROOT / "build" / "dagda-client"
CAPTION, PRESENT, REF_SERIF, REF_SANS, MISSING, UI = 1, 2, 3, 4, 5, 6
TEXT = "Caption credit"
SPLIT = 8  # "credit" starts here

failures = []


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else f": {detail}"))
    if not ok:
        failures.append(name)


def read_png(path):
    data = Path(path).read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    pos, idat = 8, bytearray()
    while pos < len(data):
        length, ctype = struct.unpack(">I4s", data[pos:pos + 8])
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, depth, ct = struct.unpack(">IIBB", chunk[:10])
            assert depth == 8 and ct in (2, 6), (depth, ct)
            bpp = 4 if ct == 6 else 3
        elif ctype == b"IDAT":
            idat.extend(chunk)
    raw, stride = zlib.decompress(bytes(idat)), w * bpp
    rows, prev = [], bytearray(stride)
    for y in range(h):
        ft = raw[y * (stride + 1)]
        row = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            a = row[i - bpp] if i >= bpp else 0
            b, c = prev[i], (prev[i - bpp] if i >= bpp else 0)
            if ft == 1:
                row[i] = (row[i] + a) & 0xFF
            elif ft == 2:
                row[i] = (row[i] + b) & 0xFF
            elif ft == 3:
                row[i] = (row[i] + ((a + b) >> 1)) & 0xFF
            elif ft == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                row[i] = (row[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 0xFF
        rows.append(row)
        prev = row
    return w, h, [[sum(r[x * bpp:x * bpp + 3]) // 3 for x in range(w)] for r in rows]


def words(path):
    """The ink of the element's two words, each cropped to its own box.

    Text is light on a dark field: ink is any pixel well above the field's
    own grey. The two words are split at the widest run of empty columns."""
    w, h, grey = read_png(path)
    inner = [row[3:w - 3] for row in grey[3:h - 3]]  # inside the border
    bg = sorted(v for row in inner for v in row)[len(inner) * len(inner[0]) // 2]
    mask = [[1 if v > bg + 60 else 0 for v in row] for row in inner]
    cols = [any(mask[y][x] for y in range(len(mask))) for x in range(len(mask[0]))]
    inked = [x for x, c in enumerate(cols) if c]
    assert inked, path
    gaps, run = [], None
    for x in range(inked[0], inked[-1] + 1):
        if not cols[x]:
            run = (run[0], x) if run else (x, x)
        elif run:
            gaps.append((run[1] - run[0] + 1, run[0], run[1]))
            run = None
    _, a, b = max(gaps)

    def crop(x0, x1):
        sub = [row[x0:x1] for row in mask]
        ys = [y for y, row in enumerate(sub) if any(row)]
        xs = [x for x in range(x1 - x0) if any(row[x] for row in sub)]
        return tuple(tuple(row[xs[0]:xs[-1] + 1]) for row in sub[ys[0]:ys[-1] + 1])

    return crop(inked[0], a), crop(b + 1, inked[-1] + 1)


class App:
    def __init__(self, tmp, video):
        self.sock = tmp / f"{video}.sock"
        self.trace = tmp / f"{video}.trace"
        self.tmp = tmp
        env = dict(os.environ, SDL_VIDEODRIVER=video, SDL_AUDIODRIVER="dummy",
                   SDL_RENDER_DRIVER="software", DAGDA_CARET_BLINK="0",
                   DAGDA_EDIT_TRACE=str(self.trace))
        # A UI font unlike both families, so the missing family's fallback
        # is visible; the vendored Sans when Liberation is not installed.
        liberation = Path("/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf")
        if not liberation.exists():
            liberation = Path("/usr/share/fonts/liberation/LiberationSans-Regular.ttf")
        env["DAGDA_FONT"] = str(liberation if liberation.exists() else ROOT / "tests/fonts/dejavu/DejaVuSans.ttf")
        self.proc = subprocess.Popen([str(APP), "--socket", str(self.sock), "--control-stdin"],
                                     env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True)
        assert self.proc.stdout.readline().strip() == "READY"
        for _ in range(200):
            if self.sock.exists():
                break
            time.sleep(0.05)
        self.elements = {}
        out = self.client("inspect")
        import json
        for e in json.loads(out)["elements"]:
            self.elements[e["id"]] = e

    def client(self, *args):
        return subprocess.run([str(CLIENT), str(self.sock), *map(str, args)], check=True,
                              capture_output=True, text=True, timeout=30).stdout

    def control(self, line):
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()
        while True:
            out = self.proc.stdout.readline()
            assert out, f"app exited on {line!r}"
            if out.startswith("CONTROL_OK") or out.startswith("CONTROL_ERR"):
                assert out.startswith("CONTROL_OK"), out
                return out
            if out.startswith("COMMIT"):
                self.commits.append(out.strip())

    commits = []

    def state(self, field, want=None, timeout=5.0):
        """The field's latest traced editing state, waiting (up to timeout)
        for one that satisfies want: the trace is written when a frame is
        presented, which can be after the control command returns."""
        deadline = time.monotonic() + timeout
        last = None
        while True:
            lines = [l for l in self.trace.read_text().splitlines() if f" field={field} " in l] if self.trace.exists() else []
            if lines:
                kv = dict(t.split("=", 1) for t in lines[-1].split()[1:])
                clusters = [] if kv["preedit_clusters"] == "-" else [
                    tuple(float(v) for v in c.split(":")) for c in kv["preedit_clusters"].split(",")]
                last = {"seq": int(kv["seq"]), "caret": int(kv["caret"]), "x": float(kv["caret_x"]),
                        "y": float(kv["caret_y"]), "composing": kv["composing"] == "true",
                        "focused": kv["focused"] == "true", "clusters": clusters,
                        "text": bytes.fromhex(kv["text_hex"]).decode() if kv["text_hex"] != "-" else ""}
                if want is None or want(last):
                    return last
            if time.monotonic() > deadline:
                return last
            time.sleep(0.02)

    def focus(self, field):
        b = self.elements[field]["bounds"]
        self.control(f"click {b['x'] + b['width'] - 8} {b['y'] + b['height'] / 2}")
        st = self.state(field, lambda s: s["focused"])
        self.control("key end")
        return self.state(field, lambda s: s["caret"] == len(s["text"]) and not s["composing"])

    def stops(self, field):
        self.focus(field)
        self.control("key home")
        xs = [self.state(field, lambda s: s["caret"] == 0)["x"]]
        for k in range(1, len(TEXT) + 1):
            self.control("key right")
            xs.append(self.state(field, lambda s, k=k: s["caret"] == k)["x"])
        return xs

    def capture(self, field, name):
        out = self.tmp / f"{name}.png"
        self.client("capture", field, "--out", out)
        return out

    def close(self):
        try:
            self.control("quit")
        except Exception:
            pass
        try:
            return self.proc.wait(10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            return -1


def run(video):
    print(f"--- {video}")
    with tempfile.TemporaryDirectory(prefix="dagda-ff.") as td:
        app = App(Path(td), video)
        try:
            ref_serif = words(app.capture(REF_SERIF, "ref_serif"))
            ref_sans = words(app.capture(REF_SANS, "ref_sans"))
            for field, name in ((CAPTION, "caption"), (PRESENT, "present")):
                cap, credit = words(app.capture(field, name))
                check(f"{video} pixels: {name} 'Caption' is the Serif reference's", cap == ref_serif[0])
                check(f"{video} pixels: {name} 'credit' is the Sans reference's", credit == ref_sans[1])
            check(f"{video} pixels: Serif and Sans differ", ref_serif[1] != ref_sans[1] and ref_serif[0] != ref_sans[0])
            missing = words(app.capture(MISSING, "missing"))
            ui = words(app.capture(UI, "ui"))
            check(f"{video} pixels: a missing family paints in the UI font", missing == ui)
            check(f"{video} pixels: the UI font is neither family", ui[1] != ref_sans[1] and ui[1] != ref_serif[1])

            serif_x = app.stops(REF_SERIF)
            sans_x = app.stops(REF_SANS)
            cap_x = app.stops(CAPTION)
            steps = lambda xs: [round(b - a, 2) for a, b in zip(xs, xs[1:])]
            check(f"{video} caret: 'Caption ' steps are Serif's", steps(cap_x)[:SPLIT] == steps(serif_x)[:SPLIT],
                  (steps(cap_x)[:SPLIT], steps(serif_x)[:SPLIT]))
            check(f"{video} caret: 'credit' steps are Sans's", steps(cap_x)[SPLIT:] == steps(sans_x)[SPLIT:],
                  (steps(cap_x)[SPLIT:], steps(sans_x)[SPLIT:]))
            check(f"{video} caret: the two fields' steps differ", steps(serif_x) != steps(sans_x))

            widths = lambda cs: [round(x1 - x0, 2) for x0, x1 in cs]

            def preedit(field, where):
                app.focus(field)
                app.control(f"key {where}")
                at = 0 if where == "home" else len(TEXT)
                app.state(field, lambda s: s["caret"] == at)
                app.control("preedit WWW")
                cs = app.state(field, lambda s: s["composing"] and len(s["clusters"]) == 3)["clusters"]
                app.control("preedit ")
                app.state(field, lambda s: not s["composing"])
                return widths(cs)

            end_cap, end_sans = preedit(CAPTION, "end"), preedit(REF_SANS, "end")
            start_cap, start_serif = preedit(CAPTION, "home"), preedit(REF_SERIF, "home")
            check(f"{video} preedit: at the end it is measured in Sans", len(end_cap) == 3 and end_cap == end_sans, (end_cap, end_sans))
            check(f"{video} preedit: at the start it is measured in Serif", len(start_cap) == 3 and start_cap == start_serif, (start_cap, start_serif))
            check(f"{video} preedit: Serif and Sans W differ", end_sans != start_serif)

            def click_at(field, xs, offset):
                st = app.focus(field)
                app.control(f"click {xs[offset] + 0.4} {st['y'] + 12}")
                return app.state(field, lambda s: s["caret"] != st["caret"])["caret"]

            got = click_at(CAPTION, cap_x, 10)
            check(f"{video} hit: a click on a stop inside 'credit' lands on it", got == 10, got)
            app.control("text X")
            app.state(CAPTION, lambda s: s["text"] == "Caption crXedit")
            app.control("measure 10 x")
            check(f"{video} edit: the commit reaches the app", any("text=Caption crXedit" in c for c in app.commits), app.commits)
            click_at(REF_SANS, sans_x, 10)
            app.control("text X")
            app.state(REF_SANS, lambda s: s["text"] == "Caption crXedit")
            # Click the read-only label, so no caret is drawn in either field.
            ub = app.elements[UI]["bounds"]
            app.control(f"click {ub['x'] + 4} {ub['y'] + 4}")
            app.state(REF_SANS, lambda s: not s["focused"])
            cap = words(app.capture(CAPTION, "caption_x"))
            sans = words(app.capture(REF_SANS, "sans_x"))
            check(f"{video} edit: typed text joins the Sans run", cap[1] == sans[1])
            check(f"{video} edit: 'Caption' stays Serif", cap[0] == ref_serif[0])
        finally:
            code = app.close()
        check(f"{video} exit: the app exits 0", code == 0, code)


def main():
    if "--no-build" not in sys.argv:
        for target, out in (("examples/font-families", APP), ("examples/dagda-client", CLIENT)):
            subprocess.run([str(ODIN), "build", target, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)
    videos = [os.environ["SDL_VIDEODRIVER"]] if os.environ.get("SDL_VIDEODRIVER") else ["dummy", "offscreen"]
    for video in videos:
        run(video)
    if failures:
        print(f"{len(failures)} failed")
        sys.exit(1)
    print("all passed")


if __name__ == "__main__":
    main()
