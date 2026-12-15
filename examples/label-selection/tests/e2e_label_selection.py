#!/usr/bin/env python3
"""End-to-end acceptance test for examples/label-selection (#341).

Exercises the real native binary over --control-stdin and --socket at 1x and 2x:
  1. Inspect reports "selectable":true on selectable read-only labels only;
     hover cursor switches to "text" over selectable labels and "default" over
     non-selectable labels.
  2. Drag across two selectable labels (spanning a non-selectable timestamp
     label in between), copy with Primary+C, paste into the editable box, and
     check the exact clipboard text joined with a newline.
  3. Context menu Copy: right-click a selected label, choose Copy, paste into
     the editable box, and check the clipboard text.
  4. Double-click word selection and copy ("world").
  5. Triple-click paragraph selection and copy ("Second paragraph in message one.").
  6. Shift+click and Shift+Right / Shift+Down keyboard extension after a click.
  7. Selection highlight pixels match the palette's field_selection colour, and
     disappear when clicking elsewhere clears the selection.
  8. Driver text-selection and text-select ops (single-label, cross-label, and
     refusal on non-selectable labels).
  9. On Linux with at-spi2-registryd + python3-gi, verifies AT-SPI2 reports
     ATSPI_STATE_SELECTABLE_TEXT and the exact selected text on read-only labels.
"""

import json
import os
import platform
import runpy
import shutil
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

PALETTE_SEL = (58, 122, 214)

