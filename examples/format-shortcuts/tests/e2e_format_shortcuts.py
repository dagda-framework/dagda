#!/usr/bin/env python3
"""End-to-end acceptance tests for Bold, Italic, and Underline menu shortcuts.

Drives examples/format-shortcuts through --control-stdin and --socket on
headless SDL backends (dummy and offscreen).
"""

import json
import os
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(os.environ["DAGDA_REPO"]).resolve() if os.environ.get("DAGDA_REPO") else Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")

PRIMARY_MOD = "cmd" if sys.platform == "darwin" else "ctrl"
OTHER_MOD = "ctrl" if sys.platform == "darwin" else "cmd"

# Caret at ab|cd in "abcd".
CARET = [("click", "doc.title"), f"key {PRIMARY_MOD}+a", "key left", "key right", "key right"]
# Backward selection over "bc" in "abcd" (anchor 3, caret 1).
SELECT_BC = [
    ("click", "doc.title"),
    f"key {PRIMARY_MOD}+a",
    "key left",
    "key right",
    "key right",
    "key right",
    "key shift+left",
    "key shift+left",
]


def action(name, origin="local"):
    return ("ACTION", f"{name} origin={origin}")


def click(what):
    return ("click", what)


def listed(role, actions, text=None):
    return ("listed", role, actions, text)


SCENARIOS = [
    {
        "name": "Bold, Italic, and Underline each activate once locally and preserve text selection",
        "steps": SELECT_BC + ["key primary+b", "key primary+i", "key primary+u", "text X"],
        "expect": [action("bold"), action("italic"), action("underline"), ("COMMIT", "aXd")],
    },
    {
        "name": "shortcut and menu click invoke the same command and keep driver inspect labels intact",
        "steps": CARET
        + [
            listed("cmd.bold", ["activate"], text="Bold"),
            listed("cmd.italic", ["activate"], text="Italic"),
            listed("cmd.underline", ["activate"], text="Underline"),
            "key primary+b",
            click("Format"),
            click("cmd.bold"),
            "text X",
        ],
        "expect": [action("bold"), action("bold"), ("COMMIT", "abXcd")],
    },
    {
        "name": "unbound Underline shortcut does nothing while Bold and Italic still activate",
        "env": {"FORMAT_UNBIND_UNDERLINE": "1"},
        "steps": CARET + ["key primary+u", "key primary+b", "key primary+i", "text X"],
        "expect": [action("bold"), action("italic"), ("COMMIT", "abXcd")],
    },
    {
        "name": "disabled Italic shortcut does nothing while Bold still activates",
        "env": {"FORMAT_DISABLE_ITALIC": "1"},
        "steps": CARET + [listed("cmd.italic", [], text="Italic"), "key primary+i", "key primary+b", "text X"],
        "expect": [action("bold"), ("COMMIT", "abXcd")],
    },
    {
        "name": "colliding Bold shortcut suppresses activation for both items while Italic still activates",
        "env": {"FORMAT_COLLIDE_BOLD": "1"},
        "steps": CARET + ["key primary+b", "key primary+i", "text X"],
        "expect": [action("italic"), ("COMMIT", "abXcd")],
    },
    {
        "name": "repeat, Shift, Alt, and non-primary modifiers do not fire format shortcuts",
        "steps": CARET
        + [
            "key primary+b+repeat",
            "key primary+i+repeat",
            "key primary+u+repeat",
            "key primary+shift+b",
            "key primary+shift+i",
            "key primary+shift+u",
            "key primary+alt+b",
            "key ctrl+super+i",
            f"key {OTHER_MOD}+u",
            "key primary+b",
            "text X",
        ],
        "expect": [action("bold"), ("COMMIT", "abXcd")],
    },
    {
        "name": "open menu popup retains keyboard precedence over Bold, Italic, and Underline",
        "steps": CARET + [click("Format"), "key primary+b", "key primary+i", "key primary+u", "key escape", "key primary+b", "text X"],
        "expect": [action("bold"), ("COMMIT", "abXcd")],
    },
    {
        "name": "active IME composition retains precedence over Bold, Italic, and Underline",
        "steps": CARET + ["preedit 하", "key primary+b", "key primary+i", "key primary+u", "text 한", "key primary+u", "text X"],
        "expect": [("COMMIT", "ab한cd"), action("underline"), ("COMMIT", "ab한Xcd")],
    },
]


