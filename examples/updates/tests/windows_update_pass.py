"""The Windows pass of updates_e2e_test.py (#428).

Installs Dagda Updates 1.0.0 for the current user (with a Dagda setup.exe,
or laid out as an Inno Setup installer of v0.29.0 or earlier left it), then
lets the running app check, download and install 1.1.0, published as a
Dagda setup.exe, and relaunch. See the docstring of updates_e2e_test.py for
what is checked.
"""
from __future__ import annotations

import ctypes
import os
import shutil
import subprocess
import tempfile
import threading
import time
import winreg
import zipfile
from ctypes import wintypes
from pathlib import Path

APP_NAME = "Dagda Updates"
APP_GUID = "{E0B91390-4D00-4E1B-83CB-A3A716A7FD42}"  # examples/updates/package.json
UNINSTALL = r"Software\Microsoft\Windows\CurrentVersion\Uninstall"
DAGDA_KEY = UNINSTALL + "\\" + APP_GUID
INNO_KEY = UNINSTALL + "\\" + APP_GUID + "_is1"
SHELLS = {"powershell.exe", "pwsh.exe"}

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
TH32CS_SNAPPROCESS = 0x2
PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
PROCESS_TERMINATE = 0x0001
STILL_ACTIVE = 259


class PROCESSENTRY32W(ctypes.Structure):
    _fields_ = [
        ("dwSize", wintypes.DWORD),
        ("cntUsage", wintypes.DWORD),
        ("th32ProcessID", wintypes.DWORD),
        ("th32DefaultHeapID", ctypes.c_size_t),
        ("th32ModuleID", wintypes.DWORD),
        ("cntThreads", wintypes.DWORD),
        ("th32ParentProcessID", wintypes.DWORD),
        ("pcPriClassBase", wintypes.LONG),
        ("dwFlags", wintypes.DWORD),
        ("szExeFile", wintypes.WCHAR * 260),
    ]


kernel32.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
kernel32.CreateToolhelp32Snapshot.argtypes = [wintypes.DWORD, wintypes.DWORD]
kernel32.Process32FirstW.argtypes = [wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32W)]
kernel32.Process32NextW.argtypes = [wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32W)]
kernel32.OpenProcess.restype = wintypes.HANDLE
kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
kernel32.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
kernel32.TerminateProcess.argtypes = [wintypes.HANDLE, wintypes.UINT]
kernel32.CloseHandle.argtypes = [wintypes.HANDLE]


def processes() -> list[tuple[int, int, str]]:
    """(pid, parent pid, exe name) of every process, from a toolhelp snapshot."""
    snap = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
    if snap in (None, wintypes.HANDLE(-1).value):
        return []
    out = []
    try:
        e = PROCESSENTRY32W()
        e.dwSize = ctypes.sizeof(PROCESSENTRY32W)
        ok = kernel32.Process32FirstW(snap, ctypes.byref(e))
        while ok:
            out.append((e.th32ProcessID, e.th32ParentProcessID, e.szExeFile))
            ok = kernel32.Process32NextW(snap, ctypes.byref(e))
    finally:
        kernel32.CloseHandle(snap)
    return out


def pid_alive(pid: int) -> bool:
    # os.kill(pid, 0) would terminate the process on Windows.
    h = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
    if not h:
        return False
    try:
        code = wintypes.DWORD()
        return bool(kernel32.GetExitCodeProcess(h, ctypes.byref(code))) and code.value == STILL_ACTIVE
    finally:
        kernel32.CloseHandle(h)


def terminate(pid: int) -> None:
    h = kernel32.OpenProcess(PROCESS_TERMINATE, False, pid)
    if h:
        kernel32.TerminateProcess(h, 1)
        kernel32.CloseHandle(h)


class Watcher:
    """Records every process seen while it runs, polling a snapshot every 20 ms."""

    def __init__(self) -> None:
        self.seen: dict[int, tuple[int, str]] = {}
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._loop, daemon=True)
        self._thread.start()

    def _loop(self) -> None:
        while not self._stop.is_set():
            for pid, ppid, name in processes():
                self.seen.setdefault(pid, (ppid, name))
            time.sleep(0.02)

    def stop(self) -> None:
        self._stop.set()
        self._thread.join()

    def descendants(self, root: int) -> list[tuple[int, int, str]]:
        found, frontier = [], {root}
        while frontier:
            nxt = set()
            for pid, (ppid, name) in self.seen.items():
                if ppid in frontier and pid not in {f[0] for f in found} and pid != root:
                    found.append((pid, ppid, name))
                    nxt.add(pid)
            frontier = nxt
        return found