MSG_FIRST_TEXT = "Hello world from Dagda.\nSecond paragraph in message one."
MSG_SEC_TEXT = "Deploy finished cleanly at noon."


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
    def __init__(self, binary: Path, client: Path, tmp: Path, scale: int, extra_env=None):
        self.scale = scale
        self.client = client
        self.socket = tmp / f"ls-{scale}.sock"
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"
        if extra_env:
            env.update(extra_env)
        self.err = open(tmp / f"stderr-{scale}.txt", "wb")
        self.proc = subprocess.Popen(
            [str(binary), "--size", f"{600 * scale}x{404 * scale}", "--control-stdin", "--socket", str(self.socket)],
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

    def inspect_map(self) -> dict:
        res = self.op({"op": "inspect"})
        assert res.get("ok"), res
        return {el["role"]: el for el in res["elements"]}

    def pt(self, x: float, y: float) -> tuple[float, float]:
        return (x * self.scale, y * self.scale)

    def copy_and_read_clipboard(self, use_context_menu: bool = False, menu_xy=None) -> str:
        if use_context_menu:
            mx, my = self.pt(*menu_xy)
            self.send(f"right-click {mx:.1f} {my:.1f}")
            els = self.inspect_map()
            assert "label.copy" in els, f"expected label.copy menu item, got {list(els.keys())}"
            copy_id = els["label.copy"]["id"]
            inv = self.op({"op": "invoke", "id": copy_id, "action": "activate"})
            assert inv.get("ok"), inv
        else:
            self.send(f"key {PRIMARY}+c")

        # Clear paste box, focus it, paste, and inspect its text.
        inv = self.op({"op": "invoke", "id": 21, "action": "activate"})
        assert inv.get("ok"), inv
        px, py = self.pt(100, 350)
        self.send(f"click {px:.1f} {py:.1f}")
        self.send(f"key {PRIMARY}+v")
        return self.inspect_map()["paste.box"]["text"]

    def capture(self, path: Path):
        out = subprocess.check_output([str(self.client), str(self.socket), "capture", "--out", str(path)])
        assert path.is_file() and path.stat().st_size > 0, out

    def close(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()
            self.proc.wait(timeout=5)
        self.err.close()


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


def run_scale(binary: Path, client: Path, tmp: Path, scale: int):
    app = App(binary, client, tmp, scale)
    try:
        # 1. Inspect reports "selectable":true ONLY on selectable labels.
        els = app.inspect_map()
        assert els["msg.first"].get("selectable") is True
        assert els["msg.second"].get("selectable") is True
        assert els["msg.code"].get("selectable") is True
        assert "selectable" not in els["doc.heading"]
        assert "selectable" not in els["msg.timestamp"]
        assert "selectable" not in els["paste.box"]

        # Hover cursor: "text" over selectable label, "default" over non-selectable heading.
        hx, hy = app.pt(100, 70)
        app.send(f"hover {hx:.1f} {hy:.1f}")
        assert app.op({"op": "cursor"})["shape"] == "text"
        nx, ny = app.pt(100, 24)
        app.send(f"hover {nx:.1f} {ny:.1f}")
        assert app.op({"op": "cursor"})["shape"] == "default"

        # 2. Drag across two selectable labels (msg.first -> msg.second, skipping msg.timestamp),
        #    copy with Primary+C, and check clipboard text joined with "\n".
        sx, sy = app.pt(32, 68)   # start of msg.first ("Hello...")
        gx, gy = app.pt(120, 145) # across non-selectable msg.timestamp gap
        ex, ey = app.pt(560, 186) # end of msg.second ("...noon.")
        app.send(f"down {sx:.1f} {sy:.1f}")
        app.send(f"move {gx:.1f} {gy:.1f}")
        app.send(f"move {ex:.1f} {ey:.1f}")
        app.send(f"up {ex:.1f} {ey:.1f}")

        sel = app.op({"op": "text-selection"})
        assert sel["ok"] and sel["active"] and sel["readonly"], sel
        assert sel["anchor_id"] == 10 and sel["focus_id"] == 12, sel
        expected_cross = f"{MSG_FIRST_TEXT}\n{MSG_SEC_TEXT}"
        assert sel["text"] == expected_cross, (sel["text"], expected_cross)

        # Verify palette selection colour pixels are painted inside BOTH labels!
        png_sel = tmp / f"sel-{scale}.png"
        app.capture(png_sel)
        assert count_rgb_in_box(png_sel, PALETTE_SEL, (20, 52, 580, 128), scale) > 100
        assert count_rgb_in_box(png_sel, PALETTE_SEL, (20, 164, 580, 208), scale) > 100

        # Primary+C copies the cross-label text joined with "\n".
        pasted_cross = app.copy_and_read_clipboard(use_context_menu=False)
        assert pasted_cross == expected_cross, (pasted_cross, expected_cross)

        # 3. Context menu Copy: select across labels via driver, right-click msg.first, invoke Copy.
        ts = app.op({"op": "text-select", "id": 10, "anchor": 6, "focus_id": 12, "caret": 6})
        assert ts["ok"] and ts["active"] and ts["readonly"], ts
        assert ts["text"] == "world from Dagda.\nSecond paragraph in message one.\nDeploy", ts
        pasted_ctx = app.copy_and_read_clipboard(use_context_menu=True, menu_xy=(120, 72))
        assert pasted_ctx == "world from Dagda.\nSecond paragraph in message one.\nDeploy", pasted_ctx

        # 4. Double-click word selection ("Hello" at start of msg.first).
        dx, dy = app.pt(48, 68)
        app.send(f"double-click {dx:.1f} {dy:.1f}")
        sel_w = app.op({"op": "text-selection"})
        assert sel_w["active"] and sel_w["text"] == "Hello", sel_w
        pasted_w = app.copy_and_read_clipboard()
        assert pasted_w == "Hello", pasted_w

        # 5. Triple-click paragraph selection (2nd paragraph of msg.first).
        tx, ty = app.pt(80, 100)
        app.send(f"triple-click {tx:.1f} {ty:.1f}")
        sel_p = app.op({"op": "text-selection"})
        assert sel_p["active"] and sel_p["text"] == "Second paragraph in message one.", sel_p
        pasted_p = app.copy_and_read_clipboard()
        assert pasted_p == "Second paragraph in message one.", pasted_p

        # 6. Click at start of msg.second, then Shift+Right x6 -> "Deploy", then Shift+click at end -> full line.
        cx, cy = app.pt(32, 186)
        app.send(f"click {cx:.1f} {cy:.1f}")
        for _ in range(6):
            app.send("key shift+right")
        sel_sr = app.op({"op": "text-selection"})
        assert sel_sr["active"] and sel_sr["text"] == "Deploy", sel_sr

        fx, fy = app.pt(560, 186)
        app.send(f"shift+click {fx:.1f} {fy:.1f}")
        sel_sc = app.op({"op": "text-selection"})
        assert sel_sc["active"] and sel_sc["text"] == MSG_SEC_TEXT, sel_sc

        # Shift+Down extends selection into the code block (id=13).
        app.send("key shift+down")
        sel_sd = app.op({"op": "text-selection"})
        assert sel_sd["active"] and sel_sd["focus_id"] == 13, sel_sd
        assert sel_sd["text"].startswith(MSG_SEC_TEXT + "\n"), sel_sd

        # 7. Clicking elsewhere (empty margin) clears the selection and removes highlight pixels.
        app.send(f"click {5 * scale:.1f} {5 * scale:.1f}")
        assert not app.op({"op": "text-selection"})["active"]
        png_clr = tmp / f"clr-{scale}.png"
        app.capture(png_clr)
        assert count_rgb_in_box(png_clr, PALETTE_SEL, (20, 52, 580, 304), scale) == 0

        # 8. Driver text-select refuses non-selectable label (msg.timestamp = 11).
        refused = app.op({"op": "text-select", "id": 11, "anchor": 0, "caret": 4})
        assert not refused["ok"] and refused["reason"] == "not_editable", refused
    finally:
        app.close()


def run_linux_atspi_check(binary: Path, tmp: Path):
    if platform.system() != "Linux":
        return
    if not shutil.which("dbus-run-session"):
        return
    try:
        import gi
        gi.require_version("Atspi", "2.0")
        from gi.repository import Atspi  # noqa: F401
    except Exception:
        return
    reg = None
    for p in ("/usr/lib/at-spi2-registryd", "/usr/libexec/at-spi2-registryd"):
        if os.path.isfile(p) and os.access(p, os.X_OK):
            reg = p
            break
    if not reg:
        reg = shutil.which("at-spi2-registryd")
    if not reg:
        return

    probe = tmp / "atspi_probe.py"
    probe.write_text(
        """
import json, os, socket, subprocess, sys, time
import gi
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi

reg_bin, app_bin, sock_path = sys.argv[1], sys.argv[2], sys.argv[3]
reg = subprocess.Popen([reg_bin, "--dbus-name=org.a11y.atspi.Registry"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(0.3)
env = os.environ.copy()
env["AT_SPI_BUS_ADDRESS"] = env["DBUS_SESSION_BUS_ADDRESS"]
env["SDL_VIDEODRIVER"] = os.environ.get("SDL_VIDEODRIVER", "dummy")
env["SDL_AUDIODRIVER"] = "dummy"
app = subprocess.Popen([app_bin, "--socket", sock_path], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    deadline = time.monotonic() + 10.0
    while not os.path.exists(sock_path):
        assert time.monotonic() < deadline
        time.sleep(0.05)

    def call(req):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(5.0)
            s.connect(sock_path)
            s.sendall((json.dumps(req) + "\\n").encode())
            buf = b""
            while b"\\n" not in buf:
                buf += s.recv(65536)
            return json.loads(buf.decode().strip())

    # Select across msg.first (10) and msg.second (12).
    r = call({"op": "text-select", "id": 10, "anchor": 6, "focus_id": 12, "caret": 6})
    assert r["ok"], r
    time.sleep(0.2)

    Atspi.init()
    desktop = Atspi.get_desktop(0)
    win = None
    for _ in range(30):
        for i in range(desktop.get_child_count()):
            a = desktop.get_child_at_index(i)
            if a and a.get_child_count() > 0:
                w = a.get_child_at_index(0)
                if w and "Label Selection" in (w.get_name() or ""):
                    win = w
                    break
        if win is not None:
            break
        time.sleep(0.1)
    assert win is not None, "AT-SPI2 window not found"

    found = {}
    for i in range(win.get_child_count()):
        ch = win.get_child_at_index(i)
        if ch:
            found[ch.get_name()] = ch

    m1 = found["First message"]
    m2 = found["Second message"]
    assert m1.get_state_set().contains(Atspi.StateType.SELECTABLE_TEXT)
    assert m2.get_state_set().contains(Atspi.StateType.SELECTABLE_TEXT)
    # Call the Text interface explicitly: on an Accessible, get_selection
    # resolves to Atspi.Selection's one-argument method.
    t1 = m1.get_text_iface()
    t2 = m2.get_text_iface()
    assert Atspi.Text.get_n_selections(t1) == 1
    assert Atspi.Text.get_n_selections(t2) == 1
    s1 = Atspi.Text.get_selection(t1, 0)
    s2 = Atspi.Text.get_selection(t2, 0)
    assert Atspi.Text.get_text(t1, s1.start_offset, s1.end_offset) == "world from Dagda.\\nSecond paragraph in message one."
    assert Atspi.Text.get_text(t2, s2.start_offset, s2.end_offset) == "Deploy"
    print("ATSPI_OK")
finally:
    app.terminate()
    app.wait(timeout=5)
    reg.terminate()
    reg.wait(timeout=5)
""",
        encoding="utf-8",
    )
    sock = tmp / "atspi.sock"
    # The probe's own AT-SPI client must use the private session bus too,
    # as examples/accessibility/tests/acceptance_test.py does.
    res = subprocess.run(
        [
            "dbus-run-session", "--", "sh", "-c",
            'export AT_SPI_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"; exec "$@"', "sh",
            sys.executable, str(probe), reg, str(binary), str(sock),
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        timeout=30,
        check=False,
    )
    out = res.stdout.decode("utf-8", errors="replace")
    assert res.returncode == 0 and "ATSPI_OK" in out, f"AT-SPI probe failed (rc={res.returncode}):\n{out}"


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-label-sel-") as td:
        tmp = Path(td)
        binary = tmp / "label-selection"
        client = tmp / "dagda-client"
        subprocess.check_call([ODIN, "build", str(EXAMPLE), "-collection:dagda=.", f"-out:{binary}"], cwd=ROOT)
        subprocess.check_call([ODIN, "build", str(ROOT / "examples/dagda-client"), "-collection:dagda=.", f"-out:{client}"], cwd=ROOT)
        for scale in (1, 2):
            run_scale(binary, client, tmp, scale)
        run_linux_atspi_check(binary, tmp)
    print("e2e_label_selection: PASS")


if __name__ == "__main__":
    main()
