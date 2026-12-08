#!/usr/bin/env python3
"""Bounded process and pixel acceptance test for examples/disabled-buttons (#243).

On SDL_VIDEODRIVER=dummy or offscreen, through real --control-stdin input
and a separate dagda-client process:
  - disabled buttons keep kind "button" and their IDs; inspect marks them
    "disabled":true with no actions, and enabled ones omit the key;
  - they paint the inert face (Undo) or their style's disabled_fill (Redo),
    and their enabled colours once enabled;
  - a click, Tab, Enter and a driver invoke never activate a disabled
    button (invoke replies Unsupported_Action);
  - Undo disables itself while focused: focus leaves it and Tab continues
    from its place, reaching Redo, which the undo just enabled.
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

UNDO_ID, REDO_ID, ADD_ID = 2, 3, 4
# Flow layout: rows at y = 16 + i*48, 40 high, x = 16..344. Sample left of the text.
UNDO_AT, REDO_AT, ADD_AT = (24, 72), (24, 120), (24, 168)
INERT = (40, 44, 54)
REDO_OFF, REDO_ON = (60, 60, 60), (30, 90, 60)
# Unstyled button colour follows the platform defaults (#171,
# dagda/sdlhost/platform_palette.odin); headless runs use the dark row.
if sys.platform == "darwin":
    ENABLED = (63, 63, 66)
elif sys.platform == "win32":
    ENABLED = (45, 45, 45)
else:
    ENABLED = (52, 108, 194)


def pixel(path, x, y):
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


def client(client_bin, sock, *args):
    res = subprocess.run([str(client_bin), str(sock), *args], capture_output=True,
                         encoding="utf-8", timeout=5.0)
    return json.loads(res.stdout)


def run_e2e(app_bin, client_bin, driver_name):
    with tempfile.TemporaryDirectory(prefix="dagda-disabled-e2e-") as tmp:
        tmp = Path(tmp)
        sock = tmp / "app.sock"
        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = driver_name
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        proc = subprocess.Popen([str(app_bin), "--socket", str(sock), "--control-stdin"],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=env)
        reader = LineReader(proc.stdout)
        events = []

        def note(line):
            if line.startswith("CONTROL_ERR"):
                raise AssertionError(f"host refused control command: {line}")
            if line.startswith("CONTROL_OK"):
                return True
            if line.startswith("ACTIVATE "):
                parts = dict(tok.split("=", 1) for tok in line[len("ACTIVATE "):].split())
                events.append((int(parts["id"]), parts["origin"]))
            return False

        def settle():
            proc.stdin.write(b"window-info\n")
            proc.stdin.flush()
            while True:
                line = reader.read_line()
                if note(line) and "window-info" in line:
                    return

        def send(*batch):
            proc.stdin.write("".join(line + "\n" for line in batch).encode("utf-8"))
            proc.stdin.flush()
            seen = 0
            while seen < len(batch):
                if note(reader.read_line()):
                    seen += 1
            settle()

        shots = [0]

        def shot():
            shots[0] += 1
            path = tmp / f"shot{shots[0]}.png"
            send(f"screenshot {path}")
            return path

        def els():
            settle()
            return {e["role"]: e for e in client(client_bin, sock, "inspect")["elements"]}

        try:
            while reader.read_line() != "READY":
                pass
            deadline = time.monotonic() + 5.0
            while not sock.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            assert sock.exists(), f"socket not created at {sock}"
            settle()

            # 1. Nothing to undo or redo: both disabled, same kind and IDs.
            e = els()
            for role, want_id in (("edit.undo", UNDO_ID), ("edit.redo", REDO_ID)):
                assert e[role]["id"] == want_id and e[role]["kind"] == "button", e[role]
                assert e[role].get("disabled") is True and e[role]["actions"] == [], e[role]
            assert "disabled" not in e["doc.add"] and e["doc.add"]["actions"] == ["activate"], e["doc.add"]
            p = shot()
            assert pixel(p, *UNDO_AT) == INERT, pixel(p, *UNDO_AT)
            assert pixel(p, *REDO_AT) == REDO_OFF, pixel(p, *REDO_AT)
            assert pixel(p, *ADD_AT) == ENABLED, pixel(p, *ADD_AT)

            # 2. Refused: click, hover, driver invoke. Tab skips to Add.
            send("click 180 84", "click 180 132")
            assert client(client_bin, sock, "invoke", str(UNDO_ID), "activate") == {"ok": False, "error": "Unsupported_Action"}
            settle()
            send("move 180 84")
            p = shot()
            assert pixel(p, *UNDO_AT) == INERT, "no hover on a disabled button"
            assert events == [], events
            send("key tab", "key enter")  # Add, the only enabled button
            assert events == [(ADD_ID, "Local")], events

            # 3. Undo is enabled now: its normal face, and it works.
            e = els()
            assert "disabled" not in e["edit.undo"] and e["edit.undo"]["actions"] == ["activate"], e["edit.undo"]
            send("move 340 210")
            p = shot()
            assert pixel(p, *UNDO_AT) == ENABLED, pixel(p, *UNDO_AT)

            # 4. Tab wraps from Add to Undo; Enter undoes the only item, so Undo
            #    disables itself while focused. Tab continues from its place to
            #    Redo (just enabled), and Enter redoes.
            send("key tab", "key enter")
            assert events[-1] == (UNDO_ID, "Local"), events
            e = els()
            assert e["edit.undo"].get("disabled") is True and "disabled" not in e["edit.redo"], e
            send("key enter")  # focus left Undo: nothing happens
            assert len(events) == 2, events
            send("key tab", "key enter")
            assert events[-1] == (REDO_ID, "Local"), events
            p = shot()
            assert pixel(p, *REDO_AT) == REDO_OFF, "Redo disabled again after redoing the only step"

            # 5. The driver reaches the same handler for an enabled button.
            assert client(client_bin, sock, "invoke", str(UNDO_ID), "activate") == {"ok": True, "id": UNDO_ID, "action": "activate"}
            settle()  # read the handler's ACTIVATE line
            assert events[-1] == (UNDO_ID, "Driver"), events
            p = shot()
            assert pixel(p, *REDO_AT) == REDO_ON, pixel(p, *REDO_AT)

            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            _, err = proc.communicate(timeout=5.0)
            assert proc.returncode == 0, f"exited {proc.returncode}: {err.decode('utf-8', errors='replace')!r}"
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3.0)
        want = [(ADD_ID, "Local"), (UNDO_ID, "Local"), (REDO_ID, "Local"), (UNDO_ID, "Driver")]
        assert events == want, f"events:\n  got:  {events!r}\n  want: {want!r}"


def main():
    driver_name = os.environ.get("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-disabled-build-") as build_dir:
        app_bin = Path(build_dir) / "disabled-buttons"
        client_bin = Path(build_dir) / "dagda-client"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{app_bin}"], check=True)
        subprocess.run([ODIN, "build", str(ROOT / "examples" / "dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client_bin}"], check=True)
        run_e2e(app_bin, client_bin, driver_name)
    print(f"PASS [{driver_name}]: disabled buttons: inspect, pixels, pointer/keyboard/driver refusal, focus hand-off")


if __name__ == "__main__":
    main()
