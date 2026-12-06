#!/usr/bin/env python3
"""Soft-wrap acceptance for issue #183 (examples/shaped-text), automated.

The fixture's second field is narrow and listed in App.wrap_text_targets. Its
one paragraph, "Hi there مرحبا office السلام é café ok", is wider than
the field. This test drives the real window through --control-stdin and reads
DAGDA_EDIT_TRACE (caret byte, caret x/y, visual line and its byte range).

  layout   the paragraph is painted as two or more visual lines, stacked and
           inside the field: the screenshot has one band of ink per line,
           and no line's caret stops leave the field.
  breaks   every line after the first starts at a UAX #14 opportunity (after
           a space) on a grapheme boundary, so the lam-alef ligature in
           السلام and e + U+0301 each sit whole on one line.
  bidi     on the line that starts with السلام, the Arabic word is placed
           right-to-left at the left of the line and the Latin after it to
           its right: the line keeps the paragraph's left-to-right direction
           instead of taking its first strong character as its own.
  hit      clicks over every visual line land on that line, only on cluster
           boundaries (never inside e + U+0301), near the click; a click
           right of a wrapped line stays on that line.
  move     Down and Up cross the wrap with the caret kept near its x.
  arrows   Left and Right move visually on the painted visual lines: from the
           paragraph's first caret stop, Right steps to the adjacent painted
           stop on the same line (never skipping one a click finds, never
           leftwards, so inside مرحبا and السلام it moves right on screen),
           crosses each wrap from the right edge to the next line's left
           edge, reaches every stop and the paragraph's end, and stops
           there; Left retraces the same stops exactly in reverse.
  compose  preedit and committed text on a wrapped line stay inside the
           field, on the caret's visual line; the edit re-wraps.
  default  the plain single-line field still scrolls horizontally on one line.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/shaped-text/tests/e2e_shaped_wrap.py
"""

import os
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from e2e_shaped_text import ODIN, ROOT, Fixture, boundaries  # noqa: E402

WRAP_TEXT = "Hi there مرحبا office السلام é café ok"
ARABIC_WORD = "السلام"
CHECKS = ("layout", "breaks", "bidi", "hit", "move", "arrows", "compose", "default")


def parse(line):
    kv = dict(t.split("=", 1) for t in line.split()[1:])
    out = {
        "field": int(kv["field"]),
        "caret": int(kv["caret"]),
        "caret_x": float(kv["caret_x"]),
        "caret_y": float(kv["caret_y"]),
        "line": int(kv["line"]),
        "range": tuple(int(v) for v in kv["line_range"].split(":")),
        "composing": kv["composing"] == "true",
        "text": "" if kv["text_hex"] == "-" else bytes.fromhex(kv["text_hex"]).decode(),
        "clusters": [] if kv["preedit_clusters"] == "-" else [
            tuple(float(v) for v in c.split(":")) for c in kv["preedit_clusters"].split(",")],
    }
    return out


def state(f):
    return parse([l for l in f.lines if l.startswith("EDIT ")][-1])


def read_png_rgb(path):
    data = Path(path).read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    pos, idat = 8, bytearray()
    while pos < len(data):
        length, ctype = struct.unpack(">I4s", data[pos:pos + 8])
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, depth, ctype_ = struct.unpack(">IIBB", chunk[:10])
            assert depth == 8 and ctype_ in (2, 6), (depth, ctype_)
            bpp = 4 if ctype_ == 6 else 3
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
    return w, h, bpp, rows


def ink_bands(png, rect, scale):
    """Row bands inside rect (logical points) holding text-coloured pixels."""
    w, h, bpp, rows = png
    x0, y0, rw, rh = (int(v * scale) for v in rect)
    bg = tuple(rows[y0 + 4][(x0 + 4) * bpp:(x0 + 4) * bpp + 3])
    inked = []
    for y in range(y0 + 2, min(y0 + rh - 2, h)):
        row = rows[y]
        hits = sum(1 for x in range(x0 + 2, min(x0 + rw - 2, w))
                   if sum(abs(row[x * bpp + k] - bg[k]) for k in range(3)) > 150)
        inked.append(hits >= 2)
    bands, start = [], None
    for i, on in enumerate(inked + [False]):
        if on and start is None:
            start = i
        elif not on and start is not None:
            if i - start >= 3:
                bands.append((y0 + 2 + start, y0 + 2 + i))
            start = None
    return bands