def reg_values(path: str, root=winreg.HKEY_CURRENT_USER) -> dict | None:
    try:
        with winreg.OpenKey(root, path) as k:
            out, i = {}, 0
            while True:
                try:
                    name, value, _ = winreg.EnumValue(k, i)
                except OSError:
                    return out
                out[name] = value
                i += 1
    except FileNotFoundError:
        return None


def lay_out_inno_install(zip_path: Path, install_dir: Path, version: str) -> None:
    """What a per-user install by the Inno Setup installers (v0.29.0 and
    earlier) left behind, with no Inno Setup: the app folder, the
    .dagda-installed-files list, Inno's uninstaller files (stand-ins, never
    run) and the HKCU Uninstall\\<app_id>_is1 key with the values Inno
    writes. That is everything the takeover reads or removes (#428)."""
    with zipfile.ZipFile(zip_path) as z:
        top = z.namelist()[0].split("/", 1)[0]
        for info in z.infolist():
            rel = info.filename.split("/", 1)[1] if "/" in info.filename else ""
            if not rel or info.is_dir():
                continue
            dest = install_dir / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(z.read(info))
    assert top.endswith(f"-{version}-windows-x64"), top
    owned = sorted({str(p.relative_to(install_dir)) for p in install_dir.rglob("*") if p.is_file()}
                   | {".dagda-installed-files"}, key=str.lower)
    (install_dir / ".dagda-installed-files").write_bytes(("\r\n".join(owned) + "\r\n").encode("utf-8"))
    (install_dir / "unins000.exe").write_text("stand-in for the Inno Setup uninstaller")
    (install_dir / "unins000.dat").write_text("stand-in for the Inno Setup uninstall log")
    uninstaller = install_dir / "unins000.exe"
    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, INNO_KEY) as k:
        for name, value in (("DisplayName", f"{APP_NAME} {version}"), ("DisplayVersion", version),
                            ("Publisher", "Dagda contributors"), ("InstallLocation", f"{install_dir}\\"),
                            ("Inno Setup: App Path", str(install_dir)), ("Inno Setup: Setup Version", "6.4.3"),
                            ("UninstallString", f'"{uninstaller}"'),
                            ("QuietUninstallString", f'"{uninstaller}" /SILENT')):
            winreg.SetValueEx(k, name, 0, winreg.REG_SZ, value)


