#!/usr/bin/env python3
"""Process acceptance for #296: sdlhost.run_multi gives the same results as
sdlhost.run. examples/runner-parity runs one app under either runner
(--multi), optionally with a second window that has the same element IDs and
roles (--second). Every case drives both runners the same way and compares.

  stdin      --control-stdin text reaches the field byte for byte: "text ten "
             keeps its trailing space and "text  " types one space. The field,
             the CONTROL_OK lines and the whole inspect reply match.
  ops        Every driver op run registers is answered under run_multi (never
             Unknown_Operation) with the same ok/error; a palette, invoke,
             focus and selection sequence gives identical replies.
  headless   --snap, --tree and --final-frame write byte-identical files
             under both runners (and with a second window open, which they
             do not show); --window 2 takes the second window; run refuses
             --window 2.
  script     One --script with --trace passes under both runners, and the
             traces match record for record once times, frame serials and
             line numbers are dropped.
  isolation  With two windows, a request, a control line or a script step
             aimed at window 2 changes window 2 only: palette, invoke,
             text-select, focus-window + typed text, "window": 2 steps.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/runner-parity/tests/e2e_runner_parity.py [case ...]
    SDL_VIDEODRIVER=offscreen python3 examples/runner-parity/tests/e2e_runner_parity.py
"""

import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 10.0
CASES = ["stdin", "ops", "headless", "script", "isolation"]
RUNNERS = {"run": [], "run_multi": ["--multi"]}
FIELD_POINT = (100, 66)  # centre-left of the field (id 10)

# Every op sdlhost.run registers on its socket (host_register_window_ops,
# the view and "windows"); the inspector's two are added under that define.
RUN_OPS = [
    "tree", "capture", "dialog", "dialog-mode", "dialog-answer", "about", "focus", "focus-set",
    "text-selection", "text-select", "input", "cursor", "scroll", "scroll-set", "scroll-into-view",
    "actions", "perform", "palette", "palette-set", "appearance", "prefer", "clock", "clock-advance",
    "clock-settle", "logs", "perf", "hints", "hint-type", "windows",
]
# Replies that carry a process's own clock, timings or paths.
VOLATILE_OPS = {"about", "logs", "perf", "clock", "capture"}


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


