#!/usr/bin/env python3
"""End-to-end acceptance test for OS credential storage (#351).

Verifies examples/credentials through a real separate dagda-client process:
  1. Worker-thread credential set, get, overwrite (rotate) and delete flow
     with host-thread UI updates via request_rebuild.
  2. No secret leaks: sentinel token values never appear in driver `inspect`,
     `tree`, `logs`, `--trace`, or process stdout/stderr.
  3. On macOS / Windows (and desktop Linux with an active keyring): uses a
     unique random test service name (`dev.dagda.test.<pid>.<hex>`) and
     always deletes what it creates. Skips the live OS keyring round-trip
     with a clear reason when no keyring is available or unlocked.
  4. On Linux: explicitly verifies `.Unavailable` when no D-Bus session bus
     / keyring is reachable, and (when `dbus-run-session` + `gi.repository.Gio`
     are installed) exercises the real libdbus Secret Service wire protocol
     against an isolated in-session Freedesktop Secret Service daemon.
"""

import json
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
LINUX = sys.platform.startswith("linux")
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 15.0


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


class CredentialsApp:
    def __init__(self, binary, client, tmp, env, name="cred"):
        self.client = client
        self.tmp = Path(tmp)
        self.sock = self.tmp / f"{name}.sock"
        self.trace = self.tmp / f"{name}.trace.jsonl"
        self.err_path = self.tmp / f"{name}.stderr.txt"
        self.err = open(self.err_path, "wb")
        self.proc = subprocess.Popen(
            [
                str(binary),
                "--socket",
                str(self.sock),
                "--control-stdin",
                "--trace",
                str(self.trace),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.send("window-info")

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
                    self.lines.append(bytes(self.buf[:nl]).decode("utf-8", errors="replace").rstrip("\r"))
                    del self.buf[: nl + 1]
                self.cond.notify_all()

    def wait(self, pred, start=0):
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                rem = deadline - time.monotonic()
                if rem <= 0:
                    raise TimeoutError(f"timed out; lines={self.lines[-5:]}")
                if self.eof:
                    raise EOFError(f"credentials app exited; lines={self.lines[-5:]}")
                self.cond.wait(rem)

    def send(self, cmd):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)

    def call_raw_text(self, *args):
        p = subprocess.run(
            [str(self.client), str(self.sock), *args],
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=TIMEOUT,
        )
        assert p.returncode == 0, (args, p.stdout, p.stderr)
        resp = json.loads(p.stdout)
        assert resp.get("ok") is True, (args, resp)
        return resp, p.stdout

    def status(self):
        resp, _ = self.call_raw_text("inspect", "credentials.status")
        return resp["elements"][0]["text"]

    def invoke_and_wait(self, obj_id):
        self.call_raw_text("invoke", str(obj_id), "activate")
        deadline = time.monotonic() + TIMEOUT
        while time.monotonic() < deadline:
            # Poll window-info to pump SDL events if headless dummy needs a wake.
            self.send("window-info")
            st = self.status()
            if st != "Status: working...":
                return st
            time.sleep(0.02)
        raise TimeoutError(f"worker op {obj_id} did not settle; status={self.status()!r}")

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=5)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.kill()
                self.proc.wait(timeout=5)
        self.err.close()

    def check_no_leaks(self, sentinels):
        _, inspect_txt = self.call_raw_text("inspect")
        _, tree_txt = self.call_raw_text("tree")
        logs_resp, logs_txt = self.call_raw_text("logs")
        # Confirm logs actually captured non-secret status entries.
        assert len(logs_resp.get("entries", [])) > 0, logs_resp
        stdout_txt = "\n".join(self.lines)
        stderr_txt = self.err_path.read_text(encoding="utf-8", errors="replace") if self.err_path.exists() else ""
        trace_txt = self.trace.read_text(encoding="utf-8", errors="replace") if self.trace.exists() else ""
        for name, blob in (
            ("inspect", inspect_txt),
            ("tree", tree_txt),
            ("logs", logs_txt),
            ("trace", trace_txt),
            ("stdout", stdout_txt),
            ("stderr", stderr_txt),
        ):
            for s in sentinels:
                assert s not in blob, f"secret leaked into {name}!"


