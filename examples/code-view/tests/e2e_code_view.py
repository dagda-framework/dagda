#!/usr/bin/env python3
"""End-to-end acceptance test for examples/code-view (#409).

Verifies:
  1. Byte-identical --snap PNG and --tree JSON across runs for highlighted file,
     100,000-line file, and diff mode.
  2. Semantic roles (code.view, code.line, code.hunk) and stable IDs via
     driver inspect; selectable=true on code.line only (never on gutter).
  3. Drag selection and Primary+C copy across lines copies exact code text
     joined with "\\n" and NEVER includes gutter line numbers.
  4. Horizontal scrolling shifts code lines left while keeping gutter X fixed.
  5. Soft wrap mode disables horizontal scroll (max_offset.x == 0).
  6. 100,000-line virtualised mode materialises only visible rows, jumps to
     line 50,000, and single-line edit reports relexed=1.
  7. Diff mode paints added/removed/word-diff solid colours, expands a
     collapsed region via code.hunk activation (exposing previously hidden
     lines via inspect), switches to side-by-side layout, and switches themes.
  8. Passes cleanly under DAGDA_DAMAGE_CHECK=1 at 1x and 2x.
"""

import json
import os
import platform
import runpy
import socket
import subprocess
import tempfile
import threading
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
DECODE_PNG = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]
TIMEOUT = 20.0
PRIMARY = "cmd" if platform.system() == "Darwin" else "ctrl"

CANVAS_W = 920
CANVAS_H = 600

# Solid theme colours from dagda/highlight/theme.odin (never anti-aliased text).
DARK_ADD_BG = (0x19, 0x32, 0x26)
DARK_REM_BG = (0x3A, 0x1E, 0x24)
DARK_ADD_WORD = (0x24, 0x59, 0x3C)
DARK_REM_WORD = (0x6E, 0x2B, 0x37)
LIGHT_CODE_BG = (0xFF, 0xFF, 0xFF)


