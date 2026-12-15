#!/usr/bin/env python3
"""Separate-process tests for the dagda CLI (#148, docs/cli.md).

Builds tools/dagda, examples/counter, examples/multiline-text and
examples/dagda-client with the pinned compiler, then drives real app
processes only through `dagda` subprocesses and their JSON:

- the #148 done-when flow: start counter with --driver, wait for it, find
  the button by role, invoke it, read the value;
- list, target selection (--app, --pid, --window, --latest, --socket) and
  ambiguity; element selection and ambiguity; bounded --wait;
- inspect (--tree), capture, invoke, edit (commit, stale revision), input
  (click, text, key) handled before the command returns;
- stable error JSON and exit codes (0 ok, 1 failed, 2 bad arguments,
  3 cancelled), including may_have_applied against a fake app that hangs,
  drops the connection or refuses;
- v0.5.0 auth: token files only, Unauthorized and Permission_Denied, the
  token never printed; the registry directory's safety checks and stale
  record cleanup; dagda-client still working on a --driver socket;
- pointer selectors aim at the painted rectangle (tree "drawn") and refuse
  clipped or covered targets without sending anything;
- full-width u64 object IDs (menu titles count down from max(u64)) round-trip
  exactly, matching dagda-client, and select by --id, role and text;
- dagda doctor's shape, and its display check really initialising SDL video
  (dummy and offscreen pass, an unknown backend fails with a fix).

Run from the repository root:  python3 tests/cli/cli_test.py
Every app runs with SDL_VIDEODRIVER=dummy and a private DAGDA_RUNTIME_DIR.
On Windows (set ODIN to the pinned odin.exe) the POSIX-only cases are
skipped: signals, file modes, a clean SIGTERM exit, and the fake apps
(Python has no AF_UNIX there).
"""

import json
import os
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
POSIX = os.name != "nt"
HAS_AF_UNIX = hasattr(socket, "AF_UNIX")
EXE = ".exe" if os.name == "nt" else ""
BUILD = ROOT / "build" / "cli-test"

failures = []


def check(name, cond, detail=""):
    if cond:
        print(f"PASS {name}")
    else:
        print(f"FAIL {name} {detail}")
        failures.append(name)


def build(pkg, out):
    cmd = [ODIN, "build", pkg, "-collection:dagda=.", f"-out:{out}"]
    if ODIN.endswith(".sh"):
        cmd = ["bash"] + cmd
    subprocess.run(cmd, cwd=ROOT, check=True)


