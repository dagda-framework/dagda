#!/usr/bin/env python3
"""End-to-end acceptance test for URL scheme handling and single-instance apps (#350).

Runs entirely in a private DAGDA_RUNTIME_DIR with no system URL scheme
registration (never touches lsregister, xdg-mime, or Windows Registry).

Checks:
  1. First instance starts with a launch URL (`dagda-demo://launch/first`) and
     shows it immediately via `inspect url.last`.
  2. Launching the binary a second time with `dagda-demo://second/item?id=42`
     forwards the URL over the per-user channel and exits 0 promptly; the first
     instance updates `url.last`, `url.count`, and `url.activations`.
  3. Launching a third time with no URL arguments forwards an empty activation
     and exits 0 promptly; `url.activations` increments while `url.last` stays.
  4. The driver `open-url` op (`dagda-client ... open-url ...`) simulates an
     open-URL event on the host thread, updates the UI, and rejects malformed
     URLs with `Malformed_Request`.
  5. Clear button resets state via `invoke`.
  6. A stale socket file left without a live lock does not block a fresh launch.
  7. Headless `--snap` with a launch URL renders without touching the running
     single-instance channel.
  8. Packaging generators declare `dagda-demo` in macOS Info.plist, Linux
     .desktop / AppImage, and the Windows Dagda installer's install.json (and
     the deprecated Inno Setup .iss) from `examples/url-scheme/package.json`.
"""

import json
import os
import plistlib
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 15.0

sys.path.insert(0, str(ROOT / "scripts"))
from dagda_package import linux as pkg_linux  # noqa: E402
from dagda_package import macos as pkg_macos  # noqa: E402
from dagda_package import manifest as pkg_manifest  # noqa: E402
from dagda_package import windows as pkg_windows  # noqa: E402


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return [
            "powershell",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            str(ROOT / "scripts" / "odin.ps1"),
        ]
    return [str(ROOT / "scripts" / "odin.sh")]


def build_bin(pkg: str, out_path: Path) -> None:
    cmd = [*odin_command(), "build", pkg, "-collection:dagda=.", f"-out:{out_path}"]
    p = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, encoding="utf-8", timeout=120)
    assert p.returncode == 0, f"build {pkg} failed:\n{p.stdout}\n{p.stderr}"


def wait_for_socket(sock_path: Path, proc: subprocess.Popen, timeout: float = 10.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise AssertionError(f"app exited early with code {proc.returncode}")
        if sock_path.exists():
            return
        time.sleep(0.05)
    raise TimeoutError(f"timed out waiting for driver socket {sock_path}")


def stop_process(proc: subprocess.Popen | None) -> None:
    if proc is None:
        return
    if proc.poll() is None and proc.stdin is not None:
        # A clean quit first: on Windows, terminate() is TerminateProcess,
        # which always exits 1.
        try:
            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            proc.wait(timeout=5)
        except (OSError, subprocess.TimeoutExpired):
            pass
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)


def client_call(client_bin: Path, sock: Path, *args: str) -> tuple[int, dict]:
    p = subprocess.run(
        [str(client_bin), str(sock), *args],
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=TIMEOUT,
    )
    out = p.stdout.strip()
    assert out, f"empty stdout from dagda-client {args}: rc={p.returncode} stderr={p.stderr!r}"
    return p.returncode, json.loads(out)


def inspect_role(client_bin: Path, sock: Path, role: str) -> str:
    rc, data = client_call(client_bin, sock, "inspect", role)
    assert rc == 0 and data.get("ok") is True, f"inspect {role} failed: {data}"
    elements = data.get("elements", [])
    assert len(elements) == 1, f"expected 1 element for role {role!r}, got {elements}"
    return elements[0]["text"]


