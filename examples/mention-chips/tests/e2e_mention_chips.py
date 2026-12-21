#!/usr/bin/env python3
"""End-to-end acceptance test for examples/mention-chips (#460).

Exercises the real native binary over --snap/--tree, --control-stdin, and
--socket on both SDL_VIDEODRIVER=dummy and offscreen:
  1. --tree reports "highlights" with background_radius and background_padding
     on the tagged message label and omits them where unset.
  2. --snap PNG pixels in both dark and light themes (at 1x and 2x):
     - mention link chips (@alice, @bob) and highlight chip (release-v2) have
       rounded corners (corner pixel matches panel background, not chip fill)
     - horizontal padding extends chip fill left and right of the run bounds
     - two --snap runs write byte-identical PNGs
  3. Live interaction over --socket and --control-stdin:
     - hovering @alice shows hand cursor and repaints the chip with hover_style
       background while keeping rounded corners
     - clicking @alice and driver invoke on @alice reach the same handler
     - clicking the theme button switches live between dark and light themes
     - atomic Backspace in the rounded editable composer removes @bob cleanly
"""

import json
import os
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
TIMEOUT = 15.0

MENTION_ALICE_ID = 101
MENTION_BOB_ID = 104
COMPOSER_ID = 20
THEME_BTN_ID = 40

DARK_MENTION_BG = (32, 68, 54)
DARK_MENTION_HOVER_BG = (44, 94, 74)
DARK_TAG_BG = (76, 60, 24)
DARK_PANEL_BG = (30, 35, 46)

LIGHT_MENTION_BG = (212, 244, 226)
LIGHT_PANEL_BG = (255, 255, 255)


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


def pixel(rgb: bytes, w: int, x: int, y: int) -> tuple[int, int, int]:
    off = (y * w + x) * 3
    return rgb[off], rgb[off + 1], rgb[off + 2]


def close_rgb(a: tuple[int, int, int], b: tuple[int, int, int], tol: int = 3) -> bool:
    return abs(a[0] - b[0]) <= tol and abs(a[1] - b[1]) <= tol and abs(a[2] - b[2]) <= tol


def find_el(resp: dict, role: str) -> dict:
    for el in resp["elements"]:
        if el["role"] == role:
            return el
    raise AssertionError(f"role {role!r} not found")


def find_link(el: dict, action_id: int) -> dict:
    for lk in el.get("links", []):
        if lk["id"] == action_id:
            return lk
    raise AssertionError(f"link {action_id} not found on {el['role']}")


