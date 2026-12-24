#!/usr/bin/env python3
"""Process acceptance for #158 (examples/spell-check): spell checking in
editable fields, with real pointer, keyboard and IME events injected through
--control-stdin and state read back from the app's own lines, driver inspect
(dagda-client) and window captures.

The bundled word list is forced (DAGDA_SPELL_PROVIDER=bundled) so every
platform gives the same marks and suggestions.

  marks     Inspect lists each field's misspelled words as byte ranges with
            the provider; "Dagda" (the app's dictionary) is not marked; red
            wavy ink appears under "Recieve" and nowhere under "quarterly".
  pointer   Right-clicking "Recieve" opens the menu (suggestions, Ignore, Add
            to Dictionary) as driver rows; clicking "Receive" commits through
            on_text_before_commit (source Spelling, range 0,7) and on_commit,
            and the mark is gone.
  keyboard  With the caret in "Teh", Shift+F10 opens the menu, Enter writes
            "The" (case kept). On "Definately", the Menu key opens it and
            End + Enter is Add to Dictionary: ADD_WORD, no commit, mark gone.
  ignore    Escape closes without a change; then Ignore on "speling" removes
            the mark without touching the text.
  typing    A misspelled word being typed is not underlined until a space
            moves the caret out of it; then it is marked.
  ime       During a composition the field's underlines are hidden and
            Shift+F10 does not open the menu; after the commit they return.
  remote    A menu opened on a word, then a collaborator edit (driver invoke
            of the remote button, which rewrites the body and its revision):
            the menu closes, Enter writes nothing, the remote text stands,
            and the marks follow the shifted words.
  driver    With the menu open, invoking a suggestion row through the driver
            writes the same replacement as a click.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/spell-check/tests/e2e_spell_check.py
    SDL_VIDEODRIVER=offscreen python3 examples/spell-check/tests/e2e_spell_check.py
    python examples\\spell-check\\tests\\e2e_spell_check.py   (Windows; ODIN=<odin.exe> optional)
"""

import json
import os
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
MAC = sys.platform == "darwin"
TIMEOUT = 5.0
TITLE = "Recieve the quarterly report"
BODY = "Teh draft is ready for Dagda.\nDefinately review the speling."
REMOTE_PREFIX = "Update from Ana: "
UNDERLINE = (232, 72, 85)
CASES = ["marks", "pointer", "keyboard", "ignore", "typing", "ime", "remote", "driver"]


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


def build(name, tmp, env_var):
    if os.environ.get(env_var):
        return Path(os.environ[env_var])
    binary = Path(tmp) / (name + (".exe" if WINDOWS else ""))
    subprocess.run([*odin_command(), "build", str(ROOT / "examples" / name), f"-collection:dagda={ROOT}", f"-out:{binary}"],
                   check=True, timeout=600)
    return binary