def run_live_roundtrip(binary, client, tmp_path, base_env, name="live", require_available=False):
    service = f"dev.dagda.test.{os.getpid()}.{secrets.token_hex(8)}"
    tok1 = f"dagda-sentinel-init-{secrets.token_hex(12)}"
    tok2 = f"dagda-sentinel-rot-{secrets.token_hex(12)}"
    env = dict(base_env)
    env["DAGDA_CRED_SERVICE"] = service
    env["DAGDA_CRED_ACCOUNT"] = "e2e-account"
    env["DAGDA_CRED_TOKEN"] = tok1
    env["DAGDA_CRED_ROTATED_TOKEN"] = tok2

    app = CredentialsApp(binary, client, tmp_path, env, name=name)
    created = False
    try:
        assert app.status() == "Status: ready", app.status()

        st_save = app.invoke_and_wait(4)  # Save Token
        if st_save in ("Status: unavailable", "Status: locked", "Status: unsupported"):
            assert not require_available, f"expected available keyring, got {st_save}"
            print(f"SKIP live credential round-trip ({name}): {st_save}")
            app.check_no_leaks((tok1, tok2))
            return False

        created = True
        assert st_save == "Status: saved", st_save
        assert app.invoke_and_wait(5) == "Status: loaded (initial)"
        assert app.invoke_and_wait(6) == "Status: rotated"
        assert app.invoke_and_wait(5) == "Status: loaded (rotated)"
        assert app.invoke_and_wait(7) == "Status: deleted"
        created = False
        assert app.invoke_and_wait(5) == "Status: not found"
        assert app.invoke_and_wait(7) == "Status: not found"

        app.check_no_leaks((tok1, tok2))
        print(f"ok: live credential round-trip + no-leak check ({name})")
        return True
    finally:
        if created:
            try:
                app.invoke_and_wait(7)
            except Exception:
                pass
        app.close()