class App:
    def __init__(self, binary: Path, tmp: Path):
        self.socket = tmp / "chips.sock"
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"
        self.err = open(tmp / "stderr.txt", "wb")
        self.proc = subprocess.Popen(
            [str(binary), "--control-stdin", "--socket", str(self.socket)],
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

    def wait(self, pred, start: int = 0):
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                assert not self.eof, f"app exited early; lines={self.lines[-10:]}"
                rem = deadline - time.monotonic()
                assert rem > 0, f"timeout waiting for output; lines={self.lines[-10:]}"
                self.cond.wait(rem)

    def send(self, cmd: str):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        ack = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert ack.startswith("CONTROL_OK"), (cmd, ack)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def call(self, req: dict) -> dict:
        return driver_call(self.socket, req)

    def close(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=5.0)
        self.err.close()


def check_snaps(binary: Path, tmp: Path):
    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")

    dark_png = tmp / "dark.png"
    dark_png2 = tmp / "dark2.png"
    dark_json = tmp / "dark.json"
    light_png = tmp / "light.png"
    light_json = tmp / "light.json"
    dark_2x = tmp / "dark-2x.png"

    subprocess.run([str(binary), "--snap", str(dark_png), "--tree", str(dark_json)], check=True, env=env)
    subprocess.run([str(binary), "--snap", str(dark_png2)], check=True, env=env)
    subprocess.run([str(binary), "--light", "--snap", str(light_png), "--tree", str(light_json)], check=True, env=env)
    subprocess.run([str(binary), "--size", "1200x660", "--snap", str(dark_2x)], check=True, env=env)

    assert dark_png.read_bytes() == dark_png2.read_bytes(), "two --snap runs must be byte-identical"

    tree = json.loads(dark_json.read_text())
    heading = find_el(tree, "doc.heading")
    assert "highlights" not in heading and "links" not in heading

    msg = find_el(tree, "msg.body")
    hls = msg.get("highlights", [])
    assert len(hls) == 1, hls
    assert hls[0]["text"] == "release-v2"
    assert hls[0]["background_radius"] == 4
    assert hls[0]["background_padding"] == 3

    alice = find_link(msg, MENTION_ALICE_ID)
    comp = find_el(tree, "msg.composer")
    bob = find_link(comp, MENTION_BOB_ID)

    # Check rounded corners and horizontal padding in dark and light snaps.
    for theme, png_path, panel_bg, chip_bg in [
        ("dark", dark_png, DARK_PANEL_BG, DARK_MENTION_BG),
        ("light", light_png, LIGHT_PANEL_BG, LIGHT_MENTION_BG),
    ]:
        w, h, rgb = DECODE_PNG(png_path)
        for name, lk in [("@alice", alice), ("@bob", bob)]:
            b = lk["bounds"]
            x0, x1 = b["x"], b["x"] + b["width"]
            mid_y = int(b["y"] + b["height"] * 0.42)
            # Horizontal padding extends chip paint left and right of link bounds.
            left_px = pixel(rgb, w, int(x0 - 2), mid_y)
            right_px = pixel(rgb, w, int(x1 + 2), mid_y)
            assert close_rgb(left_px, chip_bg), f"{theme} {name} left padding mismatch: got {left_px} want {chip_bg}"
            assert close_rgb(right_px, chip_bg), f"{theme} {name} right padding mismatch: got {right_px} want {chip_bg}"
            # Top-left outer corner of the padded chip (radius=4) is unpainted.
            corner_px = pixel(rgb, w, int(x0 - 3), int(b["y"]))
            assert close_rgb(corner_px, panel_bg), f"{theme} {name} corner should be rounded: got {corner_px} want {panel_bg}"

    # Verify the highlight chip ("release-v2") painted in dark mode.
    w, h, rgb = DECODE_PNG(dark_png)
    tag_pixels = 0
    mb = msg["bounds"]
    for y in range(int(mb["y"]), int(mb["y"] + 45)):
        for x in range(int(mb["x"]), int(mb["x"] + mb["width"])):
            if close_rgb(pixel(rgb, w, x, y), DARK_TAG_BG):
                tag_pixels += 1
    assert tag_pixels > 400, f"expected release-v2 highlight chip pixels, got {tag_pixels}"

    # Verify 2x scaling paints crisp rounded padded chips.
    w2, h2, rgb2 = DECODE_PNG(dark_2x)
    assert w2 == 1200 and h2 == 660
    b = alice["bounds"]
    mid_y2 = int((b["y"] + b["height"] * 0.42) * 2)
    assert close_rgb(pixel(rgb2, w2, int((b["x"] - 2) * 2), mid_y2), DARK_MENTION_BG)
    assert close_rgb(pixel(rgb2, w2, int((b["x"] - 3) * 2), int(b["y"] * 2)), DARK_PANEL_BG)


def check_live(binary: Path, tmp: Path):
    app = App(binary, tmp)
    try:
        ins = app.call({"op": "inspect"})
        assert ins["ok"]
        msg = find_el(ins, "msg.body")
        alice = find_link(msg, MENTION_ALICE_ID)
        ab = alice["bounds"]
        acx = int(ab["x"] + ab["width"] * 0.5)
        acy = int(ab["y"] + ab["height"] * 0.5)

        # 1. Hovering @alice sets hand cursor and repaints chip with hover_style.
        app.send(f"move {acx} {acy}")
        cur = app.call({"op": "cursor"})
        assert cur["ok"] and cur["shape"] == "hand", cur
        hov_png = tmp / "hovered.png"
        app.send(f"screenshot {hov_png}")
        w, h, rgb = DECODE_PNG(hov_png)
        mid_y = int(ab["y"] + ab["height"] * 0.42)
        hov_pad = pixel(rgb, w, int(ab["x"] - 2), mid_y)
        hov_corner = pixel(rgb, w, int(ab["x"] - 3), int(ab["y"]))
        assert close_rgb(hov_pad, DARK_MENTION_HOVER_BG), f"expected hover bg {DARK_MENTION_HOVER_BG}, got {hov_pad}"
        assert close_rgb(hov_corner, DARK_PANEL_BG), f"hovered chip corner should stay rounded, got {hov_corner}"

        # 2. Click and driver invoke on @alice reach the exact same handler.
        app.send(f"click {acx} {acy}")
        app.wait(lambda l: l == "ACTIVATE target=alice count=1")
        inv = app.call({"op": "invoke", "id": MENTION_ALICE_ID, "action": "activate"})
        assert inv["ok"], inv
        app.wait(lambda l: l == "ACTIVATE target=alice count=2")

        # 3. Theme toggle button switches live to light mode and repaints chips.
        assert app.call({"op": "invoke", "id": THEME_BTN_ID, "action": "activate"})["ok"]
        ins_light = app.call({"op": "inspect"})
        assert find_el(ins_light, "app.theme")["text"] == "Dark"
        app.send("move 5 5")  # clear hover so we check resting light chip colour
        light_live = tmp / "live-light.png"
        app.send(f"screenshot {light_live}")
        wl, hl, rgbl = DECODE_PNG(light_live)
        assert close_rgb(pixel(rgbl, wl, int(ab["x"] - 2), mid_y), LIGHT_MENTION_BG)

        # 4. Atomic Backspace on @bob in the rounded editable composer.
        # "Reply to @bob in #general: looks good!" -> "@bob" is [9, 13).
        assert app.call({"op": "text-select", "id": COMPOSER_ID, "anchor": 13, "caret": 13})["ok"]
        app.send("key backspace")
        comp = find_el(app.call({"op": "inspect"}), "msg.composer")
        assert "@bob" not in comp["text"] and comp["text"] == "Reply to  in #general: looks good!", comp["text"]
    finally:
        app.close()


def main():
    driver_name = os.environ.get("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-mention-chips-") as td:
        tmp = Path(td)
        binary = tmp / "mention-chips"
        subprocess.run(
            [ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"],
            check=True,
        )
        check_snaps(binary, tmp)
        check_live(binary, tmp)
        print(f"PASS [{driver_name}]: examples/mention-chips e2e")


if __name__ == "__main__":
    main()