def run(binary, env, tmp):
    f = Fixture(binary, env)
    passed = []
    try:
        ready = f.wait(lambda l: l.startswith("READY"))
        kv = dict(t.split("=", 1) for t in ready.split()[1:])
        assert bytes.fromhex(kv["wrap_hex"]).decode() == WRAP_TEXT, kv
        fx, fy, fw, fh = (int(v) for v in kv["wrap_rect"].split(","))
        text_b = WRAP_TEXT.encode()
        legal = set(boundaries(WRAP_TEXT))

        # Map the visual lines by clicking down the field's left edge.
        lines = {}
        for y in range(fy + 6, fy + fh - 4, 4):
            f.send(f"click {fx + 2} {y}")
            s = state(f)
            assert s["field"] == int(kv["wrap_field"]) and s["text"] == WRAP_TEXT, s
            lines.setdefault(s["line"], (s["range"], s["caret_y"]))
        ranges = [lines[k][0] for k in sorted(lines)]
        tops = [lines[k][1] for k in sorted(lines)]
        assert len(ranges) >= 2, ("the paragraph wraps", ranges)
        assert ranges[0][0] == 0 and ranges[-1][1] == len(text_b), ranges
        for (a0, a1), (b0, b1) in zip(ranges, ranges[1:]):
            assert a1 == b0, ("lines tile the paragraph", ranges)
        assert all(b > a for a, b in zip(tops, tops[1:])), ("lines stack downwards", tops)

        shot = Path(tmp) / "wrap.png"
        f.send(f"screenshot {shot}")
        png = read_png_rgb(shot)
        scale = png[0] / 960
        bands = ink_bands(png, (fx, fy, fw, fh), scale)
        assert len(bands) == len(ranges), ("one band of ink per visual line", bands, ranges)
        passed.append("layout")

        for start, _ in ranges[1:]:
            assert start in legal and text_b[start - 1:start] == b" ", ("break after a space", start, ranges)
        word = WRAP_TEXT.index(ARABIC_WORD)
        wa, wz = len(WRAP_TEXT[:word].encode()), len(WRAP_TEXT[:word + len(ARABIC_WORD)].encode())
        e = len(WRAP_TEXT[:WRAP_TEXT.index("é")].encode())
        for lo, hi in ranges:
            for a, z in ((wa, wz), (e, e + 3)):
                assert z <= lo or a >= hi or (lo <= a and z <= hi), ("cluster split by a wrap", (a, z), ranges)
        passed.append("breaks")

        # The line that starts with the Arabic word.
        k = next(i for i, (lo, hi) in enumerate(ranges) if lo == wa)
        lo, hi = ranges[k]
        assert hi > wz + 1, ("the Arabic word shares its line with Latin text", ranges)
        y = tops[k] + 10
        stops = {}
        for x in range(fx + 1, fx + fw, 3):
            f.send(f"click {x} {y}")
            s = state(f)
            assert s["line"] == k, ("click stays on its line", x, s)
            stops.setdefault(s["caret"], s["caret_x"])
        arabic = sorted(o for o in stops if wa < o < wz)
        latin = [o for o in stops if o > wz + 1]
        assert len(arabic) >= 3 and latin, (stops, wa, wz)
        assert max(stops[o] for o in arabic) < min(stops[o] for o in latin), ("Arabic left of the Latin", stops)
        xs = [stops[o] for o in arabic]
        assert all(b < a for a, b in zip(xs, xs[1:])), ("Arabic runs right-to-left", arabic, xs)
        passed.append("bidi")

        bad = len(WRAP_TEXT[:WRAP_TEXT.index("́")].encode())
        for ln, ((lo, hi), top) in enumerate(zip(ranges, tops)):
            for x in range(fx + 4, fx + fw - 4, 7):
                f.send(f"click {x} {int(top) + 10}")
                s = state(f)
                assert s["line"] == ln and lo <= s["caret"] <= hi, ("hit on its own line", x, ln, s, ranges)
                assert s["caret"] in legal and s["caret"] != bad, (x, s)
                assert fx <= s["caret_x"] <= fx + fw, ("caret inside the field", s)
        f.send(f"click {fx + fw - 3} {int(tops[0]) + 10}")
        s = state(f)
        assert s["line"] == 0 and s["caret"] < ranges[0][1], ("click right of a wrapped line", s, ranges)
        passed.append("hit")

        f.send(f"click {fx + fw // 2} {int(tops[0]) + 10}")
        s0 = state(f)
        f.send("key down")
        s1 = state(f)
        assert s1["line"] == 1 and s1["caret_y"] > s0["caret_y"], (s0, s1)
        assert abs(s1["caret_x"] - s0["caret_x"]) <= 30, ("Down keeps x", s0, s1)
        f.send("key up")
        s2 = state(f)
        assert s2["line"] == 0 and s2["caret"] == s0["caret"], (s0, s2)
        passed.append("move")

        # Painted caret stops per visual line, found by clicking across it.
        painted = []
        for ln, top in enumerate(tops):
            st = {}
            for x in range(fx + 1, fx + fw, 2):
                f.send(f"click {x} {int(top) + 10}")
                s = state(f)
                if s["line"] == ln:
                    st.setdefault(s["caret"], s["caret_x"])
            painted.append(st)

        def sweep(key, start):
            seq = [start]
            for _ in range(sum(len(p) for p in painted) + 4):
                f.send(f"key {key}")
                s = state(f)
                if (s["line"], s["caret"]) == seq[-1][:2]:
                    return seq
                seq.append((s["line"], s["caret"], s["caret_x"]))
            raise AssertionError((f"{key} sweep did not stop", seq))

        first = min(painted[0].items(), key=lambda kv: kv[1])
        f.send(f"click {int(first[1])} {int(tops[0]) + 10}")
        s = state(f)
        assert (s["line"], s["caret"]) == (0, 0), ("start at the paragraph's first stop", s)
        right = sweep("right", (0, 0, s["caret_x"]))
        for (l0, c0, x0), (l1, c1, x1) in zip(right, right[1:]):
            xs = painted[l0].values()
            if l1 == l0:
                assert x1 >= x0 - 0.5, ("Right never moves left", (l0, c0, x0), (l1, c1, x1))
                skipped = [x for x in xs if x0 + 0.5 < x < x1 - 0.5]
                assert not skipped, ("Right skips no painted stop", (l0, c0, x0), (l1, c1, x1), skipped)
            else:
                assert l1 == l0 + 1, ("Right crosses to the next line", (l0, c0), (l1, c1))
                assert x0 >= max(xs) - 0.5, ("from the line's right edge", (l0, c0, x0), max(xs))
                assert x1 <= min(painted[l1].values()) + 0.5, ("to the next line's left edge", (l1, c1, x1))
        reached = {(l, c) for l, c, _ in right}
        missing = [(ln, c) for ln, st in enumerate(painted) for c in st if (ln, c) not in reached]
        assert not missing, ("Right reaches every painted stop", missing)
        assert right[-1][:2] == (len(ranges) - 1, len(text_b)), ("Right ends at the paragraph's end", right[-1])
        left = sweep("left", right[-1])
        assert [v[:2] for v in left] == [v[:2] for v in reversed(right)], ("Left retraces Right", left, right)
        passed.append("arrows")

        f.send(f"click {fx + 2} {int(tops[-1]) + 10}")
        s = state(f)
        at = s["caret"]
        last = s["line"]
        assert last == len(ranges) - 1, s
        f.send("preedit にほ")
        s = state(f)
        assert s["composing"] and s["line"] >= last and len(s["clusters"]) == 2, s
        assert all(fx <= a < b <= fx + fw for a, b in s["clusters"]), ("preedit inside the field", s)
        start = len(f.lines)
        f.send("text にほ")
        commit = f.wait(lambda l: l.startswith("COMMIT field="), start)
        new = text_b[:at] + "にほ".encode() + text_b[at:]
        assert commit.split("text_hex=", 1)[1] == new.hex(), commit
        s = state(f)
        assert not s["composing"] and s["caret"] == at + len("にほ".encode()), s
        assert fx <= s["caret_x"] <= fx + fw and s["line"] >= last, s
        passed.append("compose")

        ready_click = [int(v) for v in kv["click"].split(",")]
        f.send(f"click {ready_click[0]} {ready_click[1]}")
        s0 = state(f)
        assert s0["field"] == int(kv["field"]) and s0["line"] == 0, s0
        f.send("text " + "x" * 60)
        s = state(f)
        assert s["line"] == 0 and s["caret_y"] == s0["caret_y"], ("plain field stays one line", s0, s)
        assert s["caret_x"] <= 900 + 1, ("plain field scrolls instead of growing", s)
        passed.append("default")
    finally:
        f.close()
    return passed


def main():
    env = dict(os.environ)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / "shaped-text"
        subprocess.run([ODIN, "build", "examples/shaped-text", f"-collection:dagda={ROOT}", f"-out:{binary}"],
                       cwd=ROOT, check=True)
        passed = run(binary, env, tmp)
    print(f"{env.get('SDL_VIDEODRIVER', 'default')}: {len(passed)}/{len(CHECKS)} passed: {' '.join(passed)}")
    return 0 if len(passed) == len(CHECKS) else 1


if __name__ == "__main__":
    sys.exit(main())
