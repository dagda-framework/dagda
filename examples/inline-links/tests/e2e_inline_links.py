#!/usr/bin/env python3
"""End-to-end acceptance test for examples/inline-links (#342).

Exercises the real native binary over --control-stdin, --socket, and --snap/--tree:
  1. Driver inspect reports "links" and "inline_images" on styled labels and omits
     both keys on plain labels.
  2. Hovering a URL span or @mention switches cursor to "hand"; hovering non-link
     text in the selectable label switches cursor to "text".
  3. Clicking a URL span ("Docs") and a mention span ("@alice") activates the
     app's handler, and driver invoke on both reaches the exact same handler.
  4. Selectable label interaction: dragging across "Docs" selects text without
     activating the link, and Primary+C copies the link text ("Docs"), not the URL.
  5. Tab reaches every inline link/mention span (read-only and editable), the
     editable field, and the button; Enter on a focused link activates it.
  6. Editable field atomic entity (@bob): Left/Right steps over @bob as one unit,
     and Backspace deletes the entire @bob in one keypress.
  7. Inline image runs wrap with their text at two widths (wide vs --narrow),
     verified via both --tree bounds and rendered PNG pixels.
  8. Strikethrough pixel checks at 1x and 2x.
"""

import json
import os
import platform
import runpy
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
DECODE_PNG = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]
TIMEOUT = 15.0
PRIMARY = "cmd" if platform.system() == "Darwin" else "ctrl"

LINK_DOCS_ID = 101
MENTION_ALICE_ID = 102
CHANNEL_DESIGN_ID = 103
MENTION_BOB_ID = 104
COMPOSER_ID = 20
RESET_BTN_ID = 40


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


