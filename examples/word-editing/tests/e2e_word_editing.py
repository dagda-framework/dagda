#!/usr/bin/env python3
"""Process acceptance for #218 (examples/word-editing): word movement, word
selection, word deletion with one undo, and text start/end, with real key
events injected through --control-stdin, read back from DAGDA_EDIT_TRACE.

The chords are the platform's: `word+` is Ctrl on Linux and Windows and
Option on macOS; text start/end is Ctrl+Home/End (Command+Home/End on macOS).

  single    In "Quarterly review — café notes", word Left from the end stops
            at the start of notes, café and review (skipping " — "), then 0;
            word Right stops at each word end. The caret x strictly decreases
            (increases) at every step.
  select    Shift extends: the anchor stays, the caret moves by words.
  delete    Word Backspace removes back to the previous word start and word
            Delete forward to the next word end (the multibyte café), each as
            one commit that one undo reverts exactly.
  multi     Ctrl+End / Ctrl+Home (with Shift) reach the ends of the
            multiline text; word Right crosses the hard line.
  mouse     Double-click selects a word (the last one past the line's end),
            triple-click the hard line, and a fourth click returns to a caret.
  bidi      On "Hello مرحبا بالعالم world", word Left from "world" visits the
            Arabic words in painted order, each at its visual left edge, with
            strictly decreasing x; word Right comes back with increasing x.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/word-editing/tests/e2e_word_editing.py
    SDL_VIDEODRIVER=offscreen python3 examples/word-editing/tests/e2e_word_editing.py
    python examples\word-editing\tests\e2e_word_editing.py   (Windows; ODIN=<odin.exe> optional)
"""

import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"


def odin_command():
    """The pinned compiler: ODIN=<odin or odin.exe>, else scripts/odin.sh, or
    scripts/odin.ps1 through PowerShell on Windows."""
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]
TIMEOUT = 5.0
SINGLE = "Quarterly review — café notes"
MULTI = "Hello مرحبا بالعالم world\nnaïve 日本 test, done."
MAC = sys.platform == "darwin"
WHOLE = "cmd" if MAC else "ctrl"
UNDO = "cmd+z" if MAC else "ctrl+z"


def b(s, sub=None):
    """Byte offset of sub in s (or the byte length of s)."""
    if sub is None:
        return len(s.encode())
    i = s.index(sub)
    return len(s[:i].encode())


def parse_edit(line):
    out = {}
    for tok in line.split()[1:]:
        k, _, v = tok.partition("=")
        out[k] = v
    out["field"], out["caret"], out["anchor"] = int(out["field"]), int(out["caret"]), int(out["anchor"])
    out["caret_x"] = float(out["caret_x"])
    out["text"] = "" if out["text_hex"] == "-" else bytes.fromhex(out["text_hex"]).decode()
    return out


class Fixture:
    """The fixture process, driven over --control-stdin. A daemon pump thread
    does the blocking pipe reads (select() on a pipe is unavailable on
    Windows) and every wait is bounded by a deadline under a condition."""

    def __init__(self, binary, env, tmp):
        env = dict(env, DAGDA_EDIT_TRACE="-")
        self.err_path = Path(tmp) / "word-editing.stderr"
        self.err = open(self.err_path, "wb")
        self.proc = subprocess.Popen([str(binary), "--control-stdin"], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=self.err, env=env)
        self.buf, self.lines, self.eof = bytearray(), [], False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()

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
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(f"no matching line in {self.lines[start:]}")
                if self.eof:
                    raise EOFError(self.err_path.read_bytes().decode("utf-8", "replace"))
                self.cond.wait(remaining)

    def send(self, cmd):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        # Let the next frame present (and trace) before reading state.
        time.sleep(0.1)
        return line

    def key(self, name):
        self.send(f"key {name}")
        return self.state()

    def state(self):
        with self.cond:
            edits = [l for l in self.lines if l.startswith("EDIT ")]
        return parse_edit(edits[-1])

    def count(self, prefix):
        with self.cond:
            return sum(1 for l in self.lines if l.startswith(prefix))

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=3)
        self.err.close()


def walk(f, key, wants, field):
    xs = [f.state()["caret_x"]]
    for want in wants:
        s = f.key(key)
        assert s["field"] == field and s["caret"] == want, (key, want, s)
        xs.append(s["caret_x"])
    return xs