def run(args, installed_by: str, m) -> None:
    m.log(f"windows: 1.0.0 installed by the {installed_by} installer, updated by a Dagda setup.exe")
    local = Path(os.environ["LOCALAPPDATA"])
    install_dir = local / "Programs" / APP_NAME
    if install_dir.exists():
        raise AssertionError(f"{install_dir} already exists; refusing to install over it")
    for key in (DAGDA_KEY, INNO_KEY):
        if reg_values(key) is not None:
            raise AssertionError(f"HKCU\\{key} already exists; refusing to change another install")
        if reg_values(key, winreg.HKEY_LOCAL_MACHINE) is not None:
            raise AssertionError(f"HKLM\\{key} exists (a machine-wide install); this test needs a clean host")

    tmp = Path(tempfile.mkdtemp(prefix="dagda-updates-e2e-"))
    temp_dir = tmp / "Temp"  # the app's and installer's %TEMP%
    temp_dir.mkdir()
    sock = tmp / "app.sock"
    app = None
    new_pid = 0
    site = None
    ok = False
    try:
        client = Path(args.client).resolve() if args.client else tmp / "dagda-client.exe"
        if not args.client:
            m.run([*m.ODIN_CMD, "build", m.ROOT / "examples" / "dagda-client", "-collection:dagda=" + str(m.ROOT),
                   f"-out:{client}"], cwd=m.ROOT)
        out = m.run(m.PACKAGER + ["update-keygen", "--out", tmp / "keys"]).stdout
        public = next(l for l in out.splitlines() if l.startswith("public key: ")).split(": ", 1)[1].strip()
        key_file = tmp / "keys" / "update-signing-key.txt"

        v1 = m.build_app(tmp / "build-1.0.0", "1.0.0", public)
        v2 = m.build_app(tmp / "build-1.1.0", "1.1.0", public)
        common = ["windows", "--manifest", m.PACKAGE_JSON, "--dll-dir", args.dll_dir, "--no-setup-ui"]
        m.run(m.PACKAGER + common + ["--binary", v1, "--version", "1.0.0", "--out", tmp / "dist-1.0.0"])
        m.run(m.PACKAGER + common + ["--binary", v2, "--version", "1.1.0", "--out", tmp / "dist-1.1.0", "--update"])
        fragment = tmp / "dist-1.1.0" / "update-windows-x64.json"
        m.run(m.PACKAGER + ["update-manifest", "--manifest", m.PACKAGE_JSON, "--version", "1.1.0", "--fragment", fragment,
                            "--notes", "The Windows end-to-end release", "--max-age", "30d",
                            "--key-file", key_file, "--public-key", public, "--out", tmp / "site"])
        m.run(m.PACKAGER + ["update-verify", "--dir", tmp / "site", "--public-key", public, "--app-id", m.APP_ID])

        # 1. Install 1.0.0 for the current user, as a person would, or as an
        #    Inno Setup installer of v0.29.0 or earlier left it.
        if installed_by == "inno":
            lay_out_inno_install(next((tmp / "dist-1.0.0").glob("*-windows-x64.zip")), install_dir, "1.0.0")
        else:
            log1 = tmp / "install-1.0.0.log"
            setup1 = next((tmp / "dist-1.0.0").glob("*-setup.exe"))
            code = subprocess.run([str(setup1), "--silent", "--log", str(log1)], timeout=300).returncode
            if code != 0:
                raise AssertionError(f"installing 1.0.0 exited {code}:\n" + (log1.read_text(errors="replace") if log1.exists() else ""))
        exe = install_dir / "updates.exe"
        assert exe.is_file(), f"{exe} was not installed"
        assert (install_dir / ".dagda-installed-files").is_file()
        if installed_by == "inno":
            inno = reg_values(INNO_KEY)
            assert inno and inno.get("DisplayVersion") == "1.0.0", inno
            assert reg_values(DAGDA_KEY) is None
        else:
            assert reg_values(DAGDA_KEY)["DisplayVersion"] == "1.0.0"
        m.log(f"1.0.0 installed in {install_dir}")

        # 2. Run it, check, download.
        site = m.Site(tmp / "site")
        artifact_path = next(p for p in site.files if p not in ("/update.json", "/update.json.sig"))
        artifact = site.files[artifact_path]
        pid_file = tmp / "app.pid"
        env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy", TEMP=str(temp_dir), TMP=str(temp_dir),
                   DAGDA_UPDATES_EXAMPLE_URL=site.url("update.json"), DAGDA_UPDATES_EXAMPLE_PID_FILE=str(pid_file),
                   DAGDA_UPDATES_EXAMPLE_STATE_DIR=str(tmp / "state"))
        app_log = open(tmp / "app.log", "w")
        app = subprocess.Popen([str(exe), "--socket", str(sock)], env=env, stdout=app_log, stderr=subprocess.STDOUT,
                               stdin=subprocess.DEVNULL, cwd=tmp)
        m.wait_for(lambda: sock.exists(), "the installed 1.0.0 listens on its socket")
        c = m.Client(client, sock)
        assert c.element("updates.version")["text"] == "Dagda Updates 1.0.0"
        c.invoke("updates.check")
        s = c.wait_state({"available"}, "check")
        assert s["version"] == "1.1.0", s
        c.invoke("updates.download")
        s = c.wait_state({"ready"}, "download", timeout=120)
        assert s["downloaded"] == len(artifact), s
        downloads = [f for f in temp_dir.glob("dagda-update-*/update-1.1.0*.exe") if f.stat().st_size == len(artifact)]
        assert len(downloads) == 1, f"downloads: {list(temp_dir.rglob('*'))}"
        download_dir, setup_name = downloads[0].parent, downloads[0].name

        # 3. Restart to update, watching every process started meanwhile.
        old_pid = app.pid
        watcher = Watcher()
        try:
            c.invoke("updates.install")
            code = app.wait(timeout=60)
            assert code == 0, f"the old version exits 0 after installing, got {code}"
            m.wait_for(lambda: pid_file.exists() and pid_file.read_text().strip().isdigit()
                       and int(pid_file.read_text()) != old_pid and sock.exists(), "the relaunched version listens", 120)
            new_pid = int(pid_file.read_text())
            time.sleep(0.2)
        finally:
            watcher.stop()
        tree = watcher.descendants(old_pid)
        m.log("processes started by 1.0.0: " + ", ".join(f"{n} (pid {p}, parent {pp})" for p, pp, n in tree))
        shells = [t for t in tree if t[2].lower() in SHELLS]
        assert not shells, f"the update started a shell: {shells}"
        setups = [t for t in tree if t[2].lower() == setup_name.lower() and t[1] == old_pid]
        assert setups, f"the downloaded setup.exe was not started by the app: {tree}"
        assert any(p == new_pid and pp == setups[0][0] for p, pp, _ in tree), \
            f"the relaunched app (pid {new_pid}) was not started by setup.exe (pid {setups[0][0]}): {tree}"
        m.log("no powershell.exe; the app started setup.exe, which started 1.1.0")

        m.wait_for(lambda: m._quiet_version(c) == "Dagda Updates 1.1.0", "the relaunched app reports 1.1.0")
        entry = reg_values(DAGDA_KEY)
        assert entry and entry.get("DisplayVersion") == "1.1.0", entry
        assert entry["InstallLocation"].rstrip("\\").lower() == str(install_dir).lower(), entry
        assert (install_dir / "uninstall.exe").is_file()
        if installed_by == "inno":
            for f in ("unins000.exe", "unins000.dat"):
                assert not (install_dir / f).exists(), f"{f} survived the takeover"
            assert reg_values(INNO_KEY) is None, "the Inno Setup uninstall key survived the takeover"
            m.log("Inno install taken over: same folder, Inno uninstaller and _is1 key gone, Dagda entry 1.1.0")
        if download_dir.exists():
            left = {p.name for p in download_dir.iterdir()}
            assert left <= {".dagda-update-done", setup_name}, f"setup.exe did not empty its download folder: {left}"

        # 4. The next check removes the finished download folder.
        def checked_and_swept() -> bool:
            c.invoke("updates.check")
            c.wait_state({"up_to_date"}, "check after the update")
            return not download_dir.exists()
        m.wait_for(checked_and_swept, "the next check removes the finished download folder", 30)
        m.log("relaunched 1.1.0 is up to date; the download folder is gone")
        ok = True
    finally:
        if app and app.poll() is None:
            app.kill()
            app.wait()
        if new_pid and pid_alive(new_pid):
            terminate(new_pid)
            m.wait_for(lambda: not pid_alive(new_pid), "the relaunched app exits", 10)
        if site:
            site.stop()
        uninstall(install_dir, m)
        if not ok and (tmp / "app.log").exists():
            m.log("app log:\n" + (tmp / "app.log").read_text(errors="replace"))
        for logf in sorted(temp_dir.glob("*-update.log")):
            m.log(f"{logf.name}:\n" + logf.read_text(errors="replace"))
        if args.keep or not ok:
            m.log(f"kept {tmp}")
        else:
            shutil.rmtree(tmp, ignore_errors=True)
    m.log(f"windows ({installed_by} -> dagda): PASS")