class App:
    def __init__(self, binary: Path, tmp: Path, scale: int = 1, extra_args=None):
        self.scale = scale
        self.socket = tmp / f"il-{scale}.sock"
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"
        self.err = open(tmp / f"stderr-{scale}.txt", "wb")
        args = [
            str(binary),
            "--size",
            f"{600 * scale}x{354 * scale}",
            "--control-stdin",
            "--socket",
            str(self.socket),
        ]
        if extra_args:
            args.extend(extra_args)
        self.proc = subprocess.Popen(
            args,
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
        while True:
            ch = self.proc.stdout.read(1)
            if not ch:
                with self.cond:
                    self.eof = True
                    self.cond.notify_all()
                return
            if ch == b"\n":
                line = self.buf.decode("utf-8", errors="replace").rstrip("\r")
                self.buf.clear()
                with self.cond:
                    self.lines.append(line)
                    self.cond.notify_all()
            else:
                self.buf.extend(ch)

    def wait(self, pred, start: int = 0):
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                if self.eof:
                    raise AssertionError(f"app exited early; lines={self.lines[-10:]}")
                rem = deadline - time.monotonic()
                assert rem > 0, f"timeout waiting for output; lines={self.lines[-10:]}"
                self.cond.wait(rem)

    def send(self, line: str):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((line + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        ack = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert ack.startswith("CONTROL_OK"), (line, ack)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def call(self, req: dict) -> dict:
        return driver_call(self.socket, req)

    def sync_input(self):
        # Deterministic barrier: all preceding send() calls already synchronized
        # through window-info on the host event loop.
        pass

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


def find_el(resp: dict, role: str) -> dict:
    for el in resp["elements"]:
        if el["role"] == role:
            return el
    raise AssertionError(f"role {role!r} not found")


def find_link(el: dict, action_id: int) -> dict:
    for lk in el.get("links", []):
        if lk["id"] == action_id:
            return lk
    raise AssertionError(f"link id {action_id} not found on {el['role']}")


def count_strikethrough_row_pixels(rgb: bytes, width: int, height: int, box: tuple[int, int, int, int]) -> int:
    """Find the maximum number of bright magenta pixels on any single scanline inside box."""
    x0, y0, x1, y1 = box
    x0, y0 = max(0, x0), max(0, y0)
    x1, y1 = min(width, x1), min(height, y1)
    best = 0
    for y in range(y0, y1):
        row_cnt = 0
        for x in range(x0, x1):
            off = (y * width + x) * 3
            r, g, b = rgb[off], rgb[off + 1], rgb[off + 2]
            if r > 200 and g < 110 and b > 150:
                row_cnt += 1
        if row_cnt > best:
            best = row_cnt
    return best


def check_wrap_and_pixels(binary: Path, tmp: Path):
    wide_png = tmp / "wide.png"
    wide_json = tmp / "wide.json"
    narrow_png = tmp / "narrow.png"
    narrow_json = tmp / "narrow.json"
    png_2x = tmp / "wide-2x.png"
    json_2x = tmp / "wide-2x.json"

    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")

    subprocess.run([str(binary), "--snap", str(wide_png), "--tree", str(wide_json)], check=True, env=env)
    subprocess.run([str(binary), "--narrow", "--snap", str(narrow_png), "--tree", str(narrow_json)], check=True, env=env)
    subprocess.run([str(binary), "--size", "1200x708", "--snap", str(png_2x), "--tree", str(json_2x)], check=True, env=env)

    wide_tree = json.loads(wide_json.read_text())
    narrow_tree = json.loads(narrow_json.read_text())

    # 1. Plain labels omit "links" and "inline_images".
    heading = find_el(wide_tree, "doc.heading")
    assert "links" not in heading and "inline_images" not in heading

    # 2. Inline image wrapping at two widths (wide vs narrow), including smooth
    #    (501) and async 2:1 PNG (502) inline images (#343).
    wide_msg = find_el(wide_tree, "msg.body")
    narrow_msg = find_el(narrow_tree, "msg.body")
    assert len(wide_msg["inline_images"]) == 3
    assert len(narrow_msg["inline_images"]) == 3

    wide_emoji, wide_badge, wide_async = wide_msg["inline_images"]
    narrow_emoji, narrow_badge, narrow_async = narrow_msg["inline_images"]
    assert wide_emoji["image_id"] == 500
    assert wide_badge["image_id"] == 501
    assert wide_async["image_id"] == 502
    assert abs(wide_badge["width"] - 32.0) < 0.5
    assert abs(wide_badge["height"] - 18.0) < 0.5
    # Async 40x20 PNG must resolve to its real 2:1 aspect ratio after decode, not 1:1.
    assert wide_async["width"] >= wide_async["height"] * 1.8, (
        f"expected decoded async inline image to have ~2:1 aspect, got {wide_async}"
    )
    assert narrow_emoji["bounds"]["y"] > wide_emoji["bounds"]["y"] + 15.0, (
        f"expected emoji to wrap lower in narrow mode: wide={wide_emoji['bounds']} narrow={narrow_emoji['bounds']}"
    )
    assert narrow_badge["bounds"]["y"] > wide_badge["bounds"]["y"] + 15.0, (
        f"expected badge to wrap lower in narrow mode: wide={wide_badge['bounds']} narrow={narrow_badge['bounds']}"
    )
    assert narrow_async["bounds"]["y"] > wide_async["bounds"]["y"] + 15.0, (
        f"expected async image to wrap lower in narrow mode: wide={wide_async['bounds']} narrow={narrow_async['bounds']}"
    )

    # Verify rendered inline image pixels (nearest emoji, smooth badge, async PNG)
    # in both wide and narrow snapshots.
    for png_path, emoji_im, badge_im, async_im in [
        (wide_png, wide_emoji, wide_badge, wide_async),
        (narrow_png, narrow_emoji, narrow_badge, narrow_async),
    ]:
        w, h, rgb = DECODE_PNG(png_path)
        # Sample gold pixel near top-left interior of emoji (245, 196, 48).
        ex = int(emoji_im["bounds"]["x"] + 3)
        ey = int(emoji_im["bounds"]["y"] + 3)
        eoff = (ey * w + ex) * 3
        er, eg, eb = rgb[eoff], rgb[eoff + 1], rgb[eoff + 2]
        assert er > 220 and eg > 170 and eb < 80, f"emoji pixel mismatch at ({ex},{ey}): {(er, eg, eb)}"

        # Sample cyan pixel at center of smooth badge (36, 204, 232).
        bx = int(badge_im["bounds"]["x"] + badge_im["bounds"]["width"] * 0.5)
        by = int(badge_im["bounds"]["y"] + badge_im["bounds"]["height"] * 0.5)
        boff = (by * w + bx) * 3
        br, bg, bb = rgb[boff], rgb[boff + 1], rgb[boff + 2]
        assert br < 60 and bg > 180 and bb > 200, f"smooth badge pixel mismatch at ({bx},{by}): {(br, bg, bb)}"

        # Sample emerald pixel at center of decoded async 40x20 PNG (46, 214, 132).
        ax = int(async_im["bounds"]["x"] + async_im["bounds"]["width"] * 0.5)
        ay = int(async_im["bounds"]["y"] + async_im["bounds"]["height"] * 0.5)
        aoff = (ay * w + ax) * 3
        ar, ag, ab = rgb[aoff], rgb[aoff + 1], rgb[aoff + 2]
        assert ar < 70 and ag > 190 and 100 < ab < 165, f"async image pixel mismatch at ({ax},{ay}): {(ar, ag, ab)}"

    # 3. Strikethrough pixel checks at 1x and 2x over "old API".
    for scale, png_path in [(1, wide_png), (2, png_2x)]:
        w, h, rgb = DECODE_PNG(png_path)
        # "old API" sits in the first line of msg.body.
        run_len = count_strikethrough_row_pixels(rgb, w, h, (100 * scale, 62 * scale, 200 * scale, 102 * scale))
        assert run_len >= 45 * scale, f"expected strikethrough bar >= {45 * scale}px at {scale}x, got {run_len}"


def check_live_interactions(binary: Path, tmp: Path):
    app = App(binary, tmp, scale=1)
    try:
        ins = app.call({"op": "inspect"})
        assert ins["ok"]
        msg = find_el(ins, "msg.body")
        docs = find_link(msg, LINK_DOCS_ID)
        alice = find_link(msg, MENTION_ALICE_ID)
        assert docs["role"] == "msg.link.docs" and docs["kind"] == "link" and docs["text"] == "Docs"
        assert alice["role"] == "msg.mention.alice" and alice["kind"] == "entity" and alice["text"] == "@alice"

        # Inspect by link role reports the link itself (not the parent element).
        by_role = app.call({"op": "inspect", "role": "msg.mention.alice"})
        assert by_role["ok"] and len(by_role["elements"]) == 1, by_role
        alice_by_role = by_role["elements"][0]
        assert alice_by_role["id"] == MENTION_ALICE_ID and alice_by_role["kind"] == "entity" and alice_by_role["text"] == "@alice", alice_by_role
        assert len(alice_by_role.get("rects", [])) >= 1, alice_by_role

        docs_cx = docs["bounds"]["x"] + docs["bounds"]["width"] * 0.5
        docs_cy = docs["bounds"]["y"] + docs["bounds"]["height"] * 0.5
        alice_cx = alice["bounds"]["x"] + alice["bounds"]["width"] * 0.5
        alice_cy = alice["bounds"]["y"] + alice["bounds"]["height"] * 0.5

        # 1. Hover cursor: "hand" over Docs and @alice, "text" over selectable non-link text.
        app.send(f"move {int(docs_cx)} {int(docs_cy)}")
        app.sync_input()
        cur = app.call({"op": "cursor"})
        assert cur["ok"] and cur["shape"] == "hand", f"expected hand cursor over link, got {cur}"

        app.send(f"move {int(msg['bounds']['x'] + 24)} {int(docs_cy)}")
        app.sync_input()
        cur2 = app.call({"op": "cursor"})
        assert cur2["ok"] and cur2["shape"] == "text", f"expected text cursor over selectable label, got {cur2}"

        # 2. Click URL span ("Docs") and mention span ("@alice").
        app.send(f"click {int(docs_cx)} {int(docs_cy)}")
        app.wait(lambda l: l == f"ACTIVATE id={LINK_DOCS_ID} target=docs count=1")

        app.send(f"click {int(alice_cx)} {int(alice_cy)}")
        app.wait(lambda l: l == f"ACTIVATE id={MENTION_ALICE_ID} target=alice count=1")

        # 3. Invoke BOTH through the driver -> same handler increments counts to 2.
        inv_docs = app.call({"op": "invoke", "id": LINK_DOCS_ID, "action": "activate"})
        assert inv_docs["ok"] and inv_docs["id"] == LINK_DOCS_ID
        app.wait(lambda l: l == f"ACTIVATE id={LINK_DOCS_ID} target=docs count=2")

        inv_alice = app.call({"op": "invoke", "id": MENTION_ALICE_ID, "action": "activate"})
        assert inv_alice["ok"] and inv_alice["id"] == MENTION_ALICE_ID
        app.wait(lambda l: l == f"ACTIVATE id={MENTION_ALICE_ID} target=alice count=2")

        # 4. Selectable label: drag across "Docs" selects text, does NOT activate,
        #    and Primary+C copies the exact link text "Docs" (not "https://dagda.dev").
        x0 = int(docs["bounds"]["x"] + 1)
        x1 = int(docs["bounds"]["x"] + docs["bounds"]["width"] - 1)
        y0 = int(docs_cy)
        app.send(f"down {x0} {y0}")
        app.send(f"move {x1} {y0}")
        app.send(f"up {x1} {y0}")
        app.sync_input()
        sel = app.call({"op": "text-selection"})
        assert sel["ok"] and sel.get("active"), f"expected active label selection after drag, got {sel}"
        # Status must still show @alice (2), NOT docs (3).
        st = find_el(app.call({"op": "inspect"}), "app.status")
        assert "@alice (2)" in st["text"], f"drag should not activate link; status={st['text']!r}"

        # Copy selection and paste into composer (replacing all) to verify copied text is exact "Docs".
        app.send(f"key {PRIMARY}+c")
        app.sync_input()
        assert app.call({"op": "focus-set", "id": COMPOSER_ID})["ok"]
        app.send(f"key {PRIMARY}+a")
        app.send(f"key {PRIMARY}+v")
        app.sync_input()
        comp = find_el(app.call({"op": "inspect"}), "msg.composer")
        assert comp["text"] == "Docs", f"expected exact copied text 'Docs', got {comp['text']!r}"

        # Reset composer and counters via driver invoke on Reset button.
        assert app.call({"op": "invoke", "id": RESET_BTN_ID, "action": "activate"})["ok"]

        # 4b. Clicking @bob in the editable composer without a drag activates it
        #     (same handler as driver invoke) and places the caret beside @bob
        #     with NO selection; dragging across @bob selects [10, 14) without activating.
        comp_el = find_el(app.call({"op": "inspect"}), "msg.composer")
        bob = find_link(comp_el, MENTION_BOB_ID)
        bob_cx = int(bob["bounds"]["x"] + bob["bounds"]["width"] * 0.5)
        bob_cy = int(bob["bounds"]["y"] + bob["bounds"]["height"] * 0.5)
        app.send(f"click {bob_cx} {bob_cy}")
        app.wait(lambda l: l == f"ACTIVATE id={MENTION_BOB_ID} target=bob count=1")
        ts_bob = app.call({"op": "text-selection"})
        assert ts_bob["ok"] and ts_bob["anchor"] == ts_bob["caret"] and ts_bob["caret"] in (10, 14), (
            f"click on @bob in composer must place collapsed caret beside @bob, got {ts_bob}"
        )

        # Drag across @bob selects [10, 14) and does NOT activate @bob again.
        bx0 = int(bob["bounds"]["x"] + 1)
        bx1 = int(bob["bounds"]["x"] + bob["bounds"]["width"] - 1)
        app.send(f"down {bx0} {bob_cy}")
        app.send(f"move {bx1} {bob_cy}")
        app.send(f"up {bx1} {bob_cy}")
        app.sync_input()
        ts_drag = app.call({"op": "text-selection"})
        assert ts_drag["ok"] and min(ts_drag["anchor"], ts_drag["caret"]) == 10 and max(ts_drag["anchor"], ts_drag["caret"]) == 14, (
            f"drag across @bob in composer must select [10, 14), got {ts_drag}"
        )
        st_bob = find_el(app.call({"op": "inspect"}), "app.status")
        assert "@bob (1)" in st_bob["text"], f"drag across @bob must not re-activate it; status={st_bob['text']!r}"
        assert app.call({"op": "invoke", "id": RESET_BTN_ID, "action": "activate"})["ok"]

        # 5. Tab reaches every link/mention span, the composer, and Reset button.
        #    Clear focus first by clicking neutral heading.
        app.send("click 30 24")
        app.sync_input()
        expected_tab = [
            (LINK_DOCS_ID, "link"),
            (MENTION_ALICE_ID, "link"),
            (CHANNEL_DESIGN_ID, "link"),
            (COMPOSER_ID, "label"),
            (MENTION_BOB_ID, "link"),
            (RESET_BTN_ID, "button"),
            (LINK_DOCS_ID, "link"),
        ]
        for want_id, want_kind in expected_tab:
            app.send("key tab")
            app.sync_input()
            f = app.call({"op": "focus"})
            assert f["ok"] and f["focused"], f"expected focused after Tab, got {f}"
            got_id = f["path"][0]["id"]
            got_kind = f["path"][0]["element_kind"]
            assert (got_id, got_kind) == (want_id, want_kind), f"expected {(want_id, want_kind)}, got {(got_id, got_kind)}"

        # Press Enter on focused LINK_DOCS_ID -> activates docs (1).
        app.send("key enter")
        app.wait(lambda l: l == f"ACTIVATE id={LINK_DOCS_ID} target=docs count=1")

        # 6. Editable field atomic entity (@bob) and inline image (\uFFFC):
        #    Left/Right steps over @bob and \uFFFC in 1 key each, and Backspace
        #    deletes the entire @bob or \uFFFC in 1 keypress.
        #    Composer text: "Draft for @bob \uFFFC - old note"
        #                    "@bob" is bytes [10, 14), "\uFFFC" is bytes [15, 18).
        assert app.call({"op": "text-select", "id": COMPOSER_ID, "anchor": 14, "caret": 14})["ok"]
        app.send("key left")
        ts1 = app.call({"op": "text-selection"})
        assert ts1["ok"] and ts1["caret"] == 10, f"expected caret to jump to 10 across @bob, got {ts1}"

        app.send("key right")
        ts2 = app.call({"op": "text-selection"})
        assert ts2["ok"] and ts2["caret"] == 14, f"expected caret to jump to 14 across @bob, got {ts2}"

        # Step right across space (15) and inline image \uFFFC (15 -> 18) in one keypress,
        # then Backspace deletes \uFFFC cleanly.
        app.send("key right")
        ts_sp = app.call({"op": "text-selection"})
        assert ts_sp["ok"] and ts_sp["caret"] == 15, f"expected caret at 15 before image, got {ts_sp}"
        app.send("key right")
        ts_img = app.call({"op": "text-selection"})
        assert ts_img["ok"] and ts_img["caret"] == 18, f"expected caret at 18 after image, got {ts_img}"
        app.send("key backspace")
        comp_no_img = find_el(app.call({"op": "inspect"}), "msg.composer")
        assert "\uFFFC" not in comp_no_img["text"], f"expected Backspace to delete inline image, got {comp_no_img['text']!r}"

        # Now place caret at end of @bob (14) and press Backspace -> deletes all of @bob in 1 keypress.
        assert app.call({"op": "text-select", "id": COMPOSER_ID, "anchor": 14, "caret": 14})["ok"]
        app.send("key backspace")
        comp2 = find_el(app.call({"op": "inspect"}), "msg.composer")
        assert "@bob" not in comp2["text"] and comp2["text"].startswith("Draft for  "), (
            f"expected Backspace to delete entire @bob, got {comp2['text']!r}"
        )
    finally:
        app.close()


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-inline-links-") as td:
        tmp = Path(td)
        binary = tmp / "inline-links"
        subprocess.run(
            [ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"],
            check=True,
        )
        check_wrap_and_pixels(binary, tmp)
        check_live_interactions(binary, tmp)
        print("PASS: examples/inline-links e2e")


if __name__ == "__main__":
    main()