def run_linux_no_keyring_check(binary, client, tmp_path, base_env):
    env = dict(base_env)
    env["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={tmp_path / 'no-such-bus.sock'}"
    env["DAGDA_CRED_SERVICE"] = f"dev.dagda.test.nokeyring.{os.getpid()}"
    env["DAGDA_CRED_ACCOUNT"] = "acct"
    tok1 = f"dagda-sentinel-nokeyring-{secrets.token_hex(8)}"
    tok2 = f"dagda-sentinel-nokeyring-rot-{secrets.token_hex(8)}"
    env["DAGDA_CRED_TOKEN"] = tok1
    env["DAGDA_CRED_ROTATED_TOKEN"] = tok2

    app = CredentialsApp(binary, client, tmp_path, env, name="nokeyring")
    try:
        assert app.invoke_and_wait(4) == "Status: unavailable"
        assert app.invoke_and_wait(5) == "Status: unavailable"
        assert app.invoke_and_wait(7) == "Status: unavailable"
        app.check_no_leaks((tok1, tok2))
        print("ok: Linux no-keyring check returned Status: unavailable with zero leaks")
    finally:
        app.close()


MOCK_SECRET_SERVICE_PY = r'''
import sys
from gi.repository import Gio, GLib

SERVICE_XML = """
<node>
  <interface name="org.freedesktop.Secret.Service">
    <method name="OpenSession">
      <arg name="algorithm" type="s" direction="in"/>
      <arg name="input" type="v" direction="in"/>
      <arg name="output" type="v" direction="out"/>
      <arg name="result" type="o" direction="out"/>
    </method>
    <method name="ReadAlias">
      <arg name="name" type="s" direction="in"/>
      <arg name="collection" type="o" direction="out"/>
    </method>
    <method name="Unlock">
      <arg name="objects" type="ao" direction="in"/>
      <arg name="unlocked" type="ao" direction="out"/>
      <arg name="prompt" type="o" direction="out"/>
    </method>
  </interface>
</node>
"""

COLLECTION_XML = """
<node>
  <interface name="org.freedesktop.Secret.Collection">
    <method name="SearchItems">
      <arg name="attributes" type="a{ss}" direction="in"/>
      <arg name="results" type="ao" direction="out"/>
    </method>
    <method name="CreateItem">
      <arg name="properties" type="a{sv}" direction="in"/>
      <arg name="secret" type="(oayays)" direction="in"/>
      <arg name="replace" type="b" direction="in"/>
      <arg name="item" type="o" direction="out"/>
      <arg name="prompt" type="o" direction="out"/>
    </method>
  </interface>
</node>
"""

ITEM_XML = """
<node>
  <interface name="org.freedesktop.Secret.Item">
    <method name="Delete">
      <arg name="Prompt" type="o" direction="out"/>
    </method>
    <method name="GetSecret">
      <arg name="session" type="o" direction="in"/>
      <arg name="secret" type="(oayays)" direction="out"/>
    </method>
  </interface>
</node>
"""

SESSION_XML = """
<node>
  <interface name="org.freedesktop.Secret.Session">
    <method name="Close"/>
  </interface>
</node>
"""

COLL_PATH = "/org/freedesktop/secrets/collection/default"


class MockSecretService:
    def __init__(self, conn):
        self.conn = conn
        self.next_session = 1
        self.next_item = 1
        self.sessions = {}
        self.items = {}  # path -> {attrs, secret, reg_id}
        self.svc_info = Gio.DBusNodeInfo.new_for_xml(SERVICE_XML)
        self.coll_info = Gio.DBusNodeInfo.new_for_xml(COLLECTION_XML)
        self.item_info = Gio.DBusNodeInfo.new_for_xml(ITEM_XML)
        self.sess_info = Gio.DBusNodeInfo.new_for_xml(SESSION_XML)
        conn.register_object("/org/freedesktop/secrets", self.svc_info.interfaces[0], self.on_service, None, None)
        conn.register_object(COLL_PATH, self.coll_info.interfaces[0], self.on_collection, None, None)

    def on_service(self, conn, sender, path, iface, method, params, inv):
        if method == "OpenSession":
            alg, _inp = params.unpack()
            if alg != "plain":
                inv.return_dbus_error("org.freedesktop.DBus.Error.NotSupported", "plain only")
                return
            sp = f"/org/freedesktop/secrets/session/s{self.next_session}"
            self.next_session += 1
            reg_id = conn.register_object(sp, self.sess_info.interfaces[0], self.on_session, None, None)
            self.sessions[sp] = reg_id
            inv.return_value(GLib.Variant("(vo)", (GLib.Variant("s", ""), sp)))
        elif method == "ReadAlias":
            (alias,) = params.unpack()
            inv.return_value(GLib.Variant("(o)", (COLL_PATH if alias == "default" else "/",)))
        elif method == "Unlock":
            (objs,) = params.unpack()
            inv.return_value(GLib.Variant("(aoo)", (list(objs), "/")))

    def on_session(self, conn, sender, path, iface, method, params, inv):
        if method == "Close":
            reg_id = self.sessions.pop(path, None)
            if reg_id is not None:
                conn.unregister_object(reg_id)
            inv.return_value(None)

    def on_collection(self, conn, sender, path, iface, method, params, inv):
        if method == "SearchItems":
            (attrs,) = params.unpack()
            matched = [p for p, rec in self.items.items() if all(rec["attrs"].get(k) == v for k, v in attrs.items())]
            inv.return_value(GLib.Variant("(ao)", (matched,)))
        elif method == "CreateItem":
            props, secret, replace = params.unpack()
            attrs = dict(props.get("org.freedesktop.Secret.Item.Attributes", {}))
            if replace:
                for p in list(self.items.keys()):
                    if self.items[p]["attrs"] == attrs:
                        self.items[p]["secret"] = secret
                        inv.return_value(GLib.Variant("(oo)", (p, "/")))
                        return
            ip = f"{COLL_PATH}/i{self.next_item}"
            self.next_item += 1
            reg_id = conn.register_object(ip, self.item_info.interfaces[0], self.on_item, None, None)
            self.items[ip] = {"attrs": attrs, "secret": secret, "reg_id": reg_id}
            inv.return_value(GLib.Variant("(oo)", (ip, "/")))

    def on_item(self, conn, sender, path, iface, method, params, inv):
        rec = self.items.get(path)
        if rec is None:
            inv.return_dbus_error("org.freedesktop.Secret.Error.NoSuchObject", "no item")
            return
        if method == "GetSecret":
            (sess,) = params.unpack()
            _old_sess, p_bytes, v_bytes, ctype = rec["secret"]
            inv.return_value(GLib.Variant("((oayays))", ((sess, bytes(p_bytes), bytes(v_bytes), ctype),)))
        elif method == "Delete":
            self.items.pop(path, None)
            conn.unregister_object(rec["reg_id"])
            inv.return_value(GLib.Variant("(o)", ("/",)))


def main():
    loop = GLib.MainLoop()
    ready_file = sys.argv[1]

    def on_bus_acquired(conn, _name):
        MockSecretService(conn)

    def on_name_acquired(_conn, _name):
        with open(ready_file, "w") as f:
            f.write("ready\n")

    Gio.bus_own_name(
        Gio.BusType.SESSION,
        "org.freedesktop.secrets",
        Gio.BusNameOwnerFlags.NONE,
        on_bus_acquired,
        on_name_acquired,
        None,
    )
    loop.run()


if __name__ == "__main__":
    main()
'''


def run_linux_dbus_secret_service_check(binary, client, tmp_path, base_env):
    if not shutil.which("dbus-run-session"):
        print("SKIP Linux D-Bus Secret Service check: dbus-run-session not installed")
        return
    gi_probe = subprocess.run(
        [sys.executable, "-c", "from gi.repository import Gio, GLib"],
        capture_output=True,
    )
    if gi_probe.returncode != 0:
        print("SKIP Linux D-Bus Secret Service check: python3-gi not installed")
        return

    mock_script = tmp_path / "mock_secret_service.py"
    mock_script.write_text(MOCK_SECRET_SERVICE_PY, encoding="utf-8")
    ready_file = tmp_path / "mock_ready"

    # Re-enter this script inside a private dbus-run-session that hosts our
    # in-session org.freedesktop.secrets service.
    child_code = f"""
import os, subprocess, sys, time
from pathlib import Path
sys.path.insert(0, {str(Path(__file__).resolve().parent)!r})
import e2e_credentials as mod

daemon = subprocess.Popen([sys.executable, {str(mock_script)!r}, {str(ready_file)!r}])
try:
    deadline = time.monotonic() + 10.0
    while not Path({str(ready_file)!r}).exists():
        assert time.monotonic() < deadline, "mock Secret Service did not become ready"
        assert daemon.poll() is None, f"mock Secret Service exited early: {{daemon.returncode}}"
        time.sleep(0.05)
    ok = mod.run_live_roundtrip(
        Path({str(binary)!r}),
        Path({str(client)!r}),
        Path({str(tmp_path)!r}),
        dict(os.environ),
        name="linux-dbus",
        require_available=True,
    )
    assert ok
finally:
    daemon.terminate()
    try:
        daemon.wait(timeout=5)
    except subprocess.TimeoutExpired:
        daemon.kill()
"""
    p = subprocess.run(
        ["dbus-run-session", "--", sys.executable, "-c", child_code],
        env=base_env,
        capture_output=True,
        text=True,
        timeout=60,
    )
    if p.stdout:
        print(p.stdout, end="")
    if p.stderr:
        print(p.stderr, end="", file=sys.stderr)
    assert p.returncode == 0, f"Linux D-Bus Secret Service check failed ({p.returncode})"


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "dummy")
    env = dict(os.environ)
    env["SDL_VIDEODRIVER"] = driver
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    env["NO_AT_BRIDGE"] = "1"

    with tempfile.TemporaryDirectory(prefix="dagda-cred-e2e-") as tmp:
        tmp_path = Path(tmp)
        binary = tmp_path / f"credentials{EXE}"
        client = tmp_path / f"dagda-client{EXE}"
        for pkg, out in (("examples/credentials", binary), ("examples/dagda-client", client)):
            subprocess.run(
                [*odin_command(), "build", pkg, f"-collection:dagda={ROOT}", f"-out:{out}"],
                cwd=ROOT,
                check=True,
            )

        run_live_roundtrip(binary, client, tmp_path, env, name="live", require_available=False)

        if LINUX:
            run_linux_no_keyring_check(binary, client, tmp_path, env)
            run_linux_dbus_secret_service_check(binary, client, tmp_path, env)


if __name__ == "__main__":
    main()