class Env:
    def __init__(self):
        # Short: socket paths live here, and AF_UNIX allows ~104 bytes
        # (macOS runners' TMPDIR alone is ~50). Private (0700) either way.
        self.tmp = Path(tempfile.mkdtemp(prefix="dct.", dir="/tmp" if POSIX else None))
        self.rt = self.tmp / "rt"
        self.rt.mkdir(mode=0o700)
        os.chmod(self.rt, 0o700)
        self.env = dict(os.environ)
        self.env["DAGDA_RUNTIME_DIR"] = str(self.rt)
        self.env["SDL_VIDEODRIVER"] = "dummy"
        self.env.pop("DAGDA_TOKEN_FILE", None)
        self.apps = []

    def start(self, exe, *args, env=None):
        p = subprocess.Popen([str(BUILD / (exe + EXE)), *args], cwd=ROOT, env=env or self.env,
                             stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        self.apps.append(p)
        return p

    def dagda(self, *args, env=None, timeout=30):
        p = subprocess.run([str(BUILD / ("dagda" + EXE)), *args], cwd=ROOT, env=env or self.env,
                           capture_output=True, encoding="utf-8", timeout=timeout)
        out = None
        if "--json" in args:
            lines = p.stdout.splitlines()
            assert len(lines) == 1, f"--json must print one line, got {p.stdout!r} {p.stderr!r}"
            out = json.loads(lines[0])
        return p.returncode, out, p

    def stop_all(self):
        for p in self.apps:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(10)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
        self.apps = []


def error_of(out):
    return out["error"] if out and not out["ok"] else {}


def test_done_when(e: Env):
    rc, out, _ = e.dagda("inspect", "--app", "counter", "--json")
    check("no app: exit 1", rc == 1)
    check("no app: No_App/discover", error_of(out).get("code") == "No_App" and error_of(out).get("phase") == "discover", out)
    check("no app: may_have_applied false", error_of(out).get("may_have_applied") is False)

    app = e.start("counter", "--driver")
    rc, out, _ = e.dagda("wait", "--app", "counter", "--wait", "15", "--json")
    check("wait: app up", rc == 0 and out["ok"] and out["app"]["pid"] == app.pid, out)
    rc, out, _ = e.dagda("inspect", "--app", "counter", "--role", "counter.increment", "--json")
    els = out["result"]["elements"] if rc == 0 else []
    check("inspect by role finds the button", len(els) == 1 and els[0]["kind"] == "button" and "activate" in els[0]["actions"], out)
    rc, out, _ = e.dagda("invoke", "--app", "counter", "--role", "counter.increment", "--json")
    check("invoke: ok", rc == 0 and out["result"]["reply"]["ok"] is True and out["result"]["action"] == "activate", out)
    rc, out, _ = e.dagda("inspect", "--app", "counter", "--role", "counter.value", "--json")
    check("done-when: value is 1", rc == 0 and out["result"]["elements"][0]["text"] == "1", out)
    return app


def test_targets(e: Env, first):
    rc, out, _ = e.dagda("list", "--json")
    apps = out["result"]["apps"]
    check("list: one app with pid, app, socket, windows",
          rc == 0 and len(apps) == 1 and apps[0]["pid"] == first.pid and apps[0]["app"] == "counter"
          and apps[0]["windows"][0]["width"] > 0 and apps[0]["socket"].endswith(".sock"), out)
    rec = e.rt / f"{first.pid}.json"
    if POSIX:
        check("registry record is 0600", stat.S_IMODE(rec.stat().st_mode) == 0o600)

    second = e.start("counter", "--driver")
    e.dagda("wait", "--pid", str(second.pid), "--wait", "15")
    rc, out, _ = e.dagda("inspect", "--app", "counter", "--json")
    err = error_of(out)
    check("two apps: Ambiguous_App with candidates", rc == 1 and err.get("code") == "Ambiguous_App"
          and sorted(c["pid"] for c in err["candidates"]) == sorted([first.pid, second.pid]), out)
    rc, out, _ = e.dagda("inspect", "--app", "counter", "--latest", "--json")
    check("--latest picks the newer", rc == 0 and out["app"]["pid"] == second.pid, out)
    rc, out, _ = e.dagda("inspect", "--pid", str(first.pid), "--json")
    check("--pid picks one", rc == 0 and out["app"]["pid"] == first.pid, out)
    rc, out, _ = e.dagda("inspect", "--window", "Counter", "--latest", "--json")
    check("--window matches the title", rc == 0 and out["app"]["pid"] == second.pid, out)
    rc, out, _ = e.dagda("inspect", "--socket", str(e.rt / f"{second.pid}.sock"), "--json")
    check("--socket bypasses the registry", rc == 0 and out["app"]["pid"] == second.pid and out["app"]["app"] == "counter", out)
    rc, out, _ = e.dagda("list", "--app", "nothing", "--json")
    check("list filters", rc == 0 and out["result"]["apps"] == [], out)

    # A killed app leaves its record; readers drop it.
    second.kill()
    second.wait()
    rc, out, _ = e.dagda("list", "--json")
    check("killed app is not listed", rc == 0 and [a["pid"] for a in out["result"]["apps"]] == [first.pid], out)
    check("killed app's record removed", not (e.rt / f"{second.pid}.json").exists())

    # A clean exit removes the record itself (SIGTERM is a clean exit; on
    # Windows terminate() is TerminateProcess, covered by the killed case).
    if not POSIX:
        return test_targets_client(e, first)
    third = e.start("counter", "--driver")
    e.dagda("wait", "--pid", str(third.pid), "--wait", "15")
    third.send_signal(signal.SIGTERM)
    check("app exits 0", third.wait(10) == 0)
    check("clean exit removes record and socket", not (e.rt / f"{third.pid}.json").exists() and not (e.rt / f"{third.pid}.sock").exists())

    test_targets_client(e, first)


def test_targets_client(e: Env, first):
    # dagda-client is unchanged and works on a --driver socket.
    p = subprocess.run([str(BUILD / ("dagda-client" + EXE)), str(e.rt / f"{first.pid}.sock"), "inspect", "counter.value"],
                       capture_output=True, encoding="utf-8", timeout=10)
    check("dagda-client still works", p.returncode == 0 and '"role":"counter.value"' in p.stdout, p.stdout + p.stderr)


def test_commands(e: Env, counter):
    pid = ["--pid", str(counter.pid)]
    rc, out, _ = e.dagda("inspect", *pid, "--tree", "--json")
    els = out["result"]["elements"]
    check("inspect --tree has drawn", rc == 0 and all("drawn" in el for el in els), out)
    rc, out, _ = e.dagda("inspect", *pid, "--id", "2", "--json")
    check("--id selects", rc == 0 and [el["role"] for el in out["result"]["elements"]] == ["counter.increment"], out)

    png = e.tmp / "value.png"
    rc, out, _ = e.dagda("capture", *pid, "--role", "counter.value", "--out", str(png), "--json")
    data = png.read_bytes() if png.exists() else b""
    check("capture writes the element PNG", rc == 0 and data[:8] == b"\x89PNG\r\n\x1a\n" and out["result"]["id"] == 1 and "data" not in out["result"], out)
    rc, out, _ = e.dagda("capture", *pid, "--out", str(e.tmp / "missing-dir" / "x.png"), "--json")
    check("capture: Write_Failed/output", rc == 1 and error_of(out).get("code") == "Write_Failed" and error_of(out).get("phase") == "output", out)

    before = int(e.dagda("inspect", *pid, "--role", "counter.value", "--json")[1]["result"]["elements"][0]["text"])
    rc, out, _ = e.dagda("input", "click", *pid, "--role", "counter.increment", "--json")
    check("input click: handled", rc == 0 and out["result"]["seq"] >= 1 and out["result"]["id"] == 2, out)
    rc, out, _ = e.dagda("inspect", *pid, "--role", "counter.value", "--json")
    check("input click took effect before returning", out["result"]["elements"][0]["text"] == str(before + 1), out)
    b = e.dagda("inspect", *pid, "--role", "counter.increment", "--json")[1]["result"]["elements"][0]["bounds"]
    bx, by = b["x"] + b["width"] / 2, b["y"] + b["height"] / 2
    rc, out, _ = e.dagda("input", "click", *pid, "--x", str(bx), "--y", str(by), "--json")
    rc2, out2, _ = e.dagda("wait", *pid, "--role", "counter.value", "--text-is", str(before + 2), "--json")
    check("input click by coordinates", rc == 0 and rc2 == 0, (out, out2))
    # Modified clicks (#259): the app reads the names; a bad one queues nothing.
    rc, out, _ = e.dagda("input", "click", *pid, "--role", "counter.increment", "--modifiers", "ctrl+shift", "--json")
    rc2, out2, _ = e.dagda("wait", *pid, "--role", "counter.value", "--text-is", str(before + 3), "--json")
    check("input click --modifiers", rc == 0 and rc2 == 0 and out["result"].get("modifiers") == "ctrl+shift", (out, out2))
    rc, out, _ = e.dagda("input", "click", *pid, "--role", "counter.increment", "--modifiers", "hyper", "--json")
    check("input click --modifiers hyper: Malformed_Request", rc == 1 and error_of(out).get("app_error") == "Malformed_Request", out)
    rc, out, _ = e.dagda("inspect", *pid, "--role", "counter.value", "--json")
    check("a refused modified click queued nothing", out["result"]["elements"][0]["text"] == str(before + 3), out)
    rc, out, _ = e.dagda("input", "key", "enter", *pid, "--modifiers", "ctrl", "--json")
    check("--modifiers on a key: Bad_Arguments", rc != 0 and error_of(out).get("code") == "Bad_Arguments", out)

    rc, out, _ = e.dagda("wait", *pid, "--role", "counter.value", "--text-is", "999", "--wait", "0.5", "--json")
    check("wait --text-is times out with No_Element", rc == 1 and error_of(out).get("code") == "No_Element", out)
    rc, out, _ = e.dagda("invoke", *pid, "--role", "counter.increment", "--action", "explode", "--json")
    err = error_of(out)
    check("app refusal: App_Error, app_error, not applied", rc == 1 and err.get("code") == "App_Error"
          and err.get("app_error") == "Unknown_Action" and err.get("may_have_applied") is False, out)
    rc, out, _ = e.dagda("input", "key", "no-such-key", *pid, "--json")
    check("unknown key refused", rc == 1 and error_of(out).get("app_error") == "Unknown_Key", out)
    rc, out, _ = e.dagda("invoke", *pid, "--role", "counter.nothing", "--json")
    check("missing element: No_Element/resolve", rc == 1 and error_of(out).get("phase") == "resolve", out)


def test_text(e: Env):
    app = e.start("multiline-text", "--driver")
    rc, _, _ = e.dagda("wait", "--pid", str(app.pid), "--role", "note.title", "--wait", "15")
    pid = ["--pid", str(app.pid)]
    rc, out, _ = e.dagda("edit", *pid, "--role", "note.title", "--set-text", "Hello", "--json")
    check("edit commit", rc == 0 and out["result"]["reply"]["ok"] is True, out)
    rc, out, _ = e.dagda("inspect", *pid, "--role", "note.title", "--json")
    check("edit took effect", out["result"]["elements"][0]["text"] == "Hello", out)
    rc, out, _ = e.dagda("edit", *pid, "--role", "note.title", "--set-text", "Nope", "--revision", "0", "--json")
    err = error_of(out)
    check("stale revision refused, not applied", rc == 1 and err.get("code") == "App_Error" and err.get("may_have_applied") is False, out)
    rc, out, _ = e.dagda("edit", *pid, "--role", "note.title", "--rect", "0", "0", "1", "1", "--json")
    check("edit with no such argument kind: No_Edit", rc == 1 and error_of(out).get("code") == "No_Edit", out)

    rc1, _, _ = e.dagda("input", "click", *pid, "--role", "note.title", "--json")
    e.dagda("input", "key", "end", *pid)
    rc2, out, _ = e.dagda("input", "text", " world", *pid, "--json")
    rc3, out3, _ = e.dagda("inspect", *pid, "--role", "note.title", "--json")
    check("input text typed into the field", rc1 == 0 and rc2 == 0 and out3["result"]["elements"][0]["text"] == "Hello world", out3)
    e.dagda("input", "key", "backspace", *pid)
    rc, out, _ = e.dagda("inspect", *pid, "--role", "note.title", "--json")
    check("input key handled", out["result"]["elements"][0]["text"] == "Hello worl", out)
    app.terminate()
    app.wait(10)


def test_auth(e: Env):
    token = e.tmp / "token"
    app = e.start("counter", "--driver", "--auth-token-file", str(token))
    for _ in range(150):
        if token.exists() and (e.rt / f"{app.pid}.json").exists():
            break
        time.sleep(0.1)
    secret = token.read_text().strip()
    rc, out, _ = e.dagda("list", "--pid", str(app.pid), "--json")
    check("auth app listed with auth true", rc == 0 and out["result"]["apps"][0]["auth"] is True, out)
    rec = (e.rt / f"{app.pid}.json").read_text()
    check("registry record holds no token", secret not in rec and str(token) not in rec)
    rc, out, p = e.dagda("inspect", "--pid", str(app.pid), "--json")
    check("no token: Unauthorized/auth, exit 1", rc == 1 and error_of(out).get("code") == "Unauthorized" and error_of(out).get("phase") == "auth", out)
    rc, out, p1 = e.dagda("inspect", "--pid", str(app.pid), "--token-file", str(token), "--json")
    check("token file: inspect ok", rc == 0 and out["ok"], out)
    env = dict(e.env, DAGDA_TOKEN_FILE=str(token))
    rc, out, p2 = e.dagda("invoke", "--pid", str(app.pid), "--role", "counter.increment", "--json", env=env)
    check("inspect-only token: invoke Permission_Denied", rc == 1 and error_of(out).get("code") == "Permission_Denied"
          and error_of(out).get("may_have_applied") is False, out)
    rc, out, p3 = e.dagda("input", "click", "--pid", str(app.pid), "--role", "counter.increment", "--json", env=env)
    check("inspect-only token: input Permission_Denied", rc == 1 and error_of(out).get("code") == "Permission_Denied", out)
    bad = e.tmp / "bad-token"
    bad.write_text("not-the-token\n")
    rc, out, _ = e.dagda("inspect", "--pid", str(app.pid), "--token-file", str(bad), "--json")
    check("wrong token: Unauthorized", rc == 1 and error_of(out).get("code") == "Unauthorized", out)
    printed = "".join(x.stdout + x.stderr for x in (p, p1, p2, p3))
    check("token never printed", secret not in printed)
    app.terminate()
    app.wait(10)


class FakeApp:
    """A driver socket that answers about/inspect but misbehaves on mutation."""

    def __init__(self, path, mode, extra_elements=0, input_reply=None, about_extra=None):
        assert len(str(path).encode()) < 100, f"socket path too long for AF_UNIX: {path}"
        self.mode = mode
        self.input_reply = input_reply
        self.about_extra = about_extra if about_extra is not None else {"input_queued": 1, "input_done": 0}
        self.extra = [{"id": 1000 + i, "role": "fake.filler", "kind": "label", "text": "x" * 64,
                       "bounds": {"x": 0, "y": 0, "width": 1, "height": 1}, "actions": []} for i in range(extra_elements)]
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(str(path))
        self.sock.listen(4)
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.client, args=(conn,), daemon=True).start()

    def client(self, conn):
        try:
            self.converse(conn)
        except (OSError, ValueError):
            pass  # the CLI hung up (timeouts, cancellations): expected here

    def converse(self, conn):
        f = conn.makefile("rwb")
        for raw in f:
            req = json.loads(raw)
            op = req["op"]
            if op == "about":
                reply = {"ok": True, "pid": 1, "app": "fake", "title": "Fake", "windows": [], **self.about_extra}
            elif op == "inspect":
                reply = {"ok": True, "elements": [{"id": 5, "role": "fake.button", "kind": "button", "text": "Go",
                                                   "bounds": {"x": 0, "y": 0, "width": 10, "height": 10}, "actions": ["activate"]}] + self.extra}
            elif self.mode == "hang":
                continue
            elif self.mode == "close":
                conn.close()
                return
            elif op == "input":
                reply = self.input_reply if self.input_reply is not None else {"ok": True, "kind": req["kind"], "seq": 1}
            else:
                reply = {"ok": False, "error": "Unknown_Action"}
            f.write((json.dumps(reply) + "\n").encode())
            f.flush()

    def close(self):
        self.sock.close()