def run(binary, env, tmp):
    f = Fixture(binary, env, tmp)
    passed = []
    try:
        ready = f.wait(lambda l: l.startswith("READY"))
        kv = dict(t.split("=", 1) for t in ready.split()[1:])
        sx, sy = kv["single"].split(",")
        mx, my = kv["multi"].split(",")

        # single
        f.send(f"click {sx} {sy}")
        f.key("end")
        assert f.state()["caret"] == b(SINGLE), f.state()
        lefts = [b(SINGLE, "notes"), b(SINGLE, "café"), b(SINGLE, "review"), 0]
        xs = walk(f, "word+left", lefts, 1)
        assert all(a > c for a, c in zip(xs, xs[1:])), ("x must decrease", xs)
        rights = [b("Quarterly"), b("Quarterly review"), b(SINGLE, "café") + b("café"), b(SINGLE)]
        xs = walk(f, "word+right", rights, 1)
        assert all(a < c for a, c in zip(xs, xs[1:])), ("x must increase", xs)
        passed.append("single")

        # select
        s = f.key("word+shift+left")
        assert (s["anchor"], s["caret"]) == (b(SINGLE), b(SINGLE, "notes")), s
        s = f.key("word+shift+left")
        assert (s["anchor"], s["caret"]) == (b(SINGLE), b(SINGLE, "café")), s
        s = f.key("word+right")
        assert s["anchor"] == s["caret"] == b(SINGLE, "café") + b("café"), s
        passed.append("select")

        # delete: caret after "review"
        f.key("home")
        f.key("word+right")
        f.key("word+right")
        commits = f.count("COMMIT ")
        s = f.key("word+backspace")
        assert s["text"] == "Quarterly  — café notes" and s["caret"] == b("Quarterly "), s
        assert f.count("COMMIT ") == commits + 1
        s = f.key(UNDO)
        assert s["text"] == SINGLE and f.count("UNDO ") == 1, s
        f.key("home")
        f.key("word+right")
        f.key("word+right")
        s = f.key("word+delete")
        assert s["text"] == "Quarterly review notes", s
        assert f.count("COMMIT ") == commits + 2
        s = f.key(UNDO)
        assert s["text"] == SINGLE and f.count("UNDO ") == 2, s
        s = f.key(UNDO)
        assert s["text"] == SINGLE and f.count("UNDO ") == 2, ("nothing more to undo", s)
        passed.append("delete")

        # multi
        f.send(f"click {mx} {my}")
        s = f.key(f"{WHOLE}+end")
        assert s["field"] == 2 and s["caret"] == b(MULTI), s
        s = f.key(f"{WHOLE}+shift+home")
        assert (s["anchor"], s["caret"]) == (b(MULTI), 0), s
        s = f.key(f"{WHOLE}+end")
        assert s["anchor"] == s["caret"] == b(MULTI), s
        f.key(f"{WHOLE}+home")
        for want in [b("Hello")]:
            assert f.key("word+right")["caret"] == want
        # From the end of "world" across the hard line to "naïve".
        while f.state()["caret"] != b(MULTI, "world") + b("world"):
            f.key("word+right")
        s = f.key("word+right")
        assert s["caret"] == b(MULTI, "naïve") + b("naïve"), s
        passed.append("multi")

        # mouse: clicks just inside the left edge, and right of each text.
        def selected(s):
            lo, hi = sorted((s["anchor"], s["caret"]))
            return s["text"].encode()[lo:hi].decode()

        before = f.state()
        for x, y, word, line in [(40, sy, "Quarterly", SINGLE), (sx, sy, "notes", SINGLE),
                                 (40, my, "Hello", MULTI.split("\n")[0]), (mx, my, "world", MULTI.split("\n")[0])]:
            f.send(f"double-click {x} {y}")
            s = f.state()
            assert selected(s) == word, ("double-click", x, y, s)
            f.send(f"triple-click {x} {y}")
            s = f.state()
            assert selected(s) == line, ("triple-click", x, y, s)
            f.send(f"click {x} {y}")
            s = f.state()
            assert selected(s) == "", ("click", x, y, s)
        # Back to the end of "naïve" for the next step.
        f.key(f"{WHOLE}+home")
        while f.state()["caret"] != before["caret"]:
            f.key("word+right")
        passed.append("mouse")

        # bidi: from the start of "world", Left in painted order.
        s = f.key("word+left")
        assert s["caret"] == b(MULTI, "naïve"), s
        s = f.key("word+left")
        assert s["caret"] == b(MULTI, "world"), ("back across the hard line", s)
        a1, a2 = b(MULTI, "مرحبا"), b(MULTI, "بالعالم")
        xs = walk(f, "word+left", [a1 + b("مرحبا"), a2 + b("بالعالم"), 0], 2)
        assert all(a > c for a, c in zip(xs, xs[1:])), ("x must decrease", xs)
        xs = walk(f, "word+right", [b("Hello"), a2, a1, b(MULTI, "world") + b("world")], 2)
        assert all(a < c for a, c in zip(xs, xs[1:])), ("x must increase", xs)
        passed.append("bidi")
    finally:
        f.close()
    return passed


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "default")
    env = dict(os.environ)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / ("word-editing.exe" if WINDOWS else "word-editing")
        if os.environ.get("WORD_EDITING_BIN"):
            binary = Path(os.environ["WORD_EDITING_BIN"])
        else:
            subprocess.run([*odin_command(), "build", str(ROOT / "examples" / "word-editing"),
                            f"-collection:dagda={ROOT}", f"-out:{binary}"], check=True)
        passed = []
        try:
            passed = run(binary, env, tmp)
        finally:
            print(f"{driver}: {len(passed)}/6 passed: {' '.join(passed)}")
    return 0 if len(passed) == 6 else 1


if __name__ == "__main__":
    sys.exit(main())