class Window:
    def __init__(self, binary, client, extra_env=None):
        self.client = client
        self.tmpdir = Path(tempfile.mkdtemp(prefix="dagda-fmt-sock-"))
        self.socket = self.tmpdir / "fmt.sock"
        self.proc = None
        self.fd = None
        self.buf = bytearray()
        self.events = []
        env = os.environ.copy()
        if extra_env:
            env.update(extra_env)
        args = [str(binary), "--size", "640x360", "--control-stdin", "--socket", str(self.socket)]
        try:
            self.proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
            self.fd = self.proc.stdout.fileno()
            self._wait_ready()
        except BaseException:
            self.close()
            raise

    def _read_line(self, timeout=5.0):
        deadline = time.monotonic() + timeout
        while True:
            nl = self.buf.find(b"\n")
            if nl >= 0:
                raw = bytes(self.buf[:nl])
                del self.buf[: nl + 1]
                return raw.decode("utf-8", errors="replace").rstrip("\r")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"no complete line within {timeout}s; partial {bytes(self.buf)!r}")
            r, _, _ = select.select([self.fd], [], [], remaining)
            if r:
                chunk = os.read(self.fd, 4096)
                if not chunk:
                    raise EOFError("the window exited")
                self.buf.extend(chunk)

    def _wait_ready(self):
        deadline = time.monotonic() + 10.0
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("timed out waiting for READY")
            line = self._read_line(timeout=remaining)
            if line == "READY":
                return
            self._record(line)

    def _record(self, line):
        if line.startswith("CONTROL_ERR"):
            raise RuntimeError(f"host refused control command: {line}")
        if line.startswith("CONTROL_"):
            return True
        if line.startswith("ACTION "):
            self.events.append(("ACTION", line[len("ACTION "):]))
        elif line.startswith("COMMIT "):
            self.events.append(("COMMIT", line[len("COMMIT "):]))
        return False

    def send(self, cmd):
        self.proc.stdin.write((cmd + "\n").encode("utf-8"))
        self.proc.stdin.flush()

    def client_json(self, *args):
        out = subprocess.check_output([str(self.client), str(self.socket), *args], text=True, timeout=10)
        return json.loads(out)

    def settle(self):
        self.send("window-info")
        while True:
            line = self._read_line(timeout=5.0)
            if self._record(line) and "window-info" in line:
                return

    def inspect(self):
        return self.client_json("inspect")

    def find_element(self, what):
        data = self.inspect()
        for el in data.get("elements", []):
            if el.get("role") == what or (el.get("role") == "menu.title" and el.get("text") == what):
                return el
        raise RuntimeError(f"element {what!r} not found in inspect: {data}")

    def close(self):
        if self.proc is not None:
            if self.proc.poll() is None:
                try:
                    self.proc.terminate()
                    self.proc.wait(timeout=3)
                except Exception:
                    self.proc.kill()
                    self.proc.wait(timeout=3)
            if self.proc.stdin is not None:
                self.proc.stdin.close()
            if self.proc.stdout is not None:
                self.proc.stdout.close()
        shutil.rmtree(self.tmpdir, ignore_errors=True)


def run_scenario(binary, client, sc):
    win = Window(binary, client, sc.get("env"))
    try:
        for step in sc["steps"]:
            if isinstance(step, str):
                win.send(step)
                win.settle()
            elif step[0] == "click":
                el = win.find_element(step[1])
                b = el["bounds"]
                cx = int(b["x"] + b["width"] / 2)
                cy = int(b["y"] + b["height"] / 2)
                win.send(f"click {cx} {cy}")
                win.settle()
            elif step[0] == "listed":
                _, role, want_actions, want_text = step
                el = win.find_element(role)
                got_actions = el.get("actions") or []
                if got_actions != want_actions:
                    raise AssertionError(f"{role} actions={got_actions}, want {want_actions}")
                if want_text is not None and el.get("text") != want_text:
                    raise AssertionError(f"{role} text={el.get('text')!r}, want {want_text!r}")
            else:
                raise ValueError(f"unknown step: {step}")
        win.settle()
    finally:
        win.close()

    if win.events != sc["expect"]:
        raise AssertionError(f"events={win.events}\nexpect={sc['expect']}")


def build(tmpdir):
    binary = tmpdir / "format-shortcuts"
    client = tmpdir / "dagda-client"
    subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"])
    subprocess.check_call([ODIN, "build", str(ROOT / "examples" / "dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client}"])
    return binary, client


def main():
    tmpdir = Path(tempfile.mkdtemp(prefix="dagda-fmt-build-"))
    try:
        binary, client = build(tmpdir)
        failed = 0
        for sc in SCENARIOS:
            try:
                run_scenario(binary, client, sc)
                print(f"PASS: {sc['name']}")
            except Exception as exc:
                failed += 1
                print(f"FAIL: {sc['name']}: {exc}", file=sys.stderr)
        if failed:
            sys.exit(1)
        print(f"ALL {len(SCENARIOS)} FORMAT SHORTCUT SCENARIOS PASSED")
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


if __name__ == "__main__":
    main()
