#!/usr/bin/env python3
"""Bounded process and pixel acceptance test for examples/toggle-buttons.

Verifies on both SDL_VIDEODRIVER=dummy and SDL_VIDEODRIVER=offscreen:
  - Off, On, and Mixed toggle states paint distinct pixels and indicator geometry,
    while an ordinary button keeps its legacy appearance and omits "toggle" in inspect.
  - State-only rebuilds update pixels and driver inspect with zero activations.
  - Pointer, keyboard (Enter and Space), and driver activation each fire the app's
    command once with the expected Action_Origin (Local vs Driver).
  - Clicking the toggle button with App.keep_text_focus_on_press retains the
    writer's backward selection, and driver inspect reads the state without moving it.
"""

import json
import os
import runpy
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
DECODE_PNG = runpy.run_path(str(ROOT / "examples/label-style/tests/e2e_label_style.py"))["decode_png_rgb"]

BOLD_ID, PLAIN_ID, FIELD_ID = 1, 2, 3


def read_bmp_pixel(path, x, y):
    w, _, px = DECODE_PNG(Path(path))
    off = (y * w + x) * 3
    return (px[off], px[off + 1], px[off + 2])


class LineReader:
    def __init__(self, stream):
        self.fd = stream.fileno()
        self.buf = bytearray()

    def read_line(self, timeout=5.0):
        deadline = time.monotonic() + timeout
        while True:
            nl = self.buf.find(b"\n")
            if nl >= 0:
                raw = bytes(self.buf[:nl])
                del self.buf[:nl + 1]
                return raw.decode("utf-8", errors="replace").rstrip("\r")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"timed out waiting for line; partial={bytes(self.buf)!r}")
            r, _, _ = select.select([self.fd], [], [], min(0.2, remaining))
            if r:
                chunk = os.read(self.fd, 4096)
                if not chunk:
                    raise EOFError("window exited")
                self.buf.extend(chunk)


def parse_event(line):
    if line.startswith("ACTIVATE "):
        parts = dict(tok.split("=", 1) for tok in line[len("ACTIVATE "):].split())
        return ("ACTIVATE", int(parts["id"]), parts["origin"])
    if line.startswith("COMMIT "):
        rest = line[len("COMMIT "):]
        prefix, text = rest.split(" text=", 1)
        parts = dict(tok.split("=", 1) for tok in prefix.split())
        return ("COMMIT", int(parts["id"]), text)
    if line.startswith("STATE_REBUILD "):
        parts = dict(tok.split("=", 1) for tok in line[len("STATE_REBUILD "):].split())
        return ("STATE_REBUILD", parts["bold"])
    return None


def client_cmd(client_bin, sock, *args):
    res = subprocess.run(
        [str(client_bin), str(sock), *args],
        capture_output=True,
        text=True,
        timeout=5.0,
        check=True,
    )
    return json.loads(res.stdout)