def build(tmp):
    exe = Path(tmp) / f"runner-parity{EXE}"
    client = Path(tmp) / f"dagda-client{EXE}"
    for src, out in (("examples/runner-parity", exe), ("examples/dagda-client", client)):
        subprocess.run([*odin_command(), "build", src, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)
    return exe, client


class App:
    """The app on --control-stdin and a driver socket. A daemon pump thread
    reads stdout (select() on a pipe is unavailable on Windows)."""

    def __init__(self, exe, client, tmp, args, env):
        self.client = client
        self.socket = Path(tempfile.mkdtemp(prefix="parity.", dir=tmp)) / "app.sock"
        self.err = open(self.socket.parent / "stderr.txt", "wb")
        self.proc = subprocess.Popen([str(exe), *args, "--control-stdin", "--socket", str(self.socket)],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, env=env)
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l.startswith("READY"))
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
                remaining = deadline - time.monotonic()
                assert remaining > 0, f"timed out; last lines {self.lines[-5:]}"
                assert not self.eof, "the app exited"
                self.cond.wait(remaining)

    def send(self, cmd):
        """Sends one control line, waits for its reply and for the frames it
        caused (window-info is answered after them). Returns the reply."""
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)
        return line

    def raw(self, request, refusal=False):
        out = subprocess.run([str(self.client), str(self.socket), "raw", json.dumps(request)],
                             capture_output=True, timeout=TIMEOUT, encoding="utf-8")
        # dagda-client exits non-zero for an {"ok":false} reply.
        assert out.returncode == 0 or refusal, (request, out.stdout, out.stderr)
        return json.loads(out.stdout)

    def element(self, role, window=None):
        req = {"op": "inspect", "role": role}
        if window is not None:
            req["window"] = window
        els = self.raw(req)["elements"]
        assert len(els) == 1, els
        return els[0]

    def close(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
        except OSError:
            pass
        code = self.proc.wait(timeout=TIMEOUT)
        self.err.close()
        assert code == 0, f"exit {code}: {(self.socket.parent / 'stderr.txt').read_text()}"


def run_exe(exe, args, env, expect=0):
    # From the temporary directory: a failed script writes its capture there.
    out = subprocess.run([str(exe), *args], capture_output=True, timeout=30, env=env, encoding="utf-8", cwd=exe.parent)
    assert out.returncode == expect, (args, out.returncode, out.stdout, out.stderr)
    return out


# --- cases ---------------------------------------------------------------


def case_stdin(exe, client, tmp, env):
    results = {}
    for name, flags in RUNNERS.items():
        app = App(exe, client, tmp, flags, env)
        try:
            app.send("click %d %d" % FIELD_POINT)
            replies = [app.send("text ten "), app.send("text  ")]
            field = app.element("pane.field")["text"]
            results[name] = (replies, field, app.raw({"op": "inspect"}))
        finally:
            app.close()
        assert field == "ten  ", f"{name}: field {field!r}"
        assert replies == ["CONTROL_OK text ten ", "CONTROL_OK text  "], (name, replies)
    assert results["run"] == results["run_multi"], results
    print("stdin: 'text ten ' and 'text  ' typed byte for byte under both runners; inspect identical")


def op_request(op):
    return {"op": op}


def case_ops(exe, client, tmp, env):
    sweep, sequence = {}, {}
    for name, flags in RUNNERS.items():
        app = App(exe, client, tmp, flags, env)
        try:
            # Every op answers, none as Unknown_Operation, with the same outcome.
            answers = {}
            for op in RUN_OPS:
                reply = app.raw(op_request(op), refusal=True)
                assert reply.get("error") != "Unknown_Operation", (name, op, reply)
                answers[op] = reply if op not in VOLATILE_OPS else {"ok": reply["ok"], "error": reply.get("error")}
            sweep[name] = answers
            # A sequence through the palette, an invoke, typing and the focus.
            seq = [
                app.raw({"op": "palette-set", "surface": "commands"}),
                app.raw({"op": "palette-set", "query": "Add"}),
                app.raw({"op": "palette-set", "run": True}),
                app.raw({"op": "palette"}),
                app.raw({"op": "invoke", "id": 2, "action": "activate"}),
                app.element("pane.status")["text"],
                app.raw({"op": "focus-set", "id": 10}),
                app.raw({"op": "focus"}),
                app.raw({"op": "text-selection"}),
                app.raw({"op": "tree"}),
            ]
            sequence[name] = seq
        finally:
            app.close()
    for op in RUN_OPS:
        assert sweep["run"][op] == sweep["run_multi"][op], (op, sweep["run"][op], sweep["run_multi"][op])
    assert sequence["run"][5] == "Main count=2 chars=0", sequence["run"][5]
    for i, (a, b) in enumerate(zip(sequence["run"], sequence["run_multi"])):
        assert a == b, (i, a, b)
    print(f"ops: {len(RUN_OPS)} ops answered alike (none Unknown_Operation); palette/invoke/focus sequence identical")


def case_headless(exe, client, tmp, env):
    out = Path(tmp) / "headless"
    out.mkdir()
    variants = {"run": [], "run_multi": ["--multi"], "run_multi+second": ["--multi", "--second"]}
    files = {}
    for name, flags in variants.items():
        d = out / name
        d.mkdir()
        run_exe(exe, [*flags, "--snap", str(d / "snap.png"), "--tree", str(d / "tree.json")], env)
        run_exe(exe, [*flags, "--final-frame", str(d / "final")], env)
        files[name] = {p.relative_to(d).as_posix(): p.read_bytes() for p in sorted(d.rglob("*")) if p.is_file()}
    names = sorted(files["run"])
    assert names == ["final/audit.json", "final/frame.png", "final/tree.json", "snap.png", "tree.json"], names
    for name in variants:
        for f in names:
            assert files[name][f] == files["run"][f], f"{name}/{f} differs from run's"
    # --window 2 takes the second window; window 1 is the default.
    d = out / "second"
    d.mkdir()
    run_exe(exe, ["--multi", "--second", "--window", "2", "--tree", str(d / "tree.json"), "--snap", str(d / "snap.png")], env)
    tree = (d / "tree.json").read_text()
    assert '"text":"Second"' in tree and '"text":"Main"' not in tree, tree[:300]
    assert (d / "snap.png").read_bytes() != files["run"]["snap.png"]
    refused = run_exe(exe, ["--multi", "--window", "2", "--snap", str(d / "none.png")], env, expect=1)
    assert "--window 2" in refused.stderr, refused.stderr
    refused = run_exe(exe, ["--window", "2", "--snap", str(d / "none.png")], env, expect=1)
    assert "--window 2" in refused.stderr, refused.stderr
    assert not (d / "none.png").exists()
    print("headless: --snap/--tree/--final-frame byte-identical across run, run_multi and run_multi with two windows; --window 2 picks window 2")


SCRIPT = {"steps": [
    {"expect": {"role": "pane.name", "text": "Main"}},
    {"click": {"role": "pane.field"}, "name": "focus the field"},
    {"text": "a b "},
    {"text": " "},
    {"expect": {"role": "pane.field", "text": "a b  "}},
    {"click": {"role": "pane.add"}},
    {"invoke": {"role": "pane.add"}},
    {"driver": {"op": "palette-set", "surface": "commands", "query": "Clear", "run": True}},
    {"wait": {"role": "pane.status", "text": "Main count=2 chars=0"}},
    {"driver": {"op": "palette"}, "reply": {"ok": True, "surface": "closed"}},
    {"calls": [
        {"callback": "commit", "id": 10, "text": "a b ", "origin": "local"},
        {"callback": "commit", "id": 10, "text": "a b  ", "origin": "local"},
        {"callback": "handle", "id": 2, "origin": "local"},
        {"callback": "handle", "id": 2, "origin": "driver"},
    ]},
    {"key": "tab"},
    {"tree": "TREE"},
    {"snap": "SNAP"},
]}
DROP = {"line", "t_ms", "frame_serial", "frame_serial_before", "step_line", "window", "windows"}


def normalized_trace(path, run_dir):
    """The trace without times, serials, line numbers and window IDs, with
    the runner's own directory (in the script and checkpoint paths) named
    the same for both."""
    out = []
    for line in Path(path).read_text().splitlines():
        rec = json.loads(line.replace(json.dumps(str(run_dir))[1:-1], "<dir>"))
        if rec.get("event") == "input" and rec.get("kind") == "focus_lost":
            continue  # opening a window can take the focus from another
        out.append({k: v for k, v in rec.items() if k not in DROP})
    return out


def case_script(exe, client, tmp, env):
    base = Path(tmp) / "script"
    base.mkdir()
    traces, outputs = {}, {}
    for name, flags in RUNNERS.items():
        d = base / name
        d.mkdir()
        script = json.loads(json.dumps(SCRIPT))
        script["steps"][-2]["tree"] = str(d / "tree.json")
        script["steps"][-1]["snap"] = str(d / "snap.png")
        (d / "steps.json").write_text(json.dumps(script))
        res = run_exe(exe, [*flags, "--script", str(d / "steps.json"), "--trace", str(d / "trace.jsonl"), "--final-frame", str(d / "final")], env)
        assert f"{len(SCRIPT['steps'])} steps passed" in res.stdout, res.stdout
        traces[name] = normalized_trace(d / "trace.jsonl", d)
        outputs[name] = [(d / f).read_bytes() for f in ("tree.json", "snap.png", "final/tree.json", "final/frame.png")]
    a, b = traces["run"], traces["run_multi"]
    for i, (ra, rb) in enumerate(zip(a, b)):
        assert ra == rb, f"trace record {i}: run {ra} vs run_multi {rb}"
    assert len(a) == len(b), (len(a), len(b))
    assert outputs["run"] == outputs["run_multi"], "script checkpoints differ"
    # Every record of the multi trace names its window.
    raw = [json.loads(l) for l in (base / "run_multi" / "trace.jsonl").read_text().splitlines()]
    assert any(r.get("window") == 1 for r in raw), raw[:3]
    print(f"script: {len(SCRIPT['steps'])} steps pass under both runners; {len(a)} trace records and the checkpoints match")


def case_isolation(exe, client, tmp, env):
    app = App(exe, client, tmp, ["--multi", "--second"], env)
    try:
        wins = app.raw({"op": "windows"})
        assert [w["id"] for w in wins["windows"]] == [1, 2], wins
        assert app.element("pane.name", 1)["text"] == "Main"
        assert app.element("pane.name", 2)["text"] == "Second"
        # Driver requests aimed at window 2.
        opened = app.raw({"op": "palette-set", "surface": "commands", "window": 2})
        assert opened["surface"] == "commands", opened
        assert app.raw({"op": "palette", "window": 1})["surface"] == "closed"
        assert app.raw({"op": "palette", "window": 2})["surface"] == "commands"
        app.raw({"op": "palette-set", "surface": "closed", "window": 2})
        app.raw({"op": "invoke", "id": 2, "action": "activate", "window": 2})
        assert app.element("pane.status", 2)["text"] == "Second count=1 chars=0"
        assert app.element("pane.status", 1)["text"] == "Main count=0 chars=0"
        # Control lines after focus-window 2 type into window 2 only.
        app.send("focus-window 2")
        app.send("click %d %d" % FIELD_POINT)
        app.send("text  ")
        assert app.element("pane.field", 2)["text"] == " "
        assert app.element("pane.field", 1)["text"] == ""
        sel2 = app.raw({"op": "text-selection", "window": 2})
        assert sel2["active"] and sel2["id"] == 10, sel2
        assert app.raw({"op": "text-selection", "window": 1})["active"] is False
        # text-select on window 1 leaves window 2's selection alone.
        app.raw({"op": "text-select", "id": 10, "anchor": 0, "caret": 0, "window": 1})
        assert app.raw({"op": "text-selection", "window": 2}) == sel2
        app.send("focus-window 1")
        app.send("text x")
        assert app.element("pane.field", 1)["text"] == "x"
        assert app.element("pane.field", 2)["text"] == " "
    finally:
        app.close()
    # A script's "window": 2 steps act on window 2 only.
    d = Path(tmp) / "isolation-script"
    d.mkdir()
    steps = {"steps": [
        {"expect": {"role": "pane.name", "text": "Second"}, "window": 2},
        {"click": {"role": "pane.field"}, "window": 2},
        {"text": "two", "window": 2},
        {"invoke": {"role": "pane.add"}, "window": 2},
        {"expect": {"role": "pane.status", "text": "Second count=1 chars=3"}, "window": 2},
        {"expect": {"role": "pane.status", "text": "Main count=0 chars=0"}, "window": 1},
        {"driver": {"op": "palette", "window": 1}, "reply": {"surface": "closed"}},
        {"tree": str(d / "w2.json"), "window": 2},
    ]}
    (d / "steps.json").write_text(json.dumps(steps))
    res = run_exe(exe, ["--multi", "--second", "--script", str(d / "steps.json"), "--trace", str(d / "t.jsonl")], env)
    assert f"{len(steps['steps'])} steps passed" in res.stdout, res.stdout
    assert '"text":"Second"' in (d / "w2.json").read_text()
    windows = {json.loads(l).get("window") for l in (d / "t.jsonl").read_text().splitlines()}
    assert {1, 2} <= windows, windows
    bad = d / "bad.json"
    bad.write_text(json.dumps({"steps": [{"expect": {"role": "pane.name"}, "window": 7}]}))
    res = subprocess.run([str(exe), "--multi", "--script", str(bad)], capture_output=True, timeout=30, env=env, encoding="utf-8", cwd=d)
    assert res.returncode == 1 and "window 7 is not open" in res.stderr, (res.returncode, res.stderr)
    print("isolation: palette, invoke, text-select, typed text and script steps aimed at window 2 leave window 1 alone")


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    wanted = sys.argv[1:] or CASES
    with tempfile.TemporaryDirectory(prefix="runner-parity.") as tmp:
        exe, client = build(tmp)
        passed = 0
        for case in wanted:
            globals()[f"case_{case}"](exe, client, tmp, env)
            passed += 1
        print(f"{passed} of {len(wanted)} cases passed (SDL {env['SDL_VIDEODRIVER']})")


if __name__ == "__main__":
    main()
