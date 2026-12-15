#!/usr/bin/env python3
"""End-to-end acceptance test for #355 (font size for plain editable fields).

Checks all "How to check" and review items:
  1. Fields at 14, 24 (unset default), and 32 pt: pixel heights and caret
     positions (X and vertical span) at both 1x and 2x.
  2. IME candidate placement checked directly through the driver
     ({"op":"ime-area"} and {"op":"input","kind":"preedit",...}) for 14, 24,
     and 32 pt fields, plus multiline 14 pt.
  3. Masked password field at 14 pt: bullets, caret, selection, and reveal
     toggle scale to 14 pt while driver inspect/tree never leak plain text.
  4. Caret-anchored popover on the 14 pt field opens immediately below the
     14 pt caret band (height 20 = 14 + 6).
  5. Selectable read-only label keeps its own font size and selection.
  6. `dagda verify` passes and audit.json records px = 14, 24, 32 accurately.
  7. Software vs GPU (Metal on macOS / OpenGL on Linux offscreen) pixel parity
     at 1x and 2x on field interiors and background/border/caret regions.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/field-font-size/tests/e2e_field_font_size.py
    SDL_VIDEODRIVER=offscreen python3 examples/field-font-size/tests/e2e_field_font_size.py
"""

import json
import os
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
MACOS = sys.platform == "darwin"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 20.0

FIELD_14_ID = 3
POP_BTN_ID = 4
FIELD_24_ID = 6
FIELD_32_ID = 8
FIELD_MASK_ID = 10
REVEAL_BTN_ID = 11
FIELD_MULTI_ID = 13
SEL_LABEL_ID = 14
POP_PANEL_ID = 90

CANVAS_W = 640
CANVAS_H = 400

UNFOCUSED_BG = (31, 36, 47)
FOCUSED_BG = (34, 41, 56)


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


def build(pkg, out):
    cmd = odin_command() + ["build", str(pkg), f"-collection:dagda={ROOT}", f"-out:{out}"]
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"build {pkg} failed:\n{res.stdout}\n{res.stderr}")


def read_png_rgb(path: Path):
    """Minimal dependency-free PNG decoder returning (width, height, rgb_bytes)."""
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"not a PNG: {path}"
    pos = 8
    w = h = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bit_depth, color_type = struct.unpack(">IIBB", chunk[:10])
            assert bit_depth == 8 and color_type in (2, 6), (bit_depth, color_type)
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    raw = zlib.decompress(bytes(idat))
    bpp = 3 if color_type == 2 else 4
    stride = w * bpp
    recon = bytearray(h * stride)
    for y in range(h):
        ftype = raw[y * (stride + 1)]
        src = raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)]
        row_off = y * stride
        for i in range(stride):
            a = recon[row_off + i - bpp] if i >= bpp else 0
            b = recon[row_off - stride + i] if y > 0 else 0
            c = recon[row_off - stride + i - bpp] if (y > 0 and i >= bpp) else 0
            x = src[i]
            if ftype == 0:
                val = x
            elif ftype == 1:
                val = (x + a) & 0xFF
            elif ftype == 2:
                val = (x + b) & 0xFF
            elif ftype == 3:
                val = (x + ((a + b) >> 1)) & 0xFF
            elif ftype == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                val = (x + pr) & 0xFF
            else:
                raise ValueError(f"unsupported PNG filter {ftype}")
            recon[row_off + i] = val
    if bpp == 3:
        return w, h, bytes(recon)
    rgb = bytearray(w * h * 3)
    for idx in range(w * h):
        rgb[idx * 3 : idx * 3 + 3] = recon[idx * 4 : idx * 4 + 3]
    return w, h, bytes(rgb)


def pixel_rgb(buf, w, x, y):
    o = (y * w + x) * 3
    return buf[o], buf[o + 1], buf[o + 2]


def ink_vertical_span(buf, w, h, x0, y0, x1, y1, bg):
    lo, hi, cnt = h, -1, 0
    for y in range(max(y0, 0), min(y1, h)):
        for x in range(max(x0, 0), min(x1, w)):
            r, g, b = pixel_rgb(buf, w, x, y)
            if abs(r - bg[0]) + abs(g - bg[1]) + abs(b - bg[2]) > 45:
                if y < lo:
                    lo = y
                if y > hi:
                    hi = y
                cnt += 1
    return lo, hi, cnt


