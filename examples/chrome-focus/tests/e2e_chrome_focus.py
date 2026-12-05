#!/usr/bin/env python3
"""End-to-end acceptance test for examples/chrome-focus.

Drives the real SDL window with injected SDL events over --control-stdin and
verifies app callbacks plus driver inspect replies over --socket on both
SDL_VIDEODRIVER=dummy and SDL_VIDEODRIVER=offscreen.
"""

import json
import os
import select
import subprocess
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")

FIELD_1, FIELD_2, BAR_BTN = 1, 2, 3

# Window coordinates at 960x540 canvas size.
CLICK_FIELD_1 = "click 120 90"
CLICK_FIELD_2 = "click 120 190"
CLICK_OUTSIDE = "click 400 340"
CLICK_BAR_EMPTY = "click 160 484"
DOWN_BAR_EMPTY = "down 160 484"
UP_BAR_EMPTY = "up 160 484"
CLICK_BAR_BTN = "click 800 484"

TO_END = ["key ctrl+a", "key right"]


def parse_event(line):
    if line.startswith("KEEP_FOCUS "):
        parts = dict(tok.split("=", 1) for tok in line[len("KEEP_FOCUS "):].split())
        return ("KEEP_FOCUS", parts["has_target"] == "true", int(parts["target"]), parts["keep"] == "true")
    if line.startswith("COMMIT "):
        rest = line[len("COMMIT "):]
        prefix, text = rest.split(" text=", 1)
        parts = dict(tok.split("=", 1) for tok in prefix.split())
        return ("COMMIT", int(parts["id"]), text)
    if line.startswith("ACTIVATE "):
        parts = dict(tok.split("=", 1) for tok in line[len("ACTIVATE "):].split())
        return ("ACTIVATE", int(parts["id"]), parts["origin"])
    if line.startswith("COMPOSITION "):
        parts = dict(tok.split("=", 1) for tok in line[len("COMPOSITION "):].split())
        return ("COMPOSITION", int(parts["id"]), parts["composing"] == "true")
    return None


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


def inspect_field(client_bin, sock_path, field_id):
    res = subprocess.run(
        [str(client_bin), str(sock_path), "inspect"],
        capture_output=True,
        text=True,
        timeout=5.0,
        check=True,
    )
    data = json.loads(res.stdout)
    for el in data["elements"]:
        if el["id"] == field_id:
            return el["text"]
    raise AssertionError(f"element id={field_id} not found in inspect reply: {data}")


def run_scenario(app_bin, client_bin, scenario):
    with tempfile.TemporaryDirectory(prefix="dagda-chrome-focus-") as tmp:
        sock = Path(tmp) / "app.sock"
        cmd = [str(app_bin), "--socket", str(sock), "--control-stdin"]
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")

        proc = subprocess.Popen(
            cmd,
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

        try:
            while reader.read_line() != "READY":
                pass
            settle()
            deadline = time.monotonic() + 5.0
            while not sock.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            assert sock.exists(), f"socket not created at {sock}"

            for step in scenario["steps"]:
                if isinstance(step, tuple) and step[0] == "inspect":
                    _, field_id, expected_text = step
                    settle()
                    actual = inspect_field(client_bin, sock, field_id)
                    assert actual == expected_text, f"inspect id={field_id}: got {actual!r}, want {expected_text!r}"
                    continue

                batch = step
                payload = "".join(line + "\n" for line in batch).encode("utf-8")
                proc.stdin.write(payload)
                proc.stdin.flush()
                seen_ok = 0
                while seen_ok < len(batch):
                    if note(reader.read_line()):
                        seen_ok += 1
                settle()

            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            _, err = proc.communicate(timeout=5.0)
            assert proc.returncode == 0, f"process exited {proc.returncode}; stderr={err.decode('utf-8', errors='replace')!r}"
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3.0)

        assert events == scenario["expect"], (
            f"scenario {scenario['name']!r} mismatch:\n"
            f"  got:  {events!r}\n"
            f"  want: {scenario['expect']!r}"
        )