def run_e2e(app_bin, client_bin, driver_name):
    with tempfile.TemporaryDirectory(prefix="dagda-toggle-e2e-") as tmp:
        tmp = Path(tmp)
        sock = tmp / "app.sock"
        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = driver_name
        env.setdefault("SDL_AUDIODRIVER", "dummy")

        proc = subprocess.Popen(
            [str(app_bin), "--socket", str(sock), "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        reader = LineReader(proc.stdout)
        events = []

        def note(line):
            if line.startswith("CONTROL_ERR"):
                raise AssertionError(f"host refused control command: {line}")
            if line.startswith("CONTROL_OK"):
                return True
            ev = parse_event(line)
            if ev is not None:
                events.append(ev)
            return False

        def settle():
            proc.stdin.write(b"window-info\n")
            proc.stdin.flush()
            while True:
                line = reader.read_line()
                if note(line) and "window-info" in line:
                    return

        def send(batch):
            proc.stdin.write("".join(line + "\n" for line in batch).encode("utf-8"))
            proc.stdin.flush()
            seen = 0
            while seen < len(batch):
                if note(reader.read_line()):
                    seen += 1
            settle()

        def screenshot(name):
            path = tmp / f"{name}.png"
            send([f"screenshot {path}"])
            return path

        def inspect_map():
            settle()
            data = client_cmd(client_bin, sock, "inspect")
            return {el["role"]: el for el in data["elements"]}

        try:
            while reader.read_line() != "READY":
                pass
            settle()
            deadline = time.monotonic() + 5.0
            while not sock.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            assert sock.exists(), f"socket not created at {sock}"

            # 1. Initial Mixed state vs ordinary button in inspect and pixels.
            els = inspect_map()
            assert els["fmt.bold"]["toggle"] == "mixed", els["fmt.bold"]
            assert "toggle" not in els["btn.plain"], els["btn.plain"]

            # Bold button bounds: x=20..140, y=20..64.
            # Interior sample (30, 30), bottom bar left (26, 60), bottom bar center (80, 60).
            # Plain button bounds: x=160..280, y=20..64. Interior sample (170, 30).
            bmp_mixed = screenshot("mixed")
            plain_rgb = read_bmp_pixel(bmp_mixed, 170, 30)
            mixed_fill = read_bmp_pixel(bmp_mixed, 30, 30)
            mixed_left = read_bmp_pixel(bmp_mixed, 26, 60)
            mixed_mid = read_bmp_pixel(bmp_mixed, 80, 60)
            # Unstyled button fill follows the platform defaults (#171).
            plain_expected = (63, 63, 66) if sys.platform == "darwin" else (45, 45, 45) if sys.platform == "win32" else (52, 108, 194)
            assert plain_rgb == plain_expected, plain_rgb
            assert mixed_fill == (78, 66, 118), mixed_fill
            assert mixed_left == mixed_fill, (mixed_left, mixed_fill)
            assert mixed_mid == (222, 200, 255), mixed_mid

            # 2. State-only rebuilds (Mixed -> Off -> On -> Mixed): zero activations!
            rev = 0
            for target_state in ("off", "on", "mixed"):
                reply = client_cmd(client_bin, sock, "commit", str(FIELD_ID), "set_selection_bold", str(rev), "text", target_state)
                assert reply.get("ok") is True, reply
                rev += 1
                els = inspect_map()
                assert els["fmt.bold"]["toggle"] == target_state, els["fmt.bold"]
                if target_state == "off":
                    bmp_off = screenshot("off")
                    off_fill = read_bmp_pixel(bmp_off, 30, 30)
                    assert off_fill == (42, 49, 64), off_fill
                    assert read_bmp_pixel(bmp_off, 26, 60) == off_fill
                    assert read_bmp_pixel(bmp_off, 80, 60) == off_fill
                elif target_state == "on":
                    bmp_on = screenshot("on")
                    on_fill = read_bmp_pixel(bmp_on, 30, 30)
                    assert on_fill == (38, 118, 168), on_fill
                    assert read_bmp_pixel(bmp_on, 26, 60) == (146, 224, 255)
                    assert read_bmp_pixel(bmp_on, 80, 60) == (146, 224, 255)

            assert not any(ev[0] == "ACTIVATE" for ev in events), f"unexpected activation on state-only rebuild: {events}"

            # 3. Focus field, select "bc" backward (anchor=3, caret=1), inspect without moving it,
            #    then click Bold (activates once locally, Mixed -> On) and prove backward selection survived.
            send(["click 80 120", "key ctrl+a", "key right", "key left", "key shift+left", "key shift+left"])
            assert inspect_map()["fmt.bold"]["toggle"] == "mixed"
            send(["click 80 40"])
            assert inspect_map()["fmt.bold"]["toggle"] == "on"
            # Shift+Left extends backward selection from caret=1 to caret=0 (anchor=3 -> "abc"), then Z -> "Zd".
            send(["key shift+left", "text Z"])
            assert inspect_map()["doc.body"]["text"] == "Zd"

            # 4. Driver invoke activates once with Driver origin (On -> Off).
            inv = client_cmd(client_bin, sock, "invoke", str(BOLD_ID), "activate")
            assert inv.get("ok") is True, inv
            assert inspect_map()["fmt.bold"]["toggle"] == "off"

            # 5. Keyboard Tab to Bold + Enter (Off -> On) and Space (On -> Off), each once with Local origin.
            send(["key tab", "key enter"])
            assert inspect_map()["fmt.bold"]["toggle"] == "on"
            send(["key space"])
            assert inspect_map()["fmt.bold"]["toggle"] == "off"

            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            _, err = proc.communicate(timeout=5.0)
            assert proc.returncode == 0, f"exited {proc.returncode}: {err.decode('utf-8', errors='replace')!r}"
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3.0)

        expected = [
            ("STATE_REBUILD", "Off"),
            ("STATE_REBUILD", "On"),
            ("STATE_REBUILD", "Mixed"),
            ("ACTIVATE", BOLD_ID, "Local"),
            ("COMMIT", FIELD_ID, "Zd"),
            ("ACTIVATE", BOLD_ID, "Driver"),
            ("ACTIVATE", BOLD_ID, "Local"),
            ("ACTIVATE", BOLD_ID, "Local"),
        ]
        assert events == expected, f"events mismatch:\n  got:  {events!r}\n  want: {expected!r}"


def main():
    driver_name = os.environ.get("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-toggle-build-") as build_dir:
        app_bin = Path(build_dir) / "toggle-buttons"
        client_bin = Path(build_dir) / "dagda-client"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{app_bin}"], check=True)
        subprocess.run([ODIN, "build", str(ROOT / "examples" / "dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client_bin}"], check=True)
        run_e2e(app_bin, client_bin, driver_name)
    print(f"PASS [{driver_name}]: toggle button states (off/on/mixed), pixels, state-only rebuild, pointer/driver/keyboard origins, selection retention")


if __name__ == "__main__":
    main()