def wait_for_role_text(client_bin: Path, sock: Path, role: str, expected: str, timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        last = inspect_role(client_bin, sock, role)
        if last == expected:
            return
        time.sleep(0.05)
    raise AssertionError(f"role {role!r} stayed {last!r}, expected {expected!r}")


def check_packaging_manifest() -> None:
    m = pkg_manifest.load(ROOT / "examples" / "url-scheme" / "package.json")
    assert m.id == "dev.dagda.UrlScheme"
    assert [(u.scheme, u.name) for u in m.url_schemes] == [("dagda-demo", "Dagda URL Demo link")]

    plist = plistlib.loads(plistlib.dumps(pkg_macos.info_plist(m)))
    assert plist["CFBundleURLTypes"] == [{
        "CFBundleTypeRole": "Editor",
        "CFBundleURLName": "dev.dagda.UrlScheme.dagda-demo",
        "CFBundleURLSchemes": ["dagda-demo"],
    }], plist

    desktop = pkg_linux.desktop_entry(m)
    assert "Exec=@PREFIX@/bin/url-scheme %u\n" in desktop, desktop
    assert "MimeType=x-scheme-handler/dagda-demo;\n" in desktop, desktop
    appimage_desktop = pkg_linux.desktop_entry(m, exec_target=m.executable, extra=[f"X-AppImage-Version={m.version}"])
    assert "Exec=url-scheme %u\n" in appimage_desktop, appimage_desktop
    assert "MimeType=x-scheme-handler/dagda-demo;\n" in appimage_desktop, appimage_desktop

    # The Dagda installer (the Windows default) registers what install.json
    # lists; dagda/installer/plan_test.odin checks the registry keys it writes.
    install = pkg_windows.install_manifest_dict(m, "url-scheme.ico", ["url-scheme.exe"], 1)
    assert install["url_schemes"] == [{"scheme": "dagda-demo", "name": "Dagda URL Demo link"}], install
    assert install["executable"] == "url-scheme.exe", install

    # The deprecated Inno Setup script still declares it too.
    iss = pkg_windows.inno_script(m, Path("C:/stage"), Path("C:/out"), "url-scheme.ico", sign=False)
    assert "ChangesAssociations=yes" in iss, iss
    assert 'Subkey: "Software\\Classes\\dagda-demo"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""' in iss, iss
    assert 'ValueData: "URL:Dagda URL Demo link"' in iss, iss
    assert 'ValueData: """{app}\\url-scheme.exe"" ""%1"""' in iss, iss


def main() -> int:
    check_packaging_manifest()

    with tempfile.TemporaryDirectory(prefix="dagda-url-e2e-") as raw_tmp:
        tmp = Path(raw_tmp)
        app_bin = tmp / f"url-scheme{EXE}"
        client_bin = tmp / f"dagda-client{EXE}"
        build_bin("examples/url-scheme", app_bin)
        build_bin("examples/dagda-client", client_bin)

        rt_dir = tmp / "rt"
        env = dict(os.environ)
        env["DAGDA_RUNTIME_DIR"] = str(rt_dir)
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")

        sock_path = tmp / "driver.sock"
        stderr_log = tmp / "first-stderr.txt"
        first_proc = None
        try:
            with open(stderr_log, "wb") as err_f:
                first_proc = subprocess.Popen(
                    [str(app_bin), "--socket", str(sock_path), "--control-stdin", "dagda-demo://launch/first"],
                    env=env,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.DEVNULL,
                    stderr=err_f,
                )
            wait_for_socket(sock_path, first_proc)

            # 1. Launch URL arrived before first frame.
            assert inspect_role(client_bin, sock_path, "url.scheme") == "Scheme: dagda-demo://"
            assert inspect_role(client_bin, sock_path, "url.last") == "dagda-demo://launch/first"
            assert inspect_role(client_bin, sock_path, "url.count") == "URLs received: 1"
            assert inspect_role(client_bin, sock_path, "url.activations") == "Second-instance launches: 0"

            # 2. Second launch forwards URL and exits 0 promptly.
            second = subprocess.run(
                [str(app_bin), "dagda-demo://second/item?id=42"],
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                timeout=TIMEOUT,
            )
            assert second.returncode == 0, f"second instance exited {second.returncode}: {second.stderr!r}"
            wait_for_role_text(client_bin, sock_path, "url.last", "dagda-demo://second/item?id=42")
            assert inspect_role(client_bin, sock_path, "url.count") == "URLs received: 2"
            assert inspect_role(client_bin, sock_path, "url.activations") == "Second-instance launches: 1"

            # 3. Third launch with no URL still activates the first instance and exits 0.
            third = subprocess.run(
                [str(app_bin)],
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                timeout=TIMEOUT,
            )
            assert third.returncode == 0, f"third instance exited {third.returncode}: {third.stderr!r}"
            wait_for_role_text(client_bin, sock_path, "url.activations", "Second-instance launches: 2")
            assert inspect_role(client_bin, sock_path, "url.last") == "dagda-demo://second/item?id=42"
            assert inspect_role(client_bin, sock_path, "url.count") == "URLs received: 2"

            # 4. Headless --snap with a launch URL does not touch the running instance.
            snap_png = tmp / "snap.png"
            snap_tree = tmp / "snap.json"
            snap = subprocess.run(
                [str(app_bin), "--snap", str(snap_png), "--tree", str(snap_tree), "dagda-demo://headless/snap"],
                env=env,
                capture_output=True,
                text=True,
                encoding="utf-8",
                timeout=TIMEOUT,
            )
            assert snap.returncode == 0, f"headless snap exited {snap.returncode}: {snap.stderr!r}"
            assert snap_png.is_file() and snap_png.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
            snap_data = json.loads(snap_tree.read_text(encoding="utf-8"))
            snap_last = next(e["text"] for e in snap_data["elements"] if e["role"] == "url.last")
            assert snap_last == "dagda-demo://headless/snap", snap_last
            # Running primary was unaffected by the headless snap.
            assert inspect_role(client_bin, sock_path, "url.activations") == "Second-instance launches: 2"

            # 5. Driver open-url op delivers URL on host thread and rejects malformed URLs.
            rc, reply = client_call(client_bin, sock_path, "open-url", "dagda-demo://driver/simulated")
            assert rc == 0 and reply == {
                "ok": True,
                "url": "dagda-demo://driver/simulated",
                "handled": True,
            }, reply
            assert inspect_role(client_bin, sock_path, "url.last") == "dagda-demo://driver/simulated"
            assert inspect_role(client_bin, sock_path, "url.count") == "URLs received: 3"

            rc_bad, reply_bad = client_call(client_bin, sock_path, "raw", '{"op":"open-url","url":"not-a-url"}')
            assert rc_bad != 0 and reply_bad.get("error") == "Malformed_Request", reply_bad
            assert inspect_role(client_bin, sock_path, "url.count") == "URLs received: 3"

            # 6. Clear button resets via ordinary invoke.
            rc_clr, clr = client_call(client_bin, sock_path, "invoke", "5", "activate")
            assert rc_clr == 0 and clr.get("ok") is True, clr
            assert inspect_role(client_bin, sock_path, "url.last") == "(none)"
            assert inspect_role(client_bin, sock_path, "url.count") == "URLs received: 0"
            assert inspect_role(client_bin, sock_path, "url.activations") == "Second-instance launches: 0"

            # Capture a PNG from the live app.
            cap_png = tmp / "live.png"
            rc_cap, cap = client_call(client_bin, sock_path, "capture", "--out", str(cap_png))
            assert rc_cap == 0 and cap.get("ok") is True, cap
            assert cap_png.is_file() and cap_png.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
        finally:
            stop_process(first_proc)

        assert first_proc is not None and first_proc.returncode == 0, (
            f"first instance exited {first_proc.returncode if first_proc else None}: "
            f"{stderr_log.read_text(errors='replace')}"
        )

        # 7. Stale socket recovery: leave a dead Unix socket on POSIX and verify fresh launch recovers.
        if not WINDOWS and hasattr(socket, "AF_UNIX"):
            rt_stale = tmp / "rt2"
            os.mkdir(rt_stale, 0o700)
            import hashlib
            h = hashlib.sha256(b"dev.dagda.UrlScheme").hexdigest()[:16]
            stale_sock = rt_stale / f"si-{h}.sock"
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.bind(str(stale_sock))
            s.close()
            assert stale_sock.exists()

            env2 = dict(env, DAGDA_RUNTIME_DIR=str(rt_stale))
            sock2 = tmp / "driver2.sock"
            p2 = None
            try:
                p2 = subprocess.Popen(
                    [str(app_bin), "--socket", str(sock2), "--control-stdin"],
                    env=env2,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.PIPE,
                )
                wait_for_socket(sock2, p2)
                fwd = subprocess.run(
                    [str(app_bin), "dagda-demo://after-stale"],
                    env=env2,
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    timeout=TIMEOUT,
                )
                assert fwd.returncode == 0, f"forward after stale failed: {fwd.stderr!r}"
                wait_for_role_text(client_bin, sock2, "url.last", "dagda-demo://after-stale")
            finally:
                stop_process(p2)

    print("e2e_url_scheme: all checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