SCENARIOS = [
    {
        "name": "ab|cd -> click bar empty space -> X -> abXcd in original field",
        "steps": [
            [CLICK_FIELD_1] + TO_END + ["key left", "key left"],
            [CLICK_BAR_EMPTY],
            ["text X"],
            ("inspect", FIELD_1, "abXcd"),
        ],
        "expect": [
            ("KEEP_FOCUS", False, 0, True),
            ("COMMIT", FIELD_1, "abXcd"),
        ],
    },
    {
        "name": "backward selection survives clicking bar empty space",
        "steps": [
            # Select "bc" backward: anchor=3, caret=1.
            [CLICK_FIELD_1] + TO_END + ["key left", "key shift+left", "key shift+left"],
            [CLICK_BAR_EMPTY],
            # Shift+Left extends backward from caret=1 to caret=0 (anchor stays 3 -> "abc" selected).
            ["key shift+left"],
            ["text Z"],
            ("inspect", FIELD_1, "Zd"),
        ],
        "expect": [
            ("KEEP_FOCUS", False, 0, True),
            ("COMMIT", FIELD_1, "Zd"),
        ],
    },
    {
        "name": "active preedit over known selection survives press and release on bar and button",
        "steps": [
            # Select "bc" backward: anchor=3, caret=1.
            [CLICK_FIELD_1] + TO_END + ["key left", "key shift+left", "key shift+left"],
            ["preedit kanji"],
            # Explicit press then release on bar empty space, then click bar button.
            [DOWN_BAR_EMPTY],
            [UP_BAR_EMPTY],
            [CLICK_BAR_BTN],
            # Final commit replaces "bc" with "漢" -> "a漢d".
            ["text 漢"],
            ("inspect", FIELD_1, "a漢d"),
        ],
        "expect": [
            ("COMPOSITION", FIELD_1, True),
            ("KEEP_FOCUS", False, 0, True),
            ("KEEP_FOCUS", True, BAR_BTN, True),
            ("ACTIVATE", BAR_BTN, "Local"),
            ("COMMIT", FIELD_1, "a漢d"),
            ("COMPOSITION", FIELD_1, False),
        ],
    },
    {
        "name": "bar button activates once locally without taking typing away",
        "steps": [
            [CLICK_FIELD_1] + TO_END + ["key left", "key left"],
            [CLICK_BAR_BTN],
            ["text X"],
            ("inspect", FIELD_1, "abXcd"),
        ],
        "expect": [
            ("KEEP_FOCUS", True, BAR_BTN, True),
            ("ACTIVATE", BAR_BTN, "Local"),
            ("COMMIT", FIELD_1, "abXcd"),
        ],
    },
    {
        "name": "click outside opted-in region blurs and stops typing",
        "steps": [
            [CLICK_FIELD_1] + TO_END,
            [CLICK_OUTSIDE],
            ["text X"],
            ("inspect", FIELD_1, "abcd"),
        ],
        "expect": [
            ("KEEP_FOCUS", False, 0, False),
        ],
    },
    {
        "name": "clicking another editable field still switches focus and accepts typing",
        "steps": [
            [CLICK_FIELD_1] + TO_END,
            [CLICK_FIELD_2] + TO_END,
            ["text !"],
            ("inspect", FIELD_2, "second!"),
            ("inspect", FIELD_1, "abcd"),
        ],
        "expect": [
            ("COMMIT", FIELD_2, "second!"),
        ],
    },
]


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-chrome-focus-build-") as build_dir:
        app_bin = Path(build_dir) / "chrome-focus"
        client_bin = Path(build_dir) / "dagda-client"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{app_bin}"], check=True)
        subprocess.run([ODIN, "build", str(ROOT / "examples" / "dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client_bin}"], check=True)

        for sc in SCENARIOS:
            run_scenario(app_bin, client_bin, sc)
            print(f"PASS [{driver}]: {sc['name']}")

    print(f"ALL {len(SCENARIOS)} SCENARIOS PASSED on SDL_VIDEODRIVER={driver}")


if __name__ == "__main__":
    main()
