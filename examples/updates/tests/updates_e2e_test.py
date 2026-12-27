#!/usr/bin/env python3
r"""End-to-end test for app updates (#353, #372, docs/updates.md).

Everything happens under one temporary directory; nothing outside it is
touched (no /Applications, no LaunchServices registration, no real app data
directory, no network beyond 127.0.0.1):

1. Makes two Ed25519 signing keys (K1, K2) with `dagda-package.py update-keygen`.
2. Builds examples/updates as 1.0.0 and 1.1.0 with K1 compiled in.
3. Makes the update artifact for this platform and an "installed" 1.0.0:
   - macOS: packages both versions with `dagda-package.py macos --update`
     (ad hoc signed .app, .app.zip and fragment) and copies the 1.0.0 .app
     into <tmp>/Applications;
   - Linux: the 1.1.0 binary stands in for the AppImage (the install step is
     the same file replacement), described with `update-fragment`; the
     installed 1.0.0 is a copy at <tmp>/Applications/updates.AppImage, run
     with $APPIMAGE pointing at it, as the AppImage runtime does.
4. Signs expired, transition (K1 + --next-key K2), and cutover (K2) manifests
   with `update-manifest` and serves them from a local HTTP server on 127.0.0.1.
5. Starts the installed 1.0.0 with --socket and drives it from a separate
   dagda-client:
   - a manifest changed after signing: check -> failed/bad_signature, and no
     artifact is ever requested;
   - an expired manifest: check -> failed/manifest_expired, and no artifact
     is ever requested;
   - a manifest signed by unannounced K2: check -> failed/bad_signature;
   - a transition manifest signed by K1 with next_key=K2: accepted, next_key
     persisted in temp state_dir;
   - a cutover manifest signed by K2: accepted, K2 promoted and K1 dropped;
   - a manifest signed by old key K1 after cutover: failed/bad_signature;
   - an artifact changed after signing: check -> available 1.1.0, download
     -> failed/checksum_mismatch, installed copy unchanged;
   - the real K2-signed release: download (through the update-action driver op)
     -> ready; "Restart to update" -> the app exits 0, the helper starts the new
     version from the same place, on the same socket, which reports 1.1.0,
     up_to_date under K2, and still refuses old key K1.

On Windows (#428) a separate pass installs 1.0.0 for the current user and
updates it to 1.1.0, published as a Dagda setup.exe
(`dagda-package.py windows --update`):

- once with 1.0.0 from a Dagda setup.exe, as a person would, and once laid
  out as an Inno Setup installer of v0.29.0 or earlier left it (app folder,
  file list, unins000.exe and .dat stand-ins, the ..._is1 Apps & features
  key; no Inno Setup needed), so the update also takes over an Inno install
  (same folder; unins000.exe, unins000.dat and the _is1 key removed);
- the updater starts the downloaded setup.exe directly; a process watcher
  checks that it is a child of the app and that no powershell.exe ran;
- the relaunched 1.1.0 is back on the same socket (--relaunch-args), and
  its next check removes the finished download folder;
- the installed app is removed with its own uninstall.exe at the end.

It installs into %LOCALAPPDATA%\Programs\Dagda Updates and refuses to
run if that folder or the app's Apps & features entry already exists.

    python3 examples/updates/tests/updates_e2e_test.py [--client build/dagda-client] [--keep]
        [--dll-dir C:\vcpkg\installed\x64-windows\bin]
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
IS_WINDOWS = platform.system() == "Windows"
if os.environ.get("ODIN"):
    ODIN_CMD = [os.environ["ODIN"]]
elif IS_WINDOWS:
    # The compiler odin.ps1 runs, called directly: Windows PowerShell 5.1
    # splits arguments such as -o:speed passed to a script. The image decoder
    # library odin.ps1 builds first is built once in main().
    import re
    _pin = re.search(r"'\.tools\\([^']+)\\odin\.exe'", (ROOT / "scripts" / "odin.ps1").read_text())
    ODIN_CMD = [str(ROOT / ".tools" / _pin.group(1) / "odin.exe")]
else:
    ODIN_CMD = [str(ROOT / "scripts" / "odin.sh")]
EXE = ".exe" if IS_WINDOWS else ""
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
    exe = out / ("updates" + EXE)
    run([*ODIN_CMD, "build", ROOT / "examples" / "updates", "-collection:dagda=" + str(ROOT), f"-out:{exe}",
         f"-define:DAGDA_UPDATES_EXAMPLE_VERSION={version}", f"-define:DAGDA_UPDATE_PUBLIC_KEY={public_key}",
         "-define:DAGDA_UPDATE_ALLOW_HTTP_LOOPBACK=true"], cwd=ROOT)
    return exe


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--client", help="a built dagda-client (default: build one in the temp directory)")
    ap.add_argument("--keep", action="store_true", help="keep the temporary directory")
    ap.add_argument("--dll-dir", default=r"C:\vcpkg\installed\x64-windows\bin",
                    help="Windows: where the packager finds SDL3.dll and freetype.dll")
    ap.add_argument("--windows-from", choices=("dagda", "inno", "both"), default="both",
                    help="Windows: how 1.0.0 is put in place (inno: laid out as an Inno Setup install)")
    args = ap.parse_args()

    system = platform.system()
    if system == "Windows":
        imgdec = ROOT / "dagda" / "sdlhost" / "imgdec" / "build_windows.ps1"
        if imgdec.is_file() and not os.environ.get("ODIN"):
            # pwsh where present (CI); Windows PowerShell 5.1 started from pwsh
            # inherits pwsh's PSModulePath and loses Get-FileHash, so drop it.
            shell = shutil.which("pwsh") or "powershell"
            shell_env = {k: v for k, v in os.environ.items() if k.upper() != "PSMODULEPATH"}
            run([shell, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", imgdec], cwd=ROOT, env=shell_env)
        import windows_update_pass
        froms = ("dagda", "inno") if args.windows_from == "both" else (args.windows_from,)
        for installed_by in froms:
            windows_update_pass.run(args, installed_by, sys.modules[__name__])
        return 0
    if system not in ("Darwin", "Linux"):
        log(f"skipped: the end-to-end install runs on macOS, Linux and Windows (this is {system})")
        return 0

    for seeded in (False, True):
        run_install_pass(args, system, seeded)
    return 0


def run_install_pass(args, system: str, seeded: bool) -> None:
    log("install with " + ("an unrelated root" if seeded else "no prior state"))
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
            run([*ODIN_CMD, "build", ROOT / "examples" / "dagda-client", "-collection:dagda=" + str(ROOT), f"-out:{client_path}"], cwd=ROOT)

        out = run(PACKAGER + ["update-keygen", "--out", tmp / "keys"]).stdout
        public = next(l for l in out.splitlines() if l.startswith("public key: ")).split(": ", 1)[1].strip()
        key_file = tmp / "keys" / "update-signing-key.txt"

        out2 = run(PACKAGER + ["update-keygen", "--out", tmp / "keys-next"]).stdout
        public2 = next(l for l in out2.splitlines() if l.startswith("public key: ")).split(": ", 1)[1].strip()
        key2_file = tmp / "keys-next" / "update-signing-key.txt"

        # Both 1.0.0 and 1.1.0 compile in K1; 1.1.0 will be delivered over a
        # K1 -> K2 key rotation so we verify rotation persistence across relaunch too.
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

        # Build manifests for: expired (K1), rotation announcement (K1 + next_key=K2),
        # and the final release signed with rotated key K2.
        run(PACKAGER + ["update-manifest", "--manifest", PACKAGE_JSON, "--version", "1.1.0", "--fragment", fragment,
                        "--notes", "Expired release", "--expires", "2020-01-01T00:00:00Z", "--allow-past-expiry",
                        "--key-file", key_file, "--public-key", public, "--out", tmp / "site-expired"])
        run(PACKAGER + ["update-manifest", "--manifest", PACKAGE_JSON, "--version", "1.1.0", "--fragment", fragment,
                        "--notes", "Transition release", "--max-age", "30d", "--next-key", public2,
                        "--key-file", key_file, "--public-key", public, "--out", tmp / "site-transition"])
        run(PACKAGER + ["update-verify", "--dir", tmp / "site-transition", "--public-key", public, "--app-id", APP_ID])
        run(PACKAGER + ["update-manifest", "--manifest", PACKAGE_JSON, "--version", "1.1.0", "--fragment", fragment,
                        "--notes", "The end-to-end release", "--max-age", "30d",
                        "--key-file", key2_file, "--public-key", public2, "--out", tmp / "site"])
        run(PACKAGER + ["update-verify", "--dir", tmp / "site", "--public-key", public,
                        "--next-key", public2, "--app-id", APP_ID])
        run(PACKAGER + ["update-verify", "--dir", tmp / "site", "--public-key", public2, "--app-id", APP_ID])

        expired_manifest = (tmp / "site-expired" / "update.json").read_bytes()
        expired_sig = (tmp / "site-expired" / "update.json.sig").read_bytes()
        transition_manifest = (tmp / "site-transition" / "update.json").read_bytes()
        transition_sig = (tmp / "site-transition" / "update.json.sig").read_bytes()

        site = Site(tmp / "site")
        manifest_k2 = site.files["/update.json"]
        sig_k2 = site.files["/update.json.sig"]
        artifact_path = next(p for p in site.files if p not in ("/update.json", "/update.json.sig"))
        artifact = site.files[artifact_path]
        log(f"serving {sorted(site.files)} on port {site.port}")

        pid_file = tmp / "app.pid"
        state_dir = tmp / "state"
        # Simulate another build sharing this app_id. K1 can replace this chain
        # with its signed announcement and must preserve prior retirements.
        unrelated = "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025"
        retired = "ec172b93ad5e563bf4932c70e1245034c35467ef2efd4d64ebf819683467e2bf"
        state_file = state_dir / "update-keys.json"
        retirements = [retired] if seeded else []
        if seeded:
            state_dir.mkdir(mode=0o700)
            state_file.write_text(json.dumps({"format": 1, "base_key": unrelated, "links": [], "retired_keys": retirements}))
            state_file.chmod(0o600)
            original_state = state_file.read_bytes()
        else:
            assert not state_file.exists()
        env["DAGDA_UPDATES_EXAMPLE_URL"] = site.url("update.json")
        env["DAGDA_UPDATES_EXAMPLE_PID_FILE"] = str(pid_file)
        env["DAGDA_UPDATES_EXAMPLE_STATE_DIR"] = str(state_dir)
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
        site.files["/update.json"] = transition_manifest.replace(b"Transition release", b"Transition releasE")
        site.files["/update.json.sig"] = transition_sig
        c.invoke("updates.check")
        s = c.wait_state({"failed"}, "tampered manifest")
        assert s["error"] == "bad_signature" and s["version"] == "", s
        assert "signature" in c.element("updates.status")["text"], c.element("updates.status")
        assert c.element("updates.download").get("disabled") is True
        assert artifact_path not in site.requests, site.requests
        log("tampered manifest: refused with bad_signature")

        # 2. An expired manifest is refused with manifest_expired; nothing is downloaded.
        site.files["/update.json"] = expired_manifest
        site.files["/update.json.sig"] = expired_sig
        c.invoke("updates.check")
        s = c.wait_state({"failed"}, "expired manifest")
        assert s["error"] == "manifest_expired" and s["version"] == "", s
        assert "expired" in c.element("updates.status")["text"], c.element("updates.status")
        assert artifact_path not in site.requests, site.requests
        log("expired manifest: refused with manifest_expired")

        # 3. A manifest signed with an unannounced key (K2) is refused before rotation.
        site.files["/update.json"] = manifest_k2
        site.files["/update.json.sig"] = sig_k2
        c.invoke("updates.check")
        s = c.wait_state({"failed"}, "unannounced K2 manifest")
        assert s["error"] == "bad_signature" and s["version"] == "", s
        log("unannounced K2 manifest: refused with bad_signature")

        if seeded:
            assert state_file.read_bytes() == original_state
        else:
            assert not state_file.exists()

        # 4. Key rotation announcement: K1 signs manifest carrying next_key=K2.
        #    App verifies with K1 and persists next_key in state_dir/update-keys.json.
        site.files["/update.json"] = transition_manifest
        site.files["/update.json.sig"] = transition_sig
        c.invoke("updates.check")
        s = c.wait_state({"available"}, "transition announcement")
        assert s["version"] == "1.1.0" and s["notes"] == "Transition release", s
        key_state = json.loads(state_file.read_text())
        assert key_state["base_key"] == public and len(key_state["links"]) == 1 and key_state["retired_keys"] == retirements, key_state
        log("rotation announced: signed transition link persisted")

        # 5. Cutover: publisher signs with K2. App accepts K2 and drops K1.
        site.files["/update.json"] = manifest_k2
        site.files["/update.json.sig"] = sig_k2
        c.invoke("updates.check")
        s = c.wait_state({"available"}, "K2 cutover")
        assert s["version"] == "1.1.0" and s["notes"] == "The end-to-end release", s
        key_state = json.loads(state_file.read_text())
        assert key_state["base_key"] == public and len(key_state["links"]) == 2 and set(key_state["retired_keys"]) == {*retirements, public}, key_state
        log("cutover to K2: accepted and K1 retired")

        # 6. After cutover, old key K1 is refused.
        site.files["/update.json"] = transition_manifest
        site.files["/update.json.sig"] = transition_sig
        c.invoke("updates.check")
        s = c.wait_state({"failed"}, "old key K1 after cutover")
        assert s["error"] == "bad_signature" and s["version"] == "", s
        log("old key K1 after cutover: refused with bad_signature")

        # 7. An artifact changed after signing is refused after download.
        site.files["/update.json"] = manifest_k2
        site.files["/update.json.sig"] = sig_k2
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

        # 8. The real release (signed with rotated key K2): download through the driver op, then restart.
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
        # Relaunched 1.1.0 (still compiled with K1) remembers the persisted rotation to K2:
        # K2-signed manifest is accepted (up_to_date), and old K1 is still refused.
        c.invoke("updates.check")
        s = c.wait_state({"up_to_date"}, "check after the update")
        assert s["current_version"] == "1.1.0", s
        site.files["/update.json"] = transition_manifest
        site.files["/update.json.sig"] = transition_sig
        c.invoke("updates.check")
        s = c.wait_state({"failed"}, "old key K1 after relaunch")
        assert s["error"] == "bad_signature", s
        log(f"relaunched as pid {new_pid}: 1.1.0, up to date with K2, K1 still refused")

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