def test_may_have_applied(e: Env):
    if not HAS_AF_UNIX:
        print("SKIP fake-app cases: no AF_UNIX in this Python")
        return
    for mode, code in (("hang", "Timeout"), ("close", "Connection_Lost"), ("refuse", "App_Error")):
        path = e.tmp / f"fake-{mode}.sock"
        fake = FakeApp(path, mode)
        rc, out, _ = e.dagda("invoke", "--socket", str(path), "--role", "fake.button", "--timeout", "1", "--json")
        err = error_of(out)
        sent_unknown = mode != "refuse"
        check(f"fake {mode}: {code}, may_have_applied={sent_unknown}", rc == 1 and err.get("code") == code
              and err.get("may_have_applied") is sent_unknown, out)
        rc, out, _ = e.dagda("inspect", "--socket", str(path), "--timeout", "1", "--json")
        check(f"fake {mode}: reads still work", rc == 0, out)
        fake.close()
    # Input queued but never reported handled.
    path = e.tmp / "fake-input.sock"
    fake = FakeApp(path, "refuse")
    rc, out, _ = e.dagda("input", "key", "enter", "--socket", str(path), "--timeout", "1", "--json")
    err = error_of(out)
    check("input not handled in time: Timeout, may_have_applied", rc == 1 and err.get("code") == "Timeout" and err.get("may_have_applied") is True, out)
    fake.close()
    # Acknowledgement missing or refused: never reported as handled.
    cases = (
        ("no seq", {"ok": True, "kind": "key"}, None),
        ("seq 0", {"ok": True, "kind": "key", "seq": 0}, None),
        ("marker not queued", {"ok": True, "kind": "key", "seq": 1, "tracked": False}, {"input_queued": 1, "input_done": 1}),
        ("no input_done", {"ok": True, "kind": "key", "seq": 1}, {"input_queued": 1}),
    )
    for i, (name, input_reply, about) in enumerate(cases):
        path = e.tmp / f"ack{i}.sock"
        fake = FakeApp(path, "refuse", input_reply=input_reply, about_extra=about)
        rc, out, _ = e.dagda("input", "key", "enter", "--socket", str(path), "--timeout", "1", "--json")
        err = error_of(out)
        check(f"input {name}: Unconfirmed, may_have_applied", rc == 1 and err.get("code") == "Unconfirmed"
              and err.get("may_have_applied") is True, out)
        fake.close()
    # Success needs input_done to reach this input's seq.
    path = e.tmp / "ack-late.sock"
    fake = FakeApp(path, "refuse", input_reply={"ok": True, "kind": "key", "seq": 3, "tracked": True},
                   about_extra={"input_queued": 3, "input_done": 2})
    rc, out, _ = e.dagda("input", "key", "enter", "--socket", str(path), "--timeout", "1", "--json")
    check("input: an earlier seq handled is not this one", rc == 1 and error_of(out).get("code") == "Timeout", out)
    fake.close()
    fake = FakeApp(e.tmp / "ack-ok.sock", "refuse", input_reply={"ok": True, "kind": "key", "seq": 3, "tracked": True},
                   about_extra={"input_queued": 3, "input_done": 3})
    rc, out, _ = e.dagda("input", "key", "enter", "--socket", str(e.tmp / "ack-ok.sock"), "--timeout", "1", "--json")
    check("input: handled once input_done reaches seq", rc == 0 and out["result"]["seq"] == 3, out)
    fake.close()