def uninstall(install_dir: Path, m) -> None:
    """Remove what this pass installed, with the app's own uninstaller."""
    exe = install_dir / "updates.exe"
    if (install_dir / "uninstall.exe").is_file():
        subprocess.run([str(install_dir / "uninstall.exe"), "--silent"], timeout=120)
    elif (install_dir / "unins000.exe").is_file() and reg_values(INNO_KEY) is not None:
        # The laid-out Inno install was not taken over: remove what this pass made.
        shutil.rmtree(install_dir, ignore_errors=True)
        winreg.DeleteKey(winreg.HKEY_CURRENT_USER, INNO_KEY)
    deadline = time.monotonic() + 60
    while exe.exists() and time.monotonic() < deadline:
        time.sleep(0.25)
    if exe.exists():
        raise AssertionError(f"{exe} is still installed after uninstalling")
    # uninstall.exe finishes from a temporary copy; give it time for the registry.
    while any(reg_values(k) is not None for k in (DAGDA_KEY, INNO_KEY)) and time.monotonic() < deadline + 30:
        time.sleep(0.25)
    for key in (DAGDA_KEY, INNO_KEY):
        if reg_values(key) is not None:
            raise AssertionError(f"HKCU\\{key} is left after uninstalling")
    try:
        install_dir.rmdir()
    except OSError:
        pass
    m.log("uninstalled")