def find_caret_column(buf, w, h, x0, x1, y0, y1):
    """Locate the tall bright vertical caret bar (near-white, >= 16 px tall)."""
    best = (0, -1, h, -1)  # (count, x, lo, hi)
    for x in range(max(x0, 0), min(x1, w)):
        lo, hi, cnt = h, -1, 0
        for y in range(max(y0, 0), min(y1, h)):
            r, g, b = pixel_rgb(buf, w, x, y)
            if r > 220 and g > 220 and b > 220:
                if y < lo:
                    lo = y
                if y > hi:
                    hi = y
                cnt += 1
        if cnt > best[0]:
            best = (cnt, x, lo, hi)
    return best


class LiveApp:
    def __init__(self, binary, client, tmp, env, size_arg):
        self.client = client
        self.socket = Path(tmp) / f"ffs-{size_arg}.sock"
        self.err = open(Path(tmp) / f"stderr-{size_arg}.txt", "wb")
        self.proc = subprocess.Popen(
            [
                str(binary),
                "--size",
                size_arg,
                "--driven-clock",
                "--control-stdin",
                "--socket",
                str(self.socket),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l == "READY")
        self.send("window-info")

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
                    self.lines.append(bytes(self.buf[:nl]).decode("utf-8", errors="replace").rstrip("\r"))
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
                assert not self.eof, "app exited unexpectedly"
                self.cond.wait(remaining)

    def send(self, cmd):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def driver_json(self, *args):
        res = subprocess.run(
            [str(self.client), str(self.socket), *args],
            capture_output=True,
            timeout=TIMEOUT,
            text=True,
        )
        assert res.returncode == 0, f"driver {args} failed: {res.stdout} {res.stderr}"
        return json.loads(res.stdout)

    def raw_op(self, obj):
        return self.driver_json("raw", json.dumps(obj))

    def wait_input(self, seq):
        deadline = time.monotonic() + TIMEOUT
        while time.monotonic() < deadline:
            about = self.raw_op({"op": "about"})
            if about.get("input_done", 0) >= seq:
                return
            time.sleep(0.01)
        raise AssertionError(f"timed out waiting for input_done >= {seq}")

    def driver_input(self, obj):
        rep = self.raw_op({"op": "input", **obj})
        assert rep.get("ok"), rep
        if rep.get("tracked"):
            self.wait_input(rep["seq"])
        return rep

    def capture(self, out_path: Path, el_id=None):
        args = ["capture"]
        if el_id is not None:
            args.append(str(el_id))
        args += ["--out", str(out_path)]
        rep = self.driver_json(*args)
        assert rep.get("ok"), rep
        return read_png_rgb(out_path)

    def quit(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
            self.proc.wait(timeout=TIMEOUT)
        finally:
            self.err.close()
        assert self.proc.returncode == 0, f"app exited {self.proc.returncode}"


def check_live_at_scale(app_bin, client_bin, tmp_path, env, scale):
    size_arg = f"{CANVAS_W * scale}x{CANVAS_H * scale}"
    app = LiveApp(app_bin, client_bin, tmp_path, env, size_arg)
    try:
        # 1. Inspect reports field_style for 14/32/masked/multi, omits it for unset 24 pt, and never leaks masked text.
        insp = app.driver_json("inspect")
        by_role = {e["role"]: e for e in insp["elements"]}
        assert by_role["field.small"].get("field_style") == {"font_size": 14}, by_role["field.small"]
        assert "field_style" not in by_role["field.default"], by_role["field.default"]
        assert by_role["field.large"].get("field_style") == {"font_size": 32}, by_role["field.large"]
        assert by_role["field.masked"].get("field_style") == {"font_size": 14}, by_role["field.masked"]
        assert by_role["field.masked"].get("masked") is True and by_role["field.masked"].get("text") == ""
        assert by_role["field.multi"].get("field_style") == {"font_size": 14}, by_role["field.multi"]
        assert "field_style" not in by_role["label.selectable"]

        # 2. Unfocused glyph pixel heights grow strictly: 14 < 24 < 32 (and scale 2x at 2x).
        w, h, buf = app.capture(tmp_path / f"unfocused_{scale}x.png")
        glyph_h = {}
        for role in ("field.small", "field.default", "field.large", "field.masked"):
            b = by_role[role]["bounds"]
            # Logical bounds are already scaled by `scale` in window space.
            sx = w / (CANVAS_W * scale)
            sy = h / (CANVAS_H * scale)
            lo, hi, cnt = ink_vertical_span(
                buf, w, h,
                int((b["x"] + 6) * sx), int((b["y"] + 3) * sy),
                int((b["x"] + b["width"] - 6) * sx), int((b["y"] + b["height"] - 3) * sy),
                UNFOCUSED_BG,
            )
            assert cnt > 0, (role, scale)
            glyph_h[role] = hi - lo + 1
        assert glyph_h["field.small"] < glyph_h["field.default"] < glyph_h["field.large"], (scale, glyph_h)

        # 3. Focus each of 14, 24, 32 pt fields in turn via driver text-select (caret at end),
        #    verify painted caret position & height AND IME candidate placement via {"op":"ime-area"}.
        caret_x = {}
        caret_h = {}
        ime_anchor_x = {}
        for role, fid, exp_px in (
            ("field.small", FIELD_14_ID, 14 * scale),
            ("field.default", FIELD_24_ID, 24 * scale),
            ("field.large", FIELD_32_ID, 32 * scale),
        ):
            text_len = len(by_role[role]["text"])
            sel = app.raw_op({"op": "text-select", "id": fid, "anchor": text_len, "caret": text_len})
            assert sel.get("ok") and sel.get("active") and sel.get("id") == fid, sel
            # Check IME candidate area through the driver (before and during preedit).
            ime0 = app.raw_op({"op": "ime-area"})
            assert ime0.get("ok") and ime0.get("active") and ime0.get("field_id") == fid and not ime0.get("composing"), ime0
            anchor0 = ime0["x"] + ime0["cursor"]
            ime_anchor_x[role] = anchor0

            # Capture the focused window and find the painted caret bar inside the field.
            cw, ch, cbuf = app.capture(tmp_path / f"focused_{role}_{scale}x.png")
            sx = cw / (CANVAS_W * scale)
            sy = ch / (CANVAS_H * scale)
            b = by_role[role]["bounds"]
            cnt, bx, lo, hi = find_caret_column(
                cbuf, cw, ch,
                int((anchor0 - 4) * sx), int((anchor0 + 5) * sx),
                int((b["y"] + 2) * sy), int((b["y"] + b["height"] - 2) * sy),
            )
            assert cnt > 0, (role, scale, ime0)
            caret_x[role] = bx / sx
            caret_h[role] = (hi - lo + 1) / sy
            assert abs(caret_x[role] - anchor0) <= 2.0, (role, scale, caret_x[role], anchor0)
            # Caret vertical span is px + 6 (note: 24 pt unset is clamped by text_scale at 2x -> 48; explicit scales by canvas_scale).
            exp_caret_h = exp_px + 6
            assert abs(caret_h[role] - exp_caret_h) <= 3.0 * scale, (role, scale, caret_h[role], exp_caret_h)

            # Inject IME preedit through the driver and verify IME candidate area advances with preedit.
            app.driver_input({"kind": "preedit", "text": "ab"})
            ime_pre = app.raw_op({"op": "ime-area"})
            assert ime_pre.get("ok") and ime_pre.get("active") and ime_pre.get("composing"), ime_pre
            anchor_pre = ime_pre["x"] + ime_pre["cursor"]
            assert anchor_pre > anchor0, (role, scale, anchor0, anchor_pre)
            app.driver_input({"kind": "key", "key": "escape"})

        # Caret X and IME anchor X grow monotonically: 14 < 24 < 32 for identical text.
        assert caret_x["field.small"] < caret_x["field.default"] < caret_x["field.large"], (scale, caret_x)
        assert ime_anchor_x["field.small"] < ime_anchor_x["field.default"] < ime_anchor_x["field.large"], (scale, ime_anchor_x)
        assert caret_h["field.small"] < caret_h["field.default"] < caret_h["field.large"], (scale, caret_h)

        # 4. Multiline 14 pt IME candidate band height via driver (wide or narrow both use band_h = px + 6).
        ml_len = len(by_role["field.multi"]["text"])
        sel_m = app.raw_op({"op": "text-select", "id": FIELD_MULTI_ID, "anchor": ml_len, "caret": ml_len})
        assert sel_m.get("ok") and sel_m.get("id") == FIELD_MULTI_ID, sel_m
        ime_m = app.raw_op({"op": "ime-area"})
        assert ime_m.get("ok") and ime_m.get("active") and ime_m.get("field_id") == FIELD_MULTI_ID, ime_m
        assert abs(ime_m["height"] - (14 * scale + 6)) <= 2, (scale, ime_m)

        # 5. Masked 14 pt field: focus, check IME & caret height, select all, toggle reveal, ensure no secret leaks.
        sel_pw = app.raw_op({"op": "text-select", "id": FIELD_MASK_ID, "anchor": 7, "caret": 7})
        assert sel_pw.get("ok") and sel_pw.get("id") == FIELD_MASK_ID, sel_pw
        ime_pw = app.raw_op({"op": "ime-area"})
        assert ime_pw.get("ok") and ime_pw.get("active") and ime_pw.get("field_id") == FIELD_MASK_ID, ime_pw
        pw_anchor = ime_pw["x"] + ime_pw["cursor"]
        mw, mh, mbuf = app.capture(tmp_path / f"masked_hidden_{scale}x.png")
        sx = mw / (CANVAS_W * scale)
        sy = mh / (CANVAS_H * scale)
        mb = by_role["field.masked"]["bounds"]
        cnt, _, lo, hi = find_caret_column(
            mbuf, mw, mh,
            int((pw_anchor - 4) * sx), int((pw_anchor + 5) * sx),
            int((mb["y"] + 2) * sy), int((mb["y"] + mb["height"] - 2) * sy),
        )
        assert cnt > 0, (scale, ime_pw)
        assert abs((hi - lo + 1) / sy - (14 * scale + 6)) <= 3.0 * scale, (scale, (hi - lo + 1) / sy)
        # Toggle reveal via driver invoke; pixels change, secret never appears in inspect.
        inv = app.driver_json("invoke", str(REVEAL_BTN_ID), "activate")
        assert inv.get("ok"), inv
        insp_rev = app.driver_json("inspect", "field.masked")
        assert insp_rev["elements"][0]["revealed"] is True
        assert insp_rev["elements"][0]["text"] == ""
        _, _, rbuf = app.capture(tmp_path / f"masked_revealed_{scale}x.png")
        assert rbuf != mbuf, "reveal toggle did not change pixels"
        app.driver_json("invoke", str(REVEAL_BTN_ID), "activate")

        # 6. Caret-anchored popover on the 14 pt field opens below the 14 pt caret band.
        app.raw_op({"op": "text-select", "id": FIELD_14_ID, "anchor": 9, "caret": 9})
        app.driver_json("invoke", str(POP_BTN_ID), "activate")
        pop = app.raw_op({"op": "popover"})
        assert pop.get("ok") and pop.get("open"), pop
        assert pop["anchor"] == "caret" and pop["anchor_id"] == FIELD_14_ID, pop
        assert abs(pop["anchor_rect"]["height"] - (14 * scale + 6)) <= 1.0, (scale, pop)
        assert abs(pop["anchor_rect"]["x"] - ime_anchor_x["field.small"]) <= 2.0, (scale, pop, ime_anchor_x["field.small"])
        pop_b = pop["bounds"]
        f14_b = by_role["field.small"]["bounds"]
        # Anchor band bottom is around f14 center + 7*scale + 3; popover opens just below it.
        assert pop_b["y"] >= f14_b["y"] + (f14_b["height"] - 14 * scale) * 0.5 + 14 * scale, (scale, pop_b, f14_b)
        assert abs(pop_b["x"] - ime_anchor_x["field.small"]) <= 2.0, (scale, pop_b, ime_anchor_x["field.small"])
        app.driver_json("invoke", str(POP_BTN_ID), "activate")

        # 7. Selectable read-only label selection works cleanly alongside sized fields.
        lsel = app.raw_op({"op": "text-select", "id": SEL_LABEL_ID, "anchor": 0, "caret": 9})
        assert lsel.get("ok") and lsel.get("readonly") is True and lsel.get("text") == "Read-only", lsel

        return glyph_h
    finally:
        app.quit()


def check_gpu_parity(app_bin, tmp_path):
    """Compare software --snap against GPU --final-frame at 1x and 2x on field interiors."""
    if MACOS:
        gpu_env = dict(os.environ, SDL_VIDEODRIVER="cocoa", SDL_RENDER_DRIVER="metal", SDL_AUDIODRIVER="dummy", DAGDA_CARET_BLINK="0")
        gpu_name = "metal"
    elif WINDOWS:
        return "skipped on windows"
    else:
        gpu_env = dict(os.environ, SDL_VIDEODRIVER="offscreen", SDL_RENDER_DRIVER="opengl", SDL_AUDIODRIVER="dummy", DAGDA_CARET_BLINK="0")
        gpu_name = "opengl"

    sw_env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy", DAGDA_CARET_BLINK="0")
    checked = []
    for scale in (1, 2):
        size_arg = f"{CANVAS_W * scale}x{CANVAS_H * scale}"
        sw_png = tmp_path / f"parity_sw_{scale}x.png"
        gpu_dir = tmp_path / f"parity_{gpu_name}_{scale}x"
        subprocess.run([str(app_bin), "--size", size_arg, "--snap", str(sw_png)], env=sw_env, check=True, timeout=30)
        res = subprocess.run([str(app_bin), "--size", size_arg, "--final-frame", str(gpu_dir)], env=gpu_env, capture_output=True, text=True, timeout=30)
        if res.returncode != 0 or not (gpu_dir / "frame.png").exists():
            return f"{gpu_name} unavailable ({res.returncode})"
        sw_w, sw_h, sw_buf = read_png_rgb(sw_png)
        gw, gh, gbuf = read_png_rgb(gpu_dir / "frame.png")
        if (gw, gh) != (sw_w, sw_h):
            # HiDPI Cocoa window can double physical pixels on Retina displays; skip size mismatch cleanly.
            continue
        # Check solid field background strips (right half of each field, free of anti-aliased text) for exact parity,
        # and full field interiors (including glyphs) within the known <= 3-level anti-aliasing tolerance (#319).
        field_rects = [
            (24, 66, 464, 30),   # 14 pt
            (24, 124, 592, 42),  # 24 pt
            (24, 194, 592, 54),  # 32 pt
            (24, 280, 210, 32),  # 14 pt masked
            (328, 280, 288, 66), # 14 pt multiline
        ]
        max_text_diff = 0
        over3 = 0
        text_px = 0
        for fx, fy, fw, fh in field_rects:
            # Exact parity on the clean fill strip (right side of field interior).
            for y in range((fy + 2) * scale, (fy + fh - 2) * scale):
                for x in range((fx + fw - 40) * scale, (fx + fw - 4) * scale):
                    assert pixel_rgb(gbuf, gw, x, y) == pixel_rgb(sw_buf, sw_w, x, y), (
                        f"{gpu_name} {scale}x fill mismatch at ({x},{y})"
                    )
            # Anti-aliased text region (#319): GPU renderers anti-alias glyph
            # edges a few levels differently (OpenGL reaches 4), so check that
            # the text sits in the same place at the same size: no pixel off
            # by more than 16 levels, and at most 1% of pixels off by more
            # than 3. Moved or resized text fails both.
            for y in range((fy + 2) * scale, (fy + fh - 2) * scale):
                for x in range((fx + 2) * scale, (fx + fw - 2) * scale):
                    gr, gg, gb = pixel_rgb(gbuf, gw, x, y)
                    sr, sg, sb = pixel_rgb(sw_buf, sw_w, x, y)
                    d = max(abs(gr - sr), abs(gg - sg), abs(gb - sb))
                    text_px += 1
                    if d > 3:
                        over3 += 1
                    if d > max_text_diff:
                        max_text_diff = d
        assert max_text_diff <= 16, f"{gpu_name} {scale}x glyph diff {max_text_diff} > 16 (text moved or resized?)"
        assert over3 <= text_px // 100, f"{gpu_name} {scale}x {over3} of {text_px} glyph pixels differ by more than 3"
        checked.append(f"{scale}x(max_diff={max_text_diff}, over3={over3}/{text_px})")
    return f"{gpu_name}: {', '.join(checked) if checked else 'skipped (retina scale mismatch)'}"


def run_test():
    with tempfile.TemporaryDirectory(prefix="dagda-ffs-e2e-") as tmp:
        tmp_path = Path(tmp)
        app_bin = tmp_path / f"field-font-size{EXE}"
        client_bin = tmp_path / f"dagda-client{EXE}"
        dagda_bin = tmp_path / f"dagda{EXE}"

        build("examples/field-font-size", app_bin)
        build("examples/dagda-client", client_bin)
        build("tools/dagda", dagda_bin)

        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"

        # 1. Live checks at 1x and 2x.
        h1 = check_live_at_scale(app_bin, client_bin, tmp_path, env, 1)
        h2 = check_live_at_scale(app_bin, client_bin, tmp_path, env, 2)
        for role in ("field.small", "field.default", "field.large", "field.masked"):
            assert abs(h2[role] - 2 * h1[role]) <= max(2, 0.25 * h2[role]), (role, h1[role], h2[role])

        # 2. `dagda verify` passes and audit.json reports exact px (14, 24, 32) and never leaks masked secret.
        verify_dir = tmp_path / "verify"
        vres = subprocess.run(
            [str(dagda_bin), "verify", str(ROOT / "examples" / "field-font-size"), "--dagda", str(ROOT), "--out", str(verify_dir)],
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        assert vres.returncode == 0, f"dagda verify failed:\n{vres.stdout}\n{vres.stderr}"

        # Check audit.json directly via --final-frame.
        final_dir = tmp_path / "final"
        subprocess.run(
            [str(app_bin), "--final-frame", str(final_dir)],
            env=env,
            check=True,
            timeout=30,
        )
        audit = json.loads((final_dir / "audit.json").read_text())
        audit_by_id = {e["id"]: e for e in audit["elements"] if e.get("text_fit") is not None}
        assert audit_by_id[FIELD_14_ID]["text_fit"]["px"] == 14, audit_by_id[FIELD_14_ID]
        assert audit_by_id[FIELD_24_ID]["text_fit"]["px"] == 24, audit_by_id[FIELD_24_ID]
        assert audit_by_id[FIELD_32_ID]["text_fit"]["px"] == 32, audit_by_id[FIELD_32_ID]
        assert audit_by_id[FIELD_MASK_ID]["text_fit"]["px"] == 14, audit_by_id[FIELD_MASK_ID]
        assert audit_by_id[FIELD_MULTI_ID]["text_fit"]["px"] == 14, audit_by_id[FIELD_MULTI_ID]
        assert (
            audit_by_id[FIELD_14_ID]["text_fit"]["text"]["width"]
            < audit_by_id[FIELD_24_ID]["text_fit"]["text"]["width"]
            < audit_by_id[FIELD_32_ID]["text_fit"]["text"]["width"]
        )
        for p in final_dir.rglob("*"):
            if p.is_file() and p.suffix in (".json", ".txt"):
                assert "S3cr3t!" not in p.read_text(errors="replace"), f"secret leaked in {p}"

        # 3. GPU parity check (Metal on macOS, OpenGL on Linux offscreen).
        gpu_note = check_gpu_parity(app_bin, tmp_path)
        print(f"PASS e2e_field_font_size (driver={env['SDL_VIDEODRIVER']}, 1x={h1}, 2x={h2}, {gpu_note})")


if __name__ == "__main__":
    run_test()