def test_bounded_wait_memory(e: Env):
    """A long element --wait against a large inspect reply must not grow per retry."""
    if not hasattr(os, "wait4") or not HAS_AF_UNIX:
        print("SKIP bounded wait memory: needs wait4 and AF_UNIX")
        return
    path = e.tmp / "fake-big.sock"
    fake = FakeApp(path, "refuse", extra_elements=8000)  # ~1.4 MB per inspect reply
    p = subprocess.Popen([str(BUILD / ("dagda" + EXE)), "wait", "--socket", str(path), "--role", "never",
                          "--wait", "6", "--json"], cwd=ROOT, env=e.env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    _, status, usage = os.wait4(p.pid, 0)
    out = json.loads(p.stdout.read())
    fake.close()
    rss_mb = usage.ru_maxrss / (1024 * 1024 if sys.platform == "darwin" else 1024)
    check("long element wait: No_Element after the deadline", error_of(out).get("code") == "No_Element", out)
    # Unbounded, ~30 retries keep every reply and its parse (hundreds of MB).
    check(f"long element wait: memory bounded ({rss_mb:.0f} MB peak)", rss_mb < 80, rss_mb)


def test_arguments_and_cancel(e: Env):
    for args in (["frob"], ["invoke", "--app", "x"], ["inspect", "--wait", "-1"], ["inspect", "--socket", "a", "--pid", "1"],
                 ["edit", "--role", "r"], ["input", "click", "--role", "r", "--x", "1", "--y", "1"], ["inspect", "--bogus"]):
        rc, out, _ = e.dagda(*args, "--json")
        check(f"bad arguments {args}: exit 2", rc == 2 and error_of(out).get("code") == "Bad_Arguments", out)
    rc, _, p = e.dagda()
    check("no arguments: usage, exit 2", rc == 2 and "usage" in p.stderr)

    if POSIX:
        p = subprocess.Popen([str(BUILD / ("dagda" + EXE)), "wait", "--app", "never", "--wait", "30", "--json"],
                             cwd=ROOT, env=e.env, stdout=subprocess.PIPE, encoding="utf-8")
        time.sleep(0.5)
        p.send_signal(signal.SIGINT)
        stdout, _ = p.communicate(timeout=10)
        out = json.loads(stdout)
        check("SIGINT: exit 3, Cancelled", p.returncode == 3 and error_of(out).get("code") == "Cancelled", stdout)

    start = time.monotonic()
    rc, out, _ = e.dagda("wait", "--app", "never", "--wait", "1", "--json")
    took = time.monotonic() - start
    check("--wait is bounded", rc == 1 and error_of(out).get("code") == "No_App" and 0.9 <= took < 5, took)


def test_registry_safety(e: Env):
    if not POSIX:
        print("SKIP registry directory modes: POSIX only")
        return
    loose = e.tmp / "loose"
    loose.mkdir()
    os.chmod(loose, 0o755)
    env = dict(e.env, DAGDA_RUNTIME_DIR=str(loose))
    app = e.start("counter", "--driver", env=env)
    check("--driver refuses a group/world-accessible runtime dir", app.wait(15) == 1)
    sock = e.tmp / "plain.sock"
    app = e.start("counter", "--socket", str(sock), env=env)
    for _ in range(150):
        if sock.exists():
            break
        time.sleep(0.1)
    rc, out, _ = e.dagda("list", "--json", env=env)
    check("unsafe dir: app runs unregistered", app.poll() is None and rc == 0 and out["result"]["apps"] == [], out)
    check("unsafe dir: no record written", list(loose.glob("*.json")) == [])
    rc, out, _ = e.dagda("inspect", "--socket", str(sock), "--json", env=env)
    check("unregistered app still reachable by --socket", rc == 0, out)
    app.terminate()
    app.wait(10)


def test_wide_ids(e: Env):
    app = e.start("wide-ids", "--driver")
    pid = ["--pid", str(app.pid)]
    rc, _, _ = e.dagda("wait", *pid, "--role", "wide.bump", "--wait", "15")
    sock = str(e.rt / f"{app.pid}.sock")
    legacy = json.loads(subprocess.run([str(BUILD / ("dagda-client" + EXE)), sock, "inspect"],
                                       capture_output=True, encoding="utf-8", timeout=10).stdout)
    rc, out, p = e.dagda("inspect", *pid, "--json")
    ours = out["result"]["elements"]
    check("u64 IDs: inspect elements equal dagda-client's exactly", rc == 0 and ours == legacy["elements"], (ours, legacy))
    title = [el for el in ours if el["role"] == "menu.title"]
    check("u64 IDs: menu title above max(i64)", len(title) == 1 and title[0]["id"] > 2**63, title)
    check("u64 IDs: raw text carries the full ID", str(0x8000_0000_0000_0007) in p.stdout)
    rc, out, _ = e.dagda("inspect", *pid, "--id", str(title[0]["id"]), "--json")
    check("--id selects a full-width ID", rc == 0 and out["result"]["elements"][0]["role"] == "menu.title", out)
    rc, out, _ = e.dagda("invoke", *pid, "--id", str(0x8000_0000_0000_0007), "--json")
    check("invoke by full-width --id", rc == 0 and out["result"]["id"] == 0x8000_0000_0000_0007, out)
    rc1, _, _ = e.dagda("input", "click", *pid, "--role", "menu.title", "--text", "Edit", "--json")
    rc2, out, _ = e.dagda("input", "click", *pid, "--role", "wide.add_ten", "--wait", "3", "--json")
    check("menu opened by title text, command clicked", rc1 == 0 and rc2 == 0 and out["result"]["id"] == 0xffff_ffff_ffff_fff1, out)
    rc, out, _ = e.dagda("inspect", *pid, "--role", "wide.count", "--json")
    check("menu command and bump each ran once", out["result"]["elements"][0]["text"] == "11", out)
    rc, out, _ = e.dagda("inspect", *pid, "--id", str(2**64), "--json")
    check("--id beyond u64: Bad_Arguments", rc == 2, out)
    app.terminate()
    app.wait(10)


def test_pointer_targeting(e: Env):
    """Pointer selectors aim at what is painted and refuse what a press would miss."""
    app = e.start("clipped", "--driver")
    pid = ["--pid", str(app.pid)]
    e.dagda("wait", *pid, "--role", "clip.count", "--wait", "15")

    def count():
        return e.dagda("inspect", *pid, "--role", "clip.count", "--json")[1]["result"]["elements"][0]["text"]

    rc, out, _ = e.dagda("input", "click", *pid, "--role", "clip.edge", "--json")
    check("partially clipped: click lands in the painted part", rc == 0 and 150 <= out["result"]["y"] < 180, out)
    check("partially clipped: activated once", count() == "edge=1 off=0 under=0 over=0", count())
    rc, out, _ = e.dagda("input", "click", *pid, "--role", "clip.off", "--json")
    err = error_of(out)
    check("fully clipped: Not_Visible, nothing sent", rc == 1 and err.get("code") == "Not_Visible"
          and err.get("phase") == "resolve" and err.get("may_have_applied") is False, out)
    rc, out, _ = e.dagda("input", "click", *pid, "--role", "clip.under", "--json")
    err = error_of(out)
    check("covered: Covered, nothing sent", rc == 1 and err.get("code") == "Covered" and err.get("may_have_applied") is False, out)
    check("refused clicks activated nothing", count() == "edge=1 off=0 under=0 over=0", count())
    rc, out, _ = e.dagda("input", "click", *pid, "--role", "clip.over", "--json")
    check("the covering element is clickable", rc == 0 and count() == "edge=1 off=0 under=0 over=1", out)
    rc, _, _ = e.dagda("invoke", *pid, "--role", "clip.off", "--json")
    check("invoke still reaches a clipped element", rc == 0 and count() == "edge=1 off=1 under=0 over=1", count())
    tree = e.dagda("inspect", *pid, "--role", "clip.over", "--tree", "--json")[1]["result"]["elements"][0]["drawn"]
    ox, oy = tree["x"] + tree["width"] / 2, tree["y"] + tree["height"] / 2
    rc, out, _ = e.dagda("input", "click", *pid, "--x", str(ox), "--y", str(oy), "--json")
    check("explicit --x/--y is sent as given", rc == 0 and out["result"]["x"] == ox and out["result"]["y"] == oy
          and count() == "edge=1 off=1 under=0 over=2", (out, count()))
    app.terminate()
    app.wait(10)


def doctor_display(e: Env, env):
    rc, out, _ = e.dagda("doctor", "--json", env=env)
    checks = (out.get("result") or {}).get("checks", [])
    return rc, out, next((c for c in checks if c["name"] == "display"), {})


def test_doctor(e: Env):
    rc, out, _ = e.dagda("doctor", "--json")
    checks = (out.get("result") or {}).get("checks", [])
    names = [c["name"] for c in checks]
    check("doctor reports every check", names == ["compiler", "sdl3", "freetype", "font", "display", "runtime_dir"], out)
    check("doctor checks carry ok/required/detail/fix", all({"ok", "required", "detail", "fix"} <= set(c) for c in checks))
    required_ok = all(c["ok"] for c in checks if c["required"])
    check("doctor exit matches required checks", (rc == 0) == required_ok and (rc in (0, 1)), out)
    env = dict(e.env, DAGDA_FONT=str(e.tmp / "no-such-font.ttf"))
    rc, out, _ = e.dagda("doctor", "--json", env=env)
    font = [c for c in out["result"]["checks"] if c["name"] == "font"][0]
    check("doctor: a failed check fails with its fix", rc == 1 and error_of(out).get("code") == "Doctor_Failed"
          and not font["ok"] and font["fix"], out)

    # display really initialises SDL video with the configured backend.
    for backend in ("dummy", "offscreen"):
        rc, out, d = doctor_display(e, dict(e.env, SDL_VIDEODRIVER=backend))
        check(f"doctor display: {backend} initialises", d.get("ok") is True and backend in d.get("detail", ""), d)
    rc, out, d = doctor_display(e, dict(e.env, SDL_VIDEODRIVER="dagda-no-such-video-driver"))
    check("doctor display: unknown backend is a required failure", rc == 1 and error_of(out).get("code") == "Doctor_Failed"
          and d.get("ok") is False and d.get("required") is True, d)
    check("doctor display: its fix names usable backends", "dummy" in d.get("fix", "") and "SDL_VIDEODRIVER" in d.get("fix", ""), d)
    if sys.platform.startswith("linux"):
        env = {k: v for k, v in e.env.items() if k not in ("SDL_VIDEODRIVER", "DISPLAY", "WAYLAND_DISPLAY")}
        rc, out, d = doctor_display(e, env)
        check("doctor display: headless without a setting warns, with the fix", d.get("ok") is False and d.get("required") is False
              and "SDL_VIDEODRIVER=dummy" in d.get("fix", ""), d)


def test_inline_links(e: Env):
    app = e.start("inline-links", "--driver")
    pid = ["--pid", str(app.pid)]
    rc, out, _ = e.dagda("wait", *pid, "--id", "101", "--wait", "15", "--json")
    check("inline-links wait --id 101 matches link",
          rc == 0 and out["result"]["element"]["id"] == 101 and out["result"]["element"]["text"] == "Docs", out)

    rc, out, _ = e.dagda("inspect", *pid, "--role", "msg.link.docs", "--json")
    els = out["result"]["elements"] if rc == 0 else []
    check("inline-links inspect --role matches link itself",
          rc == 0 and len(els) == 1 and els[0]["id"] == 101 and els[0]["kind"] == "link" and len(els[0].get("rects", [])) >= 1, out)

    rc, out, _ = e.dagda("invoke", *pid, "--id", "101", "--json")
    check("inline-links invoke --id 101", rc == 0 and out["result"]["id"] == 101 and out["result"]["reply"]["ok"] is True, out)
    st = e.dagda("inspect", *pid, "--role", "app.status", "--json")[1]["result"]["elements"][0]["text"]
    check("inline-links status updated after --id invoke", "docs https://dagda.dev (1)" in st, st)

    rc, out, _ = e.dagda("invoke", *pid, "--role", "msg.link.docs", "--json")
    check("inline-links invoke --role msg.link.docs", rc == 0 and out["result"]["id"] == 101, out)
    st = e.dagda("inspect", *pid, "--role", "app.status", "--json")[1]["result"]["elements"][0]["text"]
    check("inline-links status updated after --role invoke", "docs https://dagda.dev (2)" in st, st)

    rc, out, _ = e.dagda("invoke", *pid, "--text", "Docs", "--json")
    check("inline-links invoke --text Docs", rc == 0 and out["result"]["id"] == 101, out)
    st = e.dagda("inspect", *pid, "--role", "app.status", "--json")[1]["result"]["elements"][0]["text"]
    check("inline-links status updated after --text invoke", "docs https://dagda.dev (3)" in st, st)

    rc, out, _ = e.dagda("invoke", *pid, "--role", "msg.mention.alice", "--json")
    check("inline-links invoke --role msg.mention.alice", rc == 0 and out["result"]["id"] == 102, out)
    st = e.dagda("inspect", *pid, "--role", "app.status", "--json")[1]["result"]["elements"][0]["text"]
    check("inline-links status updated after mention invoke", "@alice (1)" in st, st)

    rc, out, _ = e.dagda("input", "click", *pid, "--role", "msg.link.docs", "--json")
    check("inline-links input click --role msg.link.docs", rc == 0 and out["result"]["id"] == 101, out)
    st = e.dagda("inspect", *pid, "--role", "app.status", "--json")[1]["result"]["elements"][0]["text"]
    check("inline-links status updated after input click", "docs https://dagda.dev (4)" in st, st)

    app.terminate()
    app.wait(10)


def main():
    BUILD.mkdir(parents=True, exist_ok=True)
    for pkg, name in (("tools/dagda", "dagda"), ("examples/counter", "counter"),
                      ("examples/multiline-text", "multiline-text"), ("examples/dagda-client", "dagda-client"),
                      ("examples/inline-links", "inline-links"),
                      ("tests/cli/wide-ids", "wide-ids"), ("tests/cli/clipped", "clipped")):
        build(pkg, BUILD / (name + EXE))
    e = Env()
    try:
        counter = test_done_when(e)
        test_targets(e, counter)
        test_commands(e, counter)
        test_text(e)
        test_auth(e)
        test_may_have_applied(e)
        test_bounded_wait_memory(e)
        test_arguments_and_cancel(e)
        test_registry_safety(e)
        test_wide_ids(e)
        test_pointer_targeting(e)
        test_inline_links(e)
        test_doctor(e)
    finally:
        e.stop_all()
        shutil.rmtree(e.tmp, ignore_errors=True)
    if failures:
        print(f"{len(failures)} FAILED: {failures}")
        return 1
    print("all CLI checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