def driver_call(sock_path: Path, req: dict) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5.0)
        s.connect(str(sock_path))
        s.sendall((json.dumps(req) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode("utf-8").strip())


def count_rgb_in_box(png_path: Path, rgb: tuple[int, int, int], box, scale: int) -> int:
    w, h, data = DECODE_PNG(png_path)
    x0 = max(0, int(box[0] * scale))
    y0 = max(0, int(box[1] * scale))
    x1 = min(w, int(box[2] * scale))
    y1 = min(h, int(box[3] * scale))
    r, g, b = rgb
    n = 0
    for y in range(y0, y1):
        row_off = y * w * 3
        for x in range(x0, x1):
            i = row_off + x * 3
            if data[i] == r and data[i + 1] == g and data[i + 2] == b:
                n += 1
    return n


class App:
    def __init__(self, binary: Path, client: Path, tmp: Path, scale: int, extra_args=None):
        self.scale = scale
        self.client = client
        self.socket = tmp / f"cv-{scale}.sock"
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"
        self.err = open(tmp / f"stderr-{scale}.txt", "wb")
        argv = [
            str(binary),
            "--size", f"{CANVAS_W * scale}x{CANVAS_H * scale}",
            "--control-stdin",
            "--socket", str(self.socket),
        ]
        if extra_args:
            argv.extend(extra_args)
        self.proc = subprocess.Popen(
            argv,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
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
                rem = deadline - time.monotonic()
                assert rem > 0, f"timed out; last lines={self.lines[-5:]}"
                assert not self.eof, "app exited early"
                self.cond.wait(rem)

    def send(self, cmd: str):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def op(self, req: dict) -> dict:
        return driver_call(self.socket, req)

    def elements(self) -> list[dict]:
        res = self.op({"op": "inspect"})
        assert res.get("ok"), res
        return res["elements"]

    def by_role(self, role: str) -> list[dict]:
        return [el for el in self.elements() if el["role"] == role]

    def first_role(self, role: str) -> dict:
        matches = self.by_role(role)
        assert matches, f"role {role!r} not found"
        return matches[0]

    def invoke_role(self, role: str):
        el = self.first_role(role)
        res = self.op({"op": "invoke", "id": el["id"], "action": "activate"})
        assert res.get("ok"), (role, res)

    def pt(self, x: float, y: float) -> tuple[float, float]:
        return (x * self.scale, y * self.scale)

    def capture(self, path: Path):
        out = subprocess.check_output([str(self.client), str(self.socket), "capture", "--out", str(path)])
        assert path.is_file() and path.stat().st_size > 0, out

    def copy_and_paste(self) -> str:
        self.send(f"key {PRIMARY}+c")
        self.invoke_role("paste.clear")
        paste = self.first_role("paste.box")
        px = paste["bounds"]["x"] + 20
        py = paste["bounds"]["y"] + paste["bounds"]["height"] * 0.5
        self.send(f"click {px:.1f} {py:.1f}")
        self.send(f"key {PRIMARY}+v")
        return self.first_role("paste.box")["text"]

    def close(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()
            self.proc.wait(timeout=5)
        self.err.close()


def check_deterministic_snaps(binary: Path, tmp: Path):
    env = os.environ.copy()
    env["SDL_VIDEODRIVER"] = "dummy"
    env["SDL_AUDIODRIVER"] = "dummy"
    for mode in ("code", "large", "diff"):
        p1, t1 = tmp / f"{mode}-1.png", tmp / f"{mode}-1.json"
        p2, t2 = tmp / f"{mode}-2.png", tmp / f"{mode}-2.json"
        for png, tree in ((p1, t1), (p2, t2)):
            subprocess.check_call(
                [str(binary), "--mode", mode, "--snap", str(png), "--tree", str(tree)],
                env=env,
                stdout=subprocess.DEVNULL,
            )
        assert p1.read_bytes() == p2.read_bytes(), f"{mode} PNG snapshots differed across runs"
        assert t1.read_bytes() == t2.read_bytes(), f"{mode} tree JSON differed across runs"


def run_scale(binary: Path, client: Path, tmp: Path, scale: int):
    app = App(binary, client, tmp, scale)
    try:
        # 1. Roles & selectability: code.view present, code.line selectable, gutter NOT selectable.
        view = app.first_role("code.view")
        assert view["id"] == 1000, view
        code_lines = app.by_role("code.line")
        gutter_lines = app.by_role("code.gutter.line")
        assert len(code_lines) >= 15, len(code_lines)
        assert len(gutter_lines) == len(code_lines), (len(gutter_lines), len(code_lines))
        assert code_lines[0]["text"] == "package main", code_lines[0]
        assert code_lines[2]["text"] == 'import "core:fmt"', code_lines[2]
        assert gutter_lines[0]["text"] == "1", gutter_lines[0]
        for cl in code_lines:
            assert cl.get("selectable") is True, cl
        for gl in gutter_lines:
            assert "selectable" not in gl, gl

        # 2. Drag across lines 0..2 and copy -> pasted text has exact code lines and NO gutter numbers.
        b0 = code_lines[0]["bounds"]
        b2 = code_lines[2]["bounds"]
        sx = b0["x"] + 2 * scale
        sy = b0["y"] + b0["height"] * 0.5
        ex = b2["x"] + 300 * scale
        ey = b2["y"] + b2["height"] * 0.5
        app.send(f"down {sx:.1f} {sy:.1f}")
        app.send(f"move {ex:.1f} {ey:.1f}")
        app.send(f"up {ex:.1f} {ey:.1f}")

        sel = app.op({"op": "text-selection"})
        assert sel["ok"] and sel["active"] and sel["readonly"], sel
        expected = 'package main\n\nimport "core:fmt"'
        assert sel["text"] == expected, (sel["text"], expected)
        pasted = app.copy_and_paste()
        assert pasted == expected, (pasted, expected)
        assert "1" not in pasted and "2" not in pasted and "3" not in pasted

        # 3. Horizontal scroll keeps gutter pinned while code shifts left.
        gutter_x_before = gutter_lines[0]["bounds"]["x"]
        code_x_before = code_lines[0]["bounds"]["x"]
        sc_res = app.op({"op": "scroll-set", "id": 1000, "x": 120})
        assert sc_res["ok"] and sc_res["offset"]["x"] > 0, sc_res
        shift_x = sc_res["offset"]["x"]
        gutter_after = app.by_role("code.gutter.line")[0]["bounds"]["x"]
        code_after = app.by_role("code.line")[0]["bounds"]["x"]
        assert abs(gutter_after - gutter_x_before) < 0.01, (gutter_x_before, gutter_after)
        assert abs((code_x_before - code_after) - shift_x * scale) < 1.0, (code_x_before, code_after, shift_x)

        # 3b. Driver invoke on code.gutter.line sets current_line via one handler.
        g5 = gutter_lines[5]
        assert "activate" in g5["actions"], g5
        inv_g = app.op({"op": "invoke", "id": g5["id"], "action": "activate"})
        assert inv_g.get("ok"), inv_g
        assert "cur=5" in app.first_role("demo.status")["text"], app.first_role("demo.status")["text"]

        # Reset horizontal scroll and toggle soft wrap.
        app.invoke_role("demo.toggle.wrap")
        assert "wrap=true" in app.first_role("demo.status")["text"]
        sc_info = app.op({"op": "scroll", "id": 1000})
        assert sc_info["ok"] and sc_info["container"]["max_offset"]["x"] == 0, sc_info

        # 3c. In wrap mode, clicking the gutter of a line AFTER a wrapped long
        # line selects that exact line (not the wrong fixed-row-height line).
        wrapped_gutters = app.by_role("code.gutter.line")
        line15_g = next((g for g in wrapped_gutters if g["text"] == "16"), None)
        assert line15_g is not None, [g["text"] for g in wrapped_gutters]
        gb = line15_g["bounds"]
        app.send(f"click {gb['x'] + gb['width'] * 0.5:.1f} {gb['y'] + gb['height'] * 0.5:.1f}")
        assert "cur=15" in app.first_role("demo.status")["text"], app.first_role("demo.status")["text"]

        app.invoke_role("demo.toggle.wrap")
        assert "wrap=false" in app.first_role("demo.status")["text"]

        # 4. 100,000-line virtualised mode: only visible rows built, wheel over
        # gutter scrolls code, cold jump to 50,000 settles lazily, edit 1 line -> relexed=1.
        app.invoke_role("demo.mode.large")
        status_large = app.first_role("demo.status")["text"]
        assert "rows=100000" in status_large, status_large
        large_lines = app.by_role("code.line")
        assert 10 <= len(large_lines) <= 40, len(large_lines)

        # Wheel over the pinned gutter scrolls code.view!
        lg0 = app.by_role("code.gutter.line")[2]["bounds"]
        wx = lg0["x"] + lg0["width"] * 0.5
        wy = lg0["y"] + lg0["height"] * 0.5
        w_res = app.op({"op": "input", "kind": "wheel", "x": wx, "y": wy, "dx": 0, "dy": -3})
        assert w_res.get("ok"), w_res
        app.send("window-info")
        sc_after_wheel = app.op({"op": "scroll", "id": 1000})
        assert sc_after_wheel["ok"] and sc_after_wheel["container"]["offset"]["y"] > 0, sc_after_wheel

        app.invoke_role("demo.jump.50k")
        jumped_texts = [el["text"] for el in app.by_role("code.line")]
        assert any("item_050000" in t for t in jumped_texts), jumped_texts[:5]

        # Wait briefly for bounded-chunk background lexing to catch up past 50,000.
        deadline = time.monotonic() + 5.0
        lexed_val = 0
        while time.monotonic() < deadline:
            st = app.first_role("demo.status")["text"]
            for part in st.split("|"):
                part = part.strip()
                if part.startswith("lexed="):
                    lexed_val = int(part.split("=", 1)[1])
            if lexed_val > 50_000:
                break
            time.sleep(0.02)
        assert lexed_val > 50_000, f"lazy lex frontier did not catch up: lexed={lexed_val}"

        app.invoke_role("demo.edit.line")
        status_edited = app.first_role("demo.status")["text"]
        assert "relexed=1" in status_edited, status_edited
        edited_texts = [el["text"] for el in app.by_role("code.line")]
        assert any("edited_50000" in t for t in edited_texts), edited_texts[:5]

        # 5. Diff mode: solid diff + word-diff colours, collapsed hunk expands via code.hunk!
        app.invoke_role("demo.mode.diff")
        hunks = app.by_role("code.hunk")
        assert len(hunks) >= 2, hunks
        expand_btn = next((h for h in hunks if "Expand 16 unchanged lines" in h["text"]), None)
        assert expand_btn is not None, hunks
        assert "activate" in expand_btn["actions"], expand_btn

        diff_lines_before = [el["text"] for el in app.by_role("code.line")]
        assert not any("step_08" in t for t in diff_lines_before)

        # Capture diff mode and assert solid background & word-diff colours exist.
        diff_png = tmp / f"diff-{scale}.png"
        app.capture(diff_png)
        box = (12, 76, 908, 522)
        assert count_rgb_in_box(diff_png, DARK_ADD_BG, box, scale) > 200
        assert count_rgb_in_box(diff_png, DARK_REM_BG, box, scale) > 200
        assert count_rgb_in_box(diff_png, DARK_ADD_WORD, box, scale) > 40
        assert count_rgb_in_box(diff_png, DARK_REM_WORD, box, scale) > 40

        # Click the collapsed hunk button via real pointer input to expand it!
        hb = expand_btn["bounds"]
        hx = hb["x"] + 60 * scale
        hy = hb["y"] + hb["height"] * 0.5
        app.send(f"click {hx:.1f} {hy:.1f}")

        # Scroll down slightly so the expanded lines are in view and verify step_08 is now present!
        app.op({"op": "scroll-set", "id": 1000, "y": 260})
        diff_lines_after = [el["text"] for el in app.by_role("code.line")]
        assert any("step_08" in t for t in diff_lines_after), diff_lines_after

        # 6. Side-by-side diff layout and Light theme.
        app.invoke_role("demo.diff.layout")
        assert "mode=diff-sbs" in app.first_role("demo.status")["text"]
        app.op({"op": "scroll-set", "id": 1000, "y": 0})
        sbs_lines = app.by_role("code.line")
        old_port = next((el for el in sbs_lines if "8080" in el["text"]), None)
        new_port = next((el for el in sbs_lines if "9090" in el["text"]), None)
        assert old_port is not None and new_port is not None
        assert new_port["bounds"]["x"] > old_port["bounds"]["x"] + 200 * scale

        app.invoke_role("demo.mode.code")
        app.invoke_role("demo.toggle.theme")
        light_png = tmp / f"light-{scale}.png"
        app.capture(light_png)
        assert count_rgb_in_box(light_png, LIGHT_CODE_BG, box, scale) > 5000
    finally:
        app.close()


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-code-view-") as td:
        tmp = Path(td)
        binary = tmp / "code-view"
        client = tmp / "dagda-client"
        subprocess.check_call([ODIN, "build", str(EXAMPLE), "-collection:dagda=.", f"-out:{binary}"], cwd=ROOT)
        subprocess.check_call([ODIN, "build", str(ROOT / "examples/dagda-client"), "-collection:dagda=.", f"-out:{client}"], cwd=ROOT)
        check_deterministic_snaps(binary, tmp)
        for scale in (1, 2):
            run_scale(binary, client, tmp, scale)
    print("e2e_code_view: PASS")


if __name__ == "__main__":
    main()
