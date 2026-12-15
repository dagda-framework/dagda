#!/usr/bin/env python3
"""End-to-end test for app updates (#353, docs/updates.md).

Everything happens under one temporary directory; nothing outside it is
touched (no /Applications, no LaunchServices registration, no network beyond
127.0.0.1):

1. Makes an Ed25519 signing key with `dagda-package.py update-keygen`.
2. Builds examples/updates as 1.0.0 and 1.1.0 with that public key compiled in.
3. Makes the update artifact for this platform and an "installed" 1.0.0:
   - macOS: packages both versions with `dagda-package.py macos --update`
     (ad hoc signed .app, .app.zip and fragment) and copies the 1.0.0 .app
     into <tmp>/Applications;
   - Linux: the 1.1.0 binary stands in for the AppImage (the install step is
     the same file replacement), described with `update-fragment`; the
     installed 1.0.0 is a copy at <tmp>/Applications/updates.AppImage, run
     with $APPIMAGE pointing at it, as the AppImage runtime does.
4. Signs a manifest with `update-manifest` and serves it from a local HTTP
   server on 127.0.0.1.
5. Starts the installed 1.0.0 with --socket and drives it from a separate
   dagda-client:
   - a manifest changed after signing: check -> failed/bad_signature, and no
     artifact is ever requested;
   - an artifact changed after signing: check -> available 1.1.0, download
     -> failed/checksum_mismatch, installed copy unchanged;
   - the real release: download (through the update-action driver op) ->
     ready; "Restart to update" -> the app exits 0, the helper starts the new
     version from the same place, on the same socket, which reports 1.1.0
     and up_to_date.

    python3 examples/updates/tests/updates_e2e_test.py [--client build/dagda-client] [--keep]
"""
from __future__ import annotations

import argparse
import hashlib
import http.server
import json
import os
import platform
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
PACKAGER = [sys.executable, str(ROOT / "scripts" / "dagda-package.py")]
PACKAGE_JSON = ROOT / "examples" / "updates" / "package.json"
APP_ID = "dev.dagda.Updates"


def log(msg: str) -> None:
    print(f"[updates-e2e] {msg}", flush=True)


def run(cmd, **kw) -> subprocess.CompletedProcess:
    log("$ " + " ".join(str(c) for c in cmd))
    proc = subprocess.run([str(c) for c in cmd], text=True, capture_output=True, **kw)
    if proc.returncode != 0:
        raise AssertionError(f"command failed ({proc.returncode}): {cmd}\n{proc.stdout}\n{proc.stderr}")
    return proc


def tree_digest(path: Path) -> str:
    """A digest of every file's relative path, mode and bytes under path (or of one file)."""
    h = hashlib.sha256()
    paths = [path] if path.is_file() else sorted(p for p in path.rglob("*") if p.is_file() or p.is_symlink())
    for p in paths:
        h.update(str(p.relative_to(path) if p != path else p.name).encode())
        if p.is_symlink():
            h.update(os.readlink(p).encode())
        else:
            h.update(oct(p.stat().st_mode & 0o777).encode())
            h.update(p.read_bytes())
    return h.hexdigest()


class Site:
    """A local HTTP server for the release directory, with swappable files."""

    def __init__(self, root: Path) -> None:
        # Every file but dagda-package's own output marker.
        self.files = {"/" + p.name: p.read_bytes() for p in root.iterdir()
                      if p.is_file() and not p.name.startswith(".")}
        self.requests: list[str] = []
        site = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                from urllib.parse import unquote
                path = unquote(self.path)
                site.requests.append(path)
                body = site.files.get(path)
                if body is None:
                    self.send_error(404)
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Content-Type", "application/octet-stream")
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, fmt, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def url(self, name: str) -> str:
        return f"http://127.0.0.1:{self.port}/{name}"

    def stop(self) -> None:
        self.server.shutdown()
        self.server.server_close()


class Client:
    def __init__(self, client: Path, sock: Path) -> None:
        self.client = client
        self.sock = sock

    def call(self, *args: str) -> dict:
        proc = subprocess.run([str(self.client), str(self.sock), *args], text=True, capture_output=True, timeout=20)
        if proc.returncode != 0:
            raise AssertionError(f"dagda-client {' '.join(args)} failed ({proc.returncode}): {proc.stdout}{proc.stderr}")
        return json.loads(proc.stdout)

    def element(self, role: str) -> dict:
        reply = self.call("inspect", role)
        elements = reply.get("elements", [])
        assert len(elements) == 1, f"inspect {role}: {reply}"
        return elements[0]

    def invoke(self, role: str) -> None:
        el = self.element(role)
        reply = self.call("invoke", str(el["id"]), "activate")
        assert reply.get("ok"), f"invoke {role}: {reply}"

    def status(self) -> dict:
        reply = self.call("raw", '{"op":"update"}')
        assert reply.get("ok"), reply
        return reply["update"]

    def wait_state(self, states: set[str], stage: str, timeout: float = 60.0) -> dict:
        deadline = time.monotonic() + timeout
        last = None
        while time.monotonic() < deadline:
            last = self.status()
            if last["state"] in states and not last["busy"]:
                return last
            time.sleep(0.1)
        raise AssertionError(f"{stage}: wanted {states}, last status {last}")