def read_png(path):
    data = Path(path).read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    pos, idat = 8, bytearray()
    while pos < len(data):
        length, ctype = struct.unpack(">I4s", data[pos:pos + 8])
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, depth, ct = struct.unpack(">IIBB", chunk[:10])
            assert depth == 8 and ct in (2, 6), (depth, ct)
            bpp = 4 if ct == 6 else 3
        elif ctype == b"IDAT":
            idat.extend(chunk)
    raw, stride = zlib.decompress(bytes(idat)), w * bpp
    rows, prev = [], bytearray(stride)
    for y in range(h):
        ft = raw[y * (stride + 1)]
        row = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            a = row[i - bpp] if i >= bpp else 0
            b, c = prev[i], (prev[i - bpp] if i >= bpp else 0)
            if ft == 1:
                row[i] = (row[i] + a) & 0xFF
            elif ft == 2:
                row[i] = (row[i] + b) & 0xFF
            elif ft == 3:
                row[i] = (row[i] + ((a + b) >> 1)) & 0xFF
            elif ft == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                row[i] = (row[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 0xFF
        rows.append(row)
        prev = row
    return w, h, [[tuple(r[x * bpp:x * bpp + 3]) for x in range(w)] for r in rows]


def red_ink(png, box):
    """Pixels close to the underline colour inside box (x0, y0, x1, y1), in
    window points (captures are 1x here)."""
    w, h, px = read_png(png)
    x0, y0, x1, y1 = box
    n = 0
    for y in range(max(y0, 0), min(y1, h)):
        for x in range(max(x0, 0), min(x1, w)):
            r, g, b = px[y][x]
            if r > 170 and g < 140 and b < 150 and r - g > 80:
                n += 1
    return n


class Fixture:
    def __init__(self, binary, client, env, tmp):
        self.tmp = Path(tmp)
        self.sock = str(self.tmp / "app.sock")
        self.client_bin = client
        self.err_path = self.tmp / "spell-check.stderr"
        self.err = open(self.err_path, "wb")
        self.proc = subprocess.Popen([str(binary), "--control-stdin", "--socket", self.sock], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=self.err, env=env)
        self.buf, self.lines, self.eof = bytearray(), [], False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.shots = 0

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

    def mark(self):
        with self.cond:
            return len(self.lines)

    def since(self, start, prefix):
        with self.cond:
            return [l for l in self.lines[start:] if l.startswith(prefix)]

    def send(self, cmd):
        start = self.mark()
        self.proc.stdin.write((cmd + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        time.sleep(0.1)
        return line

    def client(self, *args, check=True):
        # Explicit UTF-8: the reply carries field text, and Windows would
        # otherwise decode with the locale's code page.
        r = subprocess.run([str(self.client_bin), self.sock, *args], capture_output=True, timeout=10,
                           encoding="utf-8", errors="strict")
        if check:
            assert r.returncode == 0, (args, r.stdout, r.stderr)
        return json.loads(r.stdout) if r.stdout.strip().startswith("{") else {"ok": False, "raw": r.stdout + r.stderr}

    def element(self, role):
        els = self.client("inspect", role)["elements"]
        assert len(els) == 1, (role, els)
        return els[0]

    def misspelled(self, role):
        el = self.element(role)
        return [(w["start"], w["end"], w["word"]) for w in el["spelling"]["misspelled"]]

    def rows(self):
        return [e for e in self.client("inspect")["elements"] if e["role"].startswith("spelling.")]

    def shot(self):
        self.shots += 1
        path = self.tmp / f"shot-{self.shots}.png"
        self.send(f"screenshot {path}")
        return path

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


def b(s, sub):
    return len(s[: s.index(sub)].encode())


def center(el):
    bb = el["bounds"]
    return bb["x"] + bb["width"] / 2, bb["y"] + bb["height"] / 2


def run(binary, client, env, tmp, passed):
    f = Fixture(binary, client, env, tmp)
    try:
        ready = f.wait(lambda l: l.startswith("READY"))
        kv = dict(t.split("=", 1) for t in ready.split()[1:])
        tx, ty = (float(v) for v in kv["title"].split(","))
        bx, by = (float(v) for v in kv["body"].split(","))
        # The driver listens once the first frame is up (a socket file on
        # POSIX, a named pipe on Windows): retry the first inspect briefly.
        deadline = time.monotonic() + TIMEOUT
        while not f.client("inspect", check=False).get("ok"):
            assert time.monotonic() < deadline, "the driver never answered"
            time.sleep(0.05)

        # marks
        title = f.element("spell.title")
        assert title["spelling"]["provider"] == "bundled", title
        assert f.misspelled("spell.title") == [(0, 7, "Recieve")]
        body = f.misspelled("spell.body")
        assert [w for _, _, w in body] == ["Teh", "Definately", "speling"], body
        assert body[0][:2] == (0, 3) and body[1][0] == b(BODY, "Definately"), body
        png = f.shot()
        # "Recieve" spans x 32..124 at 20 pt; "quarterly" sits further right.
        assert red_ink(png, (30, 84, 125, 100)) > 20, "no underline under Recieve"
        assert red_ink(png, (150, 84, 330, 100)) == 0, "underline under correct words"
        passed.append("marks")

        # pointer
        f.send(f"right-click {tx} {ty}")
        rows = f.rows()
        kinds = [r["role"] for r in rows]
        assert kinds[-2:] == ["spelling.ignore", "spelling.add"], kinds
        sugg = [r for r in rows if r["role"] == "spelling.suggestion"]
        assert sugg and sugg[0]["text"] == "Receive", sugg
        # The menu hangs under the caret's line, so it must start below the
        # title's underline (the lowest painted row of that line), whatever
        # the font's line height.
        underline = max(y for y in range(60, 104) if red_ink(png, (30, y, 125, y + 1)) > 0)
        assert all(r["bounds"]["y"] > underline for r in rows), ("menu covers the title line", underline, rows[0]["bounds"])
        start = f.mark()
        x, y = center(sugg[0])
        f.send(f"click {x} {y}")
        f.wait(lambda l: l.startswith("COMMIT field=1"), start)
        assert f.since(start, "PROPOSAL") == ["PROPOSAL field=1 source=Spelling range=0,7 inserted=Receive"], f.since(start, "PROPOSAL")
        assert f.since(start, "COMMIT") == ['COMMIT field=1 rev=2 text="Receive the quarterly report"'], f.since(start, "COMMIT")
        assert f.misspelled("spell.title") == [] and f.rows() == []
        passed.append("pointer")

        # keyboard: Shift+F10 on "Teh", Enter on the first suggestion
        f.send(f"click {bx} {by}")
        f.send("key home")
        f.send("key shift+f10")
        rows = f.rows()
        assert rows and rows[0]["text"] == "The", rows
        start = f.mark()
        f.send("key enter")
        f.wait(lambda l: l.startswith("COMMIT field=2"), start)
        body_text = BODY.replace("Teh", "The", 1)
        assert f.since(start, "COMMIT") == [f"COMMIT field=2 rev=2 text={json.dumps(body_text)}"], f.since(start, "COMMIT")
        assert [w for _, _, w in f.misspelled("spell.body")] == ["Definately", "speling"]
        # Menu key on "Definately", End + Enter: Add to Dictionary.
        f.send("key down")
        f.send("key home")
        f.send("key menu")
        assert f.rows()[0]["text"] == "Definitely", f.rows()
        start = f.mark()
        f.send("key end")
        f.send("key enter")
        f.wait(lambda l: l.startswith("ADD_WORD"), start)
        assert f.since(start, "ADD_WORD") == ["ADD_WORD field=2 word=Definately origin=Local"]
        assert f.since(start, "COMMIT") == [] and f.element("spell.body")["text"] == body_text
        assert [w for _, _, w in f.misspelled("spell.body")] == ["speling"]
        passed.append("keyboard")

        # ignore: Escape changes nothing; Ignore drops the mark, not the text
        f.send("key end")
        f.send("key left")
        f.send("key left")
        f.send("key shift+f10")
        assert f.rows(), "menu did not open on speling"
        start = f.mark()
        f.send("key escape")
        assert f.rows() == [] and f.since(start, "COMMIT") == []
        f.send("key shift+f10")
        ignore = [r for r in f.rows() if r["role"] == "spelling.ignore"][0]
        x, y = center(ignore)
        f.send(f"click {x} {y}")
        assert f.misspelled("spell.body") == [] and f.since(start, "COMMIT") == [], (f.misspelled("spell.body"), f.since(start, "COMMIT"), ignore)
        passed.append("ignore")

        # typing: the word being typed waits until the caret leaves it
        f.send(f"click {tx} {ty}")
        f.send("key end")
        start = f.mark()
        f.send("text  wrogn")
        f.wait(lambda l: l.startswith("COMMIT field=1") and "wrogn" in l, start)
        title_text = "Receive the quarterly report wrogn"
        word = (b(title_text, "wrogn"), len(title_text.encode()), "wrogn")
        assert f.misspelled("spell.title") == [word], f.misspelled("spell.title")
        png = f.shot()
        assert red_ink(png, (20, 84, 620, 100)) == 0, "the word being typed is underlined"
        f.send("text  ")
        png = f.shot()
        assert red_ink(png, (300, 84, 620, 100)) > 10, "the typed word is not underlined after a space"
        passed.append("typing")

        # ime: underlines hidden while composing, no menu
        f.send("key home")
        f.send("preedit にほ")
        png = f.shot()
        assert red_ink(png, (20, 84, 620, 100)) == 0, "underline drawn during composition"
        f.send("key shift+f10")
        assert f.rows() == [], "menu opened during composition"
        start = f.mark()
        f.send("text にほ")
        f.wait(lambda l: l.startswith("COMMIT field=1"), start)
        png = f.shot()
        assert red_ink(png, (20, 84, 620, 100)) > 10, "underline did not come back after the commit"
        passed.append("ime")

        # remote: a collaborator edit after the menu opened
        f.send(f"click {bx} {by}")
        f.send("key home")
        f.send("key cmd+a" if MAC else "key ctrl+a")
        start = f.mark()
        f.send("text Teh fnial plan")
        f.wait(lambda l: l.startswith("COMMIT field=2"), start)
        f.send("key home")
        f.send("key shift+f10")
        stale = f.rows()
        assert stale and stale[0]["text"] == "The", stale
        start = f.mark()
        remote = f.client("invoke", "3", "activate")
        assert remote.get("ok"), remote
        f.wait(lambda l: l.startswith("REMOTE"), start)
        assert f.rows() == [], "the menu outlived the text it was opened on"
        # The old menu's suggestion, invoked after the remote edit, is refused.
        late = f.client("invoke", str(stale[0]["id"]), "activate", check=False)
        assert not late.get("ok"), late
        time.sleep(0.2)
        assert f.since(start, "COMMIT") == [] and f.since(start, "PROPOSAL") == [], f.lines[start:]
        live = REMOTE_PREFIX + "Teh fnial plan"
        assert f.element("spell.body")["text"] == live
        assert f.misspelled("spell.body") == [(b(live, "Teh"), b(live, "Teh") + 3, "Teh"), (b(live, "fnial"), b(live, "fnial") + 5, "fnial")]
        passed.append("remote")

        # driver: invoking a suggestion row while the menu is open
        f.send("key end")
        for _ in range(len(" plan") + 2):  # into "fnial"
            f.send("key left")
        f.send("key shift+f10")
        rows = f.rows()
        target = [r for r in rows if r["role"] == "spelling.suggestion" and r["text"] == "final"]
        assert target, rows
        start = f.mark()
        res = f.client("invoke", str(target[0]["id"]), "activate")
        assert res.get("ok"), res
        f.wait(lambda l: l.startswith("COMMIT field=2"), start)
        assert f.element("spell.body")["text"] == REMOTE_PREFIX + "Teh final plan"
        assert f.rows() == []
        passed.append("driver")
    finally:
        f.close()
    return passed


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "default")
    env = dict(os.environ, DAGDA_SPELL_PROVIDER="bundled", DAGDA_CARET_BLINK="0")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory() as tmp:
        binary = build("spell-check", tmp, "SPELL_CHECK_BIN")
        client = build("dagda-client", tmp, "DAGDA_CLIENT_BIN")
        passed = []
        try:
            run(binary, client, env, tmp, passed)
        finally:
            print(f"{driver}: {len(passed)}/{len(CASES)} passed: {' '.join(passed)}")
    return 0 if passed == CASES else 1


if __name__ == "__main__":
    sys.exit(main())
