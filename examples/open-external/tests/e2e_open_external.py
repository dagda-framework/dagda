#!/usr/bin/env python3
"""End-to-end test for opening links, files and folders (#433).

Drives examples/open-external through a separate dagda-client process:

  1. All systems: with DAGDA_TEST_OPENER naming a fake opener, the link, a
     file and a reveal reach the opener as one argument each, unchanged,
     for names with spaces, quotes, ';', '$(...)' and accents. A non-zero
     exit reports failure, and URLs outside the allowed schemes are refused
     before anything runs.
  2. Linux: without the test hook, a fake xdg-open found on PATH receives the
     target as its only argument, and an xdg-open planted in the app's
     working folder is never run.
  3. Linux, when dbus-run-session and PyGObject are installed: on a private
     session bus with fake services, OpenURI and OpenFile reach the XDG
     portal when xdg-open is missing, ShowItems reaches FileManager1 with a
     percent-encoded file URI, and without FileManager1 the reveal falls
     back to opening the containing folder.

Usage: e2e_open_external.py [--build-dir DIR]
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
LINUX = sys.platform.startswith("linux")
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 15.0

ID_LINK, ID_FILE, ID_REVEAL = 1, 2, 3

if WINDOWS:
    TRICKY_NAME = "Café ; it's $(touch pwned) & `x` %PATH% notes.txt"
else:
    TRICKY_NAME = "Café ; it's \"quoted\" $(touch pwned) & `x` notes.txt"
TRICKY_URL = "https://example.com/search?q=caf%C3%A9&x=1;y='2'#frag"


@contextmanager
def scratch_dir(prefix=None):
    """A temporary directory whose removal never fails the test.

    TemporaryDirectory(ignore_cleanup_errors=True) needs Python 3.10, and
    macOS ships 3.9 as /usr/bin/python3. Windows may still lock a fresh exe.
    """
    d = tempfile.mkdtemp(prefix=prefix)
    try:
        yield d
    finally:
        shutil.rmtree(d, ignore_errors=True)


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


def build(build_dir):
    build_dir.mkdir(parents=True, exist_ok=True)
    outs = {}
    for name, src in [
        ("open-external", "examples/open-external"),
        ("fake-opener", "examples/open-external/tests/fake-opener"),
        ("dagda-client", "examples/dagda-client"),
    ]:
        out = build_dir / f"{name}{EXE}"
        # On Windows, PowerShell 5.1 splits "-collection:dagda=." at the
        # colon unless it is one quoted argument; subprocess passes it whole.
        subprocess.run([*odin_command(), "build", src, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)
        outs[name] = out
    return outs


class App:
    runs = 0

    def __init__(self, bins, tmp, env, args=(), cwd=None, name="app"):
        # A fresh name per run: on Windows terminate() ends the app without
        # letting it remove its socket file.
        App.runs += 1
        name = f"{name}-{App.runs}"
        self.client = bins["dagda-client"]
        self.sock = Path(tmp) / f"{name}.sock"
        self.err = open(Path(tmp) / f"{name}.stderr.txt", "wb")
        self.proc = subprocess.Popen(
            [str(bins["open-external"]), "--socket", str(self.sock), *args],
            stdout=self.err, stderr=self.err, env=env, cwd=cwd,
        )
        deadline = time.monotonic() + TIMEOUT
        while not self.sock.exists():
            if self.proc.poll() is not None:
                raise RuntimeError(f"app exited early with {self.proc.returncode}")
            if time.monotonic() > deadline:
                raise TimeoutError("app socket did not appear")
            time.sleep(0.05)
        # The socket file exists before the first frame; wait for a reply.
        self.wait_status(lambda s: s == "Ready")

    def client_json(self, *args):
        p = subprocess.run([str(self.client), str(self.sock), *args], capture_output=True,
                           text=True, encoding="utf-8", timeout=TIMEOUT)
        assert p.returncode == 0, (args, p.stdout, p.stderr)
        return json.loads(p.stdout)

    def status(self):
        els = self.client_json("inspect", "open.status")["elements"]
        return els[0]["text"]

    def wait_status(self, pred):
        deadline = time.monotonic() + TIMEOUT
        last = None
        while time.monotonic() < deadline:
            try:
                last = self.status()
            except (AssertionError, json.JSONDecodeError, subprocess.TimeoutExpired):
                last = None
            if last is not None and pred(last):
                return last
            time.sleep(0.05)
        raise TimeoutError(f"status stayed {last!r}")

    def press(self, oid):
        self.client_json("invoke", str(oid), "activate")

    def press_and_wait(self, oid, expected):
        self.press(oid)
        return self.wait_status(lambda s: s == expected)

    def close(self):
        self.proc.terminate()
        try:
            self.proc.wait(TIMEOUT)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
        self.err.close()


def read_log(path):
    if not Path(path).exists():
        return []
    return [json.loads(l) for l in Path(path).read_text(encoding="utf-8").splitlines() if l]


def wait_log(path, count):
    deadline = time.monotonic() + TIMEOUT
    while len(read_log(path)) < count:
        if time.monotonic() > deadline:
            raise TimeoutError(f"log has {read_log(path)}")
        time.sleep(0.05)


def check(cond, what):
    if not cond:
        raise AssertionError(what)
    print(f"PASS {what}")


def test_test_hook(bins, tmp):
    target = Path(tmp) / "files" / TRICKY_NAME
    target.parent.mkdir()
    target.write_text("hello\n", encoding="utf-8")
    log = Path(tmp) / "hook.jsonl"
    env = dict(os.environ, DAGDA_TEST_OPENER=str(bins["fake-opener"]), FAKE_OPENER_LOG=str(log))

    app = App(bins, tmp, env, ["--url", TRICKY_URL, "--file", str(target)], name="hook")
    try:
        app.press_and_wait(ID_LINK, "Opened link")
        app.press_and_wait(ID_FILE, "Opened file")
        app.press_and_wait(ID_REVEAL, "Opened folder")
    finally:
        app.close()
    entries = read_log(log)
    check(entries == [["url", TRICKY_URL], ["path", str(target)], ["reveal", str(target)]],
          f"targets reach the opener unchanged: {entries}")
    check(not (Path(tmp) / "files" / "pwned").exists() and not Path("pwned").exists(),
          "nothing in a name ran as a command")

    env_fail = dict(env, FAKE_OPENER_EXIT="1")
    app = App(bins, tmp, env_fail, ["--url", TRICKY_URL, "--file", str(target)], name="fail")
    try:
        app.press_and_wait(ID_LINK, "The system could not open the link")
    finally:
        app.close()
    check(True, "a refusal from the system is reported")

    # An opener that stays running (as xdg-open does on Omarchy until the
    # editor it started closes) counts as success after the settle time.
    env_slow = dict(env, FAKE_OPENER_SLEEP="8", FAKE_OPENER_EXIT="1")
    app = App(bins, tmp, env_slow, ["--url", TRICKY_URL, "--file", str(target)], name="slow")
    try:
        started = time.monotonic()
        app.press_and_wait(ID_FILE, "Opened file")
        waited = time.monotonic() - started
    finally:
        app.close()
    check(2.0 < waited < 10.0, f"an opener still running after the settle time counts as opened ({waited:.1f}s)")

    for bad in ["file:///etc/passwd", "javascript:alert(1)", "ms-msdt:/id", "search-ms:query=x",
                "https://exa mple.com", "https:", "notaurl"]:
        before = len(read_log(log))
        app = App(bins, tmp, env, ["--url", bad, "--file", str(target)], name="refuse")
        try:
            app.press_and_wait(ID_LINK, "Refused link")
        finally:
            app.close()
        check(len(read_log(log)) == before, f"{bad!r} is refused without running anything")

    missing = Path(tmp) / "no such file.txt"
    app = App(bins, tmp, env, ["--file", str(missing)], name="missing")
    try:
        app.press_and_wait(ID_FILE, "Refused file")
        app.press_and_wait(ID_REVEAL, "Refused folder")
    finally:
        app.close()
    check(True, "a missing path is refused")


def linux_env(path_dir, bus="unix:path=/nonexistent/dagda-test-bus"):
    env = {k: v for k, v in os.environ.items() if k not in ("DAGDA_TEST_OPENER", "SNAP")}
    env["PATH"] = str(path_dir)
    env["DBUS_SESSION_BUS_ADDRESS"] = bus
    return env


def test_linux_xdg_open(bins, tmp):
    target = Path(tmp) / "files" / TRICKY_NAME
    bindir = Path(tmp) / "bin"
    bindir.mkdir()
    shutil.copy(bins["fake-opener"], bindir / "xdg-open")
    log = Path(tmp) / "xdg.jsonl"
    env = dict(linux_env(bindir), FAKE_OPENER_LOG=str(log))
    app = App(bins, tmp, env, ["--url", TRICKY_URL, "--file", str(target)], name="xdg")
    try:
        app.press_and_wait(ID_LINK, "Opened link")
        app.press_and_wait(ID_FILE, "Opened file")
        # No bus here, so reveal falls back to opening the folder.
        app.press_and_wait(ID_REVEAL, "Opened folder")
    finally:
        app.close()
    entries = read_log(log)
    check(entries == [[TRICKY_URL], [str(target)], [str(target.parent)]],
          f"xdg-open on PATH gets the target as its only argument: {entries}")

    planted = Path(tmp) / "planted"
    planted.mkdir()
    shutil.copy(bins["fake-opener"], planted / "xdg-open")
    empty = Path(tmp) / "empty-path"
    empty.mkdir()
    plog = Path(tmp) / "planted.jsonl"
    env = dict(linux_env(empty), FAKE_OPENER_LOG=str(plog))
    app = App(bins, tmp, env, ["--url", TRICKY_URL, "--file", str(target)], cwd=planted, name="planted")
    try:
        app.press_and_wait(ID_LINK, "The system could not open the link")
    finally:
        app.close()
    check(read_log(plog) == [], "an xdg-open in the working folder is never run")


BUS_CONFIG = """<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=/tmp</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
"""


FAKE_BUS = r'''
import json, os, sys, threading
from gi.repository import Gio, GLib

log_path = sys.argv[1]
PORTAL = """<node><interface name="org.freedesktop.portal.OpenURI">
<method name="OpenURI"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="a{sv}" direction="in"/><arg type="o" direction="out"/></method>
<method name="OpenFile"><arg type="s" direction="in"/><arg type="h" direction="in"/><arg type="a{sv}" direction="in"/><arg type="o" direction="out"/></method>
</interface></node>"""
FM = """<node><interface name="org.freedesktop.FileManager1">
<method name="ShowItems"><arg type="as" direction="in"/><arg type="s" direction="in"/></method>
</interface></node>"""

def record(entry):
    with open(log_path, "a", encoding="utf-8") as f:
        f.write(json.dumps(entry) + "\n")

def on_portal(conn, sender, path, iface, method, params, inv):
    if method == "OpenURI":
        record(["OpenURI", params.unpack()[1]])
    else:
        idx = params.unpack()[1]
        fd = inv.get_message().get_unix_fd_list().get(idx)
        record(["OpenFile", os.readlink(f"/proc/self/fd/{fd}")])
        os.close(fd)
    inv.return_value(GLib.Variant("(o)", ("/org/freedesktop/portal/desktop/request/1_1/t",)))

def on_fm(conn, sender, path, iface, method, params, inv):
    record(["ShowItems", params.unpack()[0]])
    inv.return_value(None)

conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
conn.register_object("/org/freedesktop/portal/desktop",
    Gio.DBusNodeInfo.new_for_xml(PORTAL).interfaces[0], on_portal, None, None)
conn.register_object("/org/freedesktop/FileManager1",
    Gio.DBusNodeInfo.new_for_xml(FM).interfaces[0], on_fm, None, None)
Gio.bus_own_name_on_connection(conn, "org.freedesktop.portal.Desktop", 0, None, None)
fm_owner = Gio.bus_own_name_on_connection(conn, "org.freedesktop.FileManager1", 0, None, None)

def control():
    for line in sys.stdin:
        if line.strip() == "drop-file-manager":
            GLib.idle_add(lambda: (Gio.bus_unown_name(fm_owner), print("dropped", flush=True)) and False)
    GLib.idle_add(loop.quit)

loop = GLib.MainLoop()
GLib.timeout_add(200, lambda: (print("ready", flush=True), False)[1])
threading.Thread(target=control, daemon=True).start()
loop.run()
'''


def dbus_child(bins, tmp):
    """Runs inside dbus-run-session (see test_linux_dbus)."""
    target = Path(tmp) / "files" / TRICKY_NAME
    log = Path(tmp) / "bus.jsonl"
    script = Path(tmp) / "fake_bus.py"
    script.write_text(FAKE_BUS, encoding="utf-8")
    bus = subprocess.Popen([sys.executable, str(script), str(log)], stdin=subprocess.PIPE,
                           stdout=subprocess.PIPE, text=True)
    try:
        assert bus.stdout.readline().strip() == "ready"
        empty = Path(tmp) / "no-xdg-open"
        empty.mkdir(exist_ok=True)
        env = linux_env(empty, os.environ["DBUS_SESSION_BUS_ADDRESS"])
        app = App(bins, tmp, env, ["--url", TRICKY_URL, "--file", str(target)], name="bus")
        try:
            app.press_and_wait(ID_LINK, "Opened link")
            app.press_and_wait(ID_FILE, "Opened file")
            app.press_and_wait(ID_REVEAL, "Opened folder")
            bus.stdin.write("drop-file-manager\n")
            bus.stdin.flush()
            assert bus.stdout.readline().strip() == "dropped"
            # The status already reads "Opened folder", so wait for the call.
            app.press(ID_REVEAL)
            wait_log(log, 4)
            app.wait_status(lambda s: s == "Opened folder")
        finally:
            app.close()
    finally:
        bus.stdin.close()
        bus.wait(TIMEOUT)
    uri = "file://" + "".join(
        c if (c.isascii() and (c.isalnum() or c in "-._~/")) else "".join(f"%{b:02X}" for b in c.encode("utf-8"))
        for c in str(target))
    entries = read_log(log)
    check(entries == [
        ["OpenURI", TRICKY_URL],
        ["OpenFile", str(target)],
        ["ShowItems", [uri]],
        ["OpenFile", str(target.parent)],
    ], f"portal and FileManager1 calls carry the exact targets: {entries}")


def test_linux_dbus(bins, tmp):
    if not shutil.which("dbus-run-session"):
        print("SKIP D-Bus check: dbus-run-session not installed")
        return
    try:
        import gi  # noqa: F401
        gi.require_version("Gio", "2.0")
        from gi.repository import Gio  # noqa: F401
    except (ImportError, ValueError):
        print("SKIP D-Bus check: PyGObject not installed")
        return
    # A bus with no service folders: nothing can be started by D-Bus
    # activation, so a real file manager or portal never answers instead of
    # the fakes.
    config = Path(tmp) / "bus.conf"
    config.write_text(BUS_CONFIG, encoding="utf-8")
    subprocess.run(["dbus-run-session", f"--config-file={config}", "--", sys.executable, __file__, "--dbus-child",
                    "--build-dir", str(bins["open-external"].parent), "--tmp", str(tmp)],
                   check=True, timeout=120)


def main():
    args = sys.argv[1:]
    build_dir = ROOT / "build" / "open-external-e2e"
    tmp_arg = None
    child = "--dbus-child" in args
    if "--build-dir" in args:
        build_dir = Path(args[args.index("--build-dir") + 1])
    if "--tmp" in args:
        tmp_arg = args[args.index("--tmp") + 1]
    if child:
        bins = {n: build_dir / f"{n}{EXE}" for n in ("open-external", "fake-opener", "dagda-client")}
        dbus_child(bins, tmp_arg)
        return
    bins = build(build_dir)
    # A slow fake opener may still hold a file open on Windows.
    with scratch_dir("dagda-open-") as tmp:
        test_test_hook(bins, tmp)
        if LINUX:
            test_linux_xdg_open(bins, tmp)
            test_linux_dbus(bins, tmp)
    print("open-external e2e: all checks passed")


if __name__ == "__main__":
    main()