def wait_for(pred, stage: str, timeout: float = 30.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if pred():
            return
        time.sleep(0.1)
    raise AssertionError(f"timed out: {stage}")


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def build_app(out: Path, version: str, public_key: str) -> Path:
    out.mkdir(parents=True, exist_ok=True)
    exe = out / "updates"
    run([ODIN, "build", ROOT / "examples" / "updates", "-collection:dagda=" + str(ROOT), f"-out:{exe}",
         f"-define:DAGDA_UPDATES_EXAMPLE_VERSION={version}", f"-define:DAGDA_UPDATE_PUBLIC_KEY={public_key}",
         "-define:DAGDA_UPDATE_ALLOW_HTTP_LOOPBACK=true"], cwd=ROOT)
    return exe


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--client", help="a built dagda-client (default: build one in the temp directory)")
    ap.add_argument("--keep", action="store_true", help="keep the temporary directory")
    args = ap.parse_args()

    system = platform.system()
    if system not in ("Darwin", "Linux"):
        log(f"skipped: the end-to-end install runs on macOS and Linux (this is {system}); "
            "Windows is covered by the packaging tests and docs/updates.md")
        return 0

    tmp = Path(tempfile.mkdtemp(prefix="dagda-updates-e2e-"))
    # A short directory for the socket (macOS limits socket paths to 104 bytes).
    sock_dir = Path(tempfile.mkdtemp(prefix="dgu", dir="/tmp"))
    sock = sock_dir / "app.sock"
    procs: list[subprocess.Popen] = []
    pids: list[int] = []
    site = None
    ok = False
    try:
        client_path = Path(args.client).resolve() if args.client else None
        if client_path is None:
            client_path = tmp / "dagda-client"
            run([ODIN, "build", ROOT / "examples" / "dagda-client", "-collection:dagda=" + str(ROOT), f"-out:{client_path}"], cwd=ROOT)

        out = run(PACKAGER + ["update-keygen", "--out", tmp / "keys"]).stdout
        public = next(l for l in out.splitlines() if l.startswith("public key: ")).split(": ", 1)[1].strip()
        key_file = tmp / "keys" / "update-signing-key.txt"

        v1 = build_app(tmp / "build-1.0.0", "1.0.0", public)
        v2 = build_app(tmp / "build-1.1.0", "1.1.0", public)
        apps = tmp / "Applications"
        apps.mkdir()
        env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy")

        if system == "Darwin":
            for version, exe in (("1.0.0", v1), ("1.1.0", v2)):
                run(PACKAGER + ["macos", "--manifest", PACKAGE_JSON, "--binary", exe, "--version", version,
                                "--out", tmp / f"dist-{version}", "--no-dmg", "--update"])
            installed = apps / "Dagda Updates.app"
            run(["ditto", tmp / "dist-1.0.0" / "Dagda Updates.app", installed])
            installed_exe = installed / "Contents" / "MacOS" / "updates"
            fragment = tmp / "dist-1.1.0" / f"update-macos-{os.uname().machine}.json"
        else:
            installed = apps / "updates.AppImage"
            shutil.copyfile(v1, installed)
            installed.chmod(0o755)
            installed_exe = installed
            env["APPIMAGE"] = str(installed)
            plat = "linux-x86_64" if platform.machine() in ("x86_64", "AMD64") else f"linux-{platform.machine()}"
            run(PACKAGER + ["update-fragment", "--manifest", PACKAGE_JSON, "--version", "1.1.0", "--platform", plat,
                            "--file", v2, "--out", tmp / "frag-1.1.0"])
            fragment = tmp / "frag-1.1.0" / f"update-{plat}.json"

        run(PACKAGER + ["update-manifest", "--manifest", PACKAGE_JSON, "--version", "1.1.0", "--fragment", fragment,
                        "--notes", "The end-to-end release", "--key-file", key_file, "--public-key", public,
                        "--out", tmp / "site"])
        run(PACKAGER + ["update-verify", "--dir", tmp / "site", "--public-key", public, "--app-id", APP_ID])
        site = Site(tmp / "site")
        manifest = site.files["/update.json"]
        artifact_path = next(p for p in site.files if p not in ("/update.json", "/update.json.sig"))
        artifact = site.files[artifact_path]
        log(f"serving {sorted(site.files)} on port {site.port}")

        pid_file = tmp / "app.pid"
        env["DAGDA_UPDATES_EXAMPLE_URL"] = site.url("update.json")
        env["DAGDA_UPDATES_EXAMPLE_PID_FILE"] = str(pid_file)
        app_log = open(tmp / "app.log", "w")
        before = tree_digest(installed)
        app = subprocess.Popen([str(installed_exe), "--socket", str(sock)], env=env, stdout=app_log,
                               stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        procs.append(app)
        wait_for(lambda: sock.exists(), "the installed 1.0.0 listens on its socket")
        c = Client(client_path, sock)
        assert c.element("updates.version")["text"] == "Dagda Updates 1.0.0"
        assert c.status()["state"] == "idle"

        # 1. A manifest changed after signing is refused; nothing in it is used.
        site.files["/update.json"] = manifest.replace(b"The end-to-end release", b"The end-to-end releasE")
        c.invoke("updates.check")
        s = c.wait_state({"failed"}, "tampered manifest")
        assert s["error"] == "bad_signature" and s["version"] == "", s
        assert "signature" in c.element("updates.status")["text"], c.element("updates.status")
        assert c.element("updates.download").get("disabled") is True
        assert artifact_path not in site.requests, site.requests
        log("tampered manifest: refused with bad_signature")

        # 2. An artifact changed after signing is refused after download.
        site.files["/update.json"] = manifest
        site.files[artifact_path] = artifact[:-1] + bytes([artifact[-1] ^ 0xFF])
        c.invoke("updates.check")
        s = c.wait_state({"available"}, "check")
        assert s["version"] == "1.1.0" and s["notes"] == "The end-to-end release", s
        assert c.element("updates.status")["text"] == "Version 1.1.0 is available"
        c.invoke("updates.download")
        s = c.wait_state({"failed"}, "tampered artifact")
        assert s["error"] == "checksum_mismatch", s
        assert c.element("updates.install").get("disabled") is True
        assert tree_digest(installed) == before, "a refused update must not touch the installed copy"
        log("tampered artifact: refused with checksum_mismatch")

        # 3. The real release: download through the driver op, then restart.
        site.files[artifact_path] = artifact
        reply = c.call("raw", '{"op":"update-action","action":"download"}')
        assert reply["ok"] and reply["started"], reply
        s = c.wait_state({"ready"}, "download")
        assert s["downloaded"] == s["total"] == len(artifact), s
        assert c.element("updates.status")["text"] == "1.1.0 is ready. Restart to update."
        old_pid = app.pid
        c.invoke("updates.install")
        code = app.wait(timeout=60)
        assert code == 0, f"the old version exits 0 after installing, got {code}"
        log("1.0.0 exited 0 after installing")
        wait_for(lambda: pid_file.exists() and pid_file.read_text().strip().isdigit()
                 and int(pid_file.read_text()) != old_pid and sock.exists(), "the relaunched version listens", 60)
        new_pid = int(pid_file.read_text())
        pids.append(new_pid)
        wait_for(lambda: _quiet_version(c) == "Dagda Updates 1.1.0", "the relaunched app reports 1.1.0")
        c.invoke("updates.check")
        s = c.wait_state({"up_to_date"}, "check after the update")
        assert s["current_version"] == "1.1.0", s
        log(f"relaunched as pid {new_pid}: 1.1.0, up to date")

        if system == "Darwin":
            v = run(["/usr/bin/plutil", "-extract", "CFBundleShortVersionString", "raw", "-o", "-",
                     installed / "Contents" / "Info.plist"]).stdout.strip()
            assert v == "1.1.0", v
            run(["/usr/bin/codesign", "--verify", "--deep", "--strict", installed])
        else:
            assert installed.read_bytes() == v2.read_bytes()
            assert os.access(installed, os.X_OK)
        leftovers = [p.name for p in apps.iterdir() if p != installed]
        assert not leftovers, f"staging left beside the installed app: {leftovers}"

        os.kill(new_pid, signal.SIGTERM)
        wait_for(lambda: not pid_alive(new_pid), "the relaunched app exits on SIGTERM")
        pids.remove(new_pid)
        ok = True
        log("PASS")
        return 0
    finally:
        for p in procs:
            if p.poll() is None:
                p.kill()
                p.wait()
        for pid in pids:
            if pid_alive(pid):
                os.kill(pid, signal.SIGKILL)
        if site:
            site.stop()
        if not ok:
            app_log_path = tmp / "app.log"
            if app_log_path.exists():
                log("app log:\n" + app_log_path.read_text(errors="replace"))
        if args.keep or not ok:
            log(f"kept {tmp}")
        else:
            shutil.rmtree(tmp, ignore_errors=True)
        shutil.rmtree(sock_dir, ignore_errors=True)


def _quiet_version(c: Client) -> str:
    try:
        return c.element("updates.version")["text"]
    except Exception:  # noqa: BLE001 - the socket may not be ready yet
        return ""


if __name__ == "__main__":
    sys.exit(main())
