#!/usr/bin/env python3
"""End-to-end acceptance test for examples/bullet-text.

Drives the real SDL window process over --control-stdin and checks both the
app's emitted BEFORE/COMMIT/UNDO/COMPOSITION/ACTIVATE log lines and driver
inspect replies over --socket. Works on both SDL_VIDEODRIVER=dummy and
SDL_VIDEODRIVER=offscreen.
"""

import json
import os
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")

BULLET, PLAIN, TITLE, BTN = 1, 2, 3, 4

# Window coordinates at 960x540 canvas size.
CLICK_BULLET = "click 120 70"
CLICK_PLAIN = "click 120 300"
CLICK_TITLE = "click 120 410"

TO_END = ["key ctrl+a", "key right"]


def escape(text):
    return text.replace("\\", "\\\\").replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")


def unescape(text):
    out, i = [], 0
    while i < len(text):
        if text[i] == "\\" and i + 1 < len(text):
            out.append({"n": "\n", "r": "\r", "t": "\t"}.get(text[i + 1], text[i + 1]))
            i += 2
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def parse_event(line):
    if line.startswith("BEFORE "):
        parts = dict(tok.split("=", 1) for tok in line[len("BEFORE "):].split())
        return ("BEFORE", int(parts["id"]), parts["source"], parts["decision"])
    if line.startswith("COMMIT "):
        rest = line[len("COMMIT "):]
        prefix, text = rest.split(" text=", 1)
        parts = dict(tok.split("=", 1) for tok in prefix.split())
        return ("COMMIT", int(parts["id"]), unescape(text))
    if line.startswith("UNDO "):
        rest = line[len("UNDO "):]
        prefix, text = rest.split(" text=", 1)
        parts = dict(tok.split("=", 1) for tok in prefix.split())
        return ("UNDO", int(parts["id"]), unescape(text))
    if line.startswith("COMPOSITION "):
        parts = dict(tok.split("=", 1) for tok in line[len("COMPOSITION "):].split())
        return ("COMPOSITION", int(parts["id"]), parts["composing"] == "true")
    if line.startswith("ACTIVATE "):
        parts = dict(tok.split("=", 1) for tok in line[len("ACTIVATE "):].split())
        return ("ACTIVATE", int(parts["id"]))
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
    with tempfile.TemporaryDirectory(prefix="dagda-bullet-") as tmp:
        sock = Path(tmp) / "app.sock"
        cmd = [str(app_bin), "--socket", str(sock), "--control-stdin", "--text", escape(scenario["text"])]
        if scenario.get("max_lines"):
            cmd += ["--max-lines", str(scenario["max_lines"])]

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
        "name": "steps 1-3: Return continues bullet with caret after marker, single undo reverts it",
        "text": "- a",
        "steps": [
            [CLICK_BULLET] + TO_END,
            ["key enter"],
            ["text b"],
            ("inspect", BULLET, "- a\n- b"),
            ["key ctrl+z"],
            ["key ctrl+z"],
            ("inspect", BULLET, "- a"),
        ],
        "expect": [
            ("BEFORE", BULLET, "Return", "Replace"),
            ("COMMIT", BULLET, "- a\n- "),
            ("BEFORE", BULLET, "Typing", "Accept"),
            ("COMMIT", BULLET, "- a\n- b"),
            ("UNDO", BULLET, "- a\n- "),
            ("UNDO", BULLET, "- a"),
        ],
    },
    {
        "name": "step 4: Return on empty bullet removes marker and leaves caret on empty line",
        "text": "- a",
        "steps": [
            [CLICK_BULLET] + TO_END,
            ["key enter"],
            ["key enter"],
            ["text c"],
            ("inspect", BULLET, "- a\nc"),
        ],
        "expect": [
            ("BEFORE", BULLET, "Return", "Replace"),
            ("COMMIT", BULLET, "- a\n- "),
            ("BEFORE", BULLET, "Return", "Replace"),
            ("COMMIT", BULLET, "- a\n"),
            ("BEFORE", BULLET, "Typing", "Accept"),
            ("COMMIT", BULLET, "- a\nc"),
        ],
    },
    {
        "name": "step 5: Tab indents, Shift+Tab dedents, refusal at level 0 keeps focus with zero commits",
        "text": "- a",
        "steps": [
            [CLICK_BULLET] + TO_END,
            ["key tab"],
            ["text x"],
            ["key shift+tab"],
            ["key shift+tab"],  # refused at level 0: no commit, focus stays in bullet body
            ["text y"],
            ("inspect", BULLET, "- axy"),
            ["key ctrl+z"],
            ["key ctrl+z"],
            ("inspect", BULLET, "  - ax"),
        ],
        "expect": [
            ("BEFORE", BULLET, "Tab", "Replace"),
            ("COMMIT", BULLET, "  - a"),
            ("BEFORE", BULLET, "Typing", "Accept"),
            ("COMMIT", BULLET, "  - ax"),
            ("BEFORE", BULLET, "Shift_Tab", "Replace"),
            ("COMMIT", BULLET, "- ax"),
            ("BEFORE", BULLET, "Shift_Tab", "Refuse"),
            ("BEFORE", BULLET, "Typing", "Accept"),
            ("COMMIT", BULLET, "- axy"),
            ("UNDO", BULLET, "- ax"),
            ("UNDO", BULLET, "  - ax"),
        ],
    },
    {
        "name": "directional selection preserved across Tab rebuild",
        "text": "- a\n- b",
        "steps": [
            [CLICK_BULLET] + TO_END,
            # Backward select from end (7) to byte 2 ("a\n- b"): anchor=7, caret=2.
            ["key shift+left", "key shift+left", "key shift+left", "key shift+left", "key shift+left"],
            # Tab indents both lines -> "  - a\n  - b" with anchor=11, caret=4.
            ["key tab"],
            # Shift+Left moves caret from 4 to 3 (extending backward selection to " a\n  - b").
            ["key shift+left"],
            ["text Z"],
            ("inspect", BULLET, "  -Z"),
        ],
        "expect": [
            ("BEFORE", BULLET, "Tab", "Replace"),
            ("COMMIT", BULLET, "  - a\n  - b"),
            ("BEFORE", BULLET, "Typing", "Accept"),
            ("COMMIT", BULLET, "  -Z"),
        ],
    },
    {
        "name": "pasted newline is distinguishable from Return",
        "text": "- a",
        "steps": [
            [CLICK_BULLET] + TO_END,
            ["clipboard \\n", "key ctrl+v"],
            ["text x"],
            ("inspect", BULLET, "- a\nx"),
        ],
        "expect": [
            ("BEFORE", BULLET, "Paste", "Accept"),
            ("COMMIT", BULLET, "- a\n"),
            ("BEFORE", BULLET, "Typing", "Accept"),
            ("COMMIT", BULLET, "- a\nx"),
        ],
    },
    {
        "name": "active IME retains precedence over Tab/Shift+Tab/Enter and commits as IME_Commit",
        "text": "- a",
        "steps": [
            [CLICK_BULLET] + TO_END,
            ["preedit kanji"],
            ["key tab", "key shift+tab", "key enter"],
            ["text 漢"],
            ("inspect", BULLET, "- a漢"),
        ],
        "expect": [
            ("COMPOSITION", BULLET, True),
            ("BEFORE", BULLET, "IME_Commit", "Accept"),
            ("COMMIT", BULLET, "- a漢"),
            ("COMPOSITION", BULLET, False),
        ],
    },
    {
        "name": "unopted multiline and single-line fields keep default Tab traversal and Enter behavior",
        "text": "- a",
        "steps": [
            [CLICK_PLAIN] + TO_END,
            ["key enter"],
            ["text 2"],
            ("inspect", PLAIN, "plain\n2"),
            # Unopted multiline field: Tab moves focus to single-line title (id=3).
            ["key tab"],
            ["key enter"],  # single-line ignores Enter
            ["text !"],
            ("inspect", TITLE, "Title!"),
            # Single-line title: Tab moves focus to Clear button (id=4); Enter activates it.
            ["key tab"],
            ["key enter"],
            ("inspect", BULLET, ""),
        ],
        "expect": [
            ("BEFORE", PLAIN, "Return", "Accept"),
            ("COMMIT", PLAIN, "plain\n"),
            ("BEFORE", PLAIN, "Typing", "Accept"),
            ("COMMIT", PLAIN, "plain\n2"),
            ("BEFORE", TITLE, "Typing", "Accept"),
            ("COMMIT", TITLE, "Title!"),
            ("ACTIVATE", BTN),
        ],
    },
]


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-bullet-build-") as build_dir:
        app_bin = Path(build_dir) / "bullet-text"
        client_bin = Path(build_dir) / "dagda-client"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{app_bin}"], check=True)
        subprocess.run([ODIN, "build", str(ROOT / "examples" / "dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client_bin}"], check=True)

        for sc in SCENARIOS:
            run_scenario(app_bin, client_bin, sc)
            print(f"PASS [{driver}]: {sc['name']}")

    print(f"ALL {len(SCENARIOS)} SCENARIOS PASSED on SDL_VIDEODRIVER={driver}")


if __name__ == "__main__":
    main()
