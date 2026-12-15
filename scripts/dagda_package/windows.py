"""Windows: an app folder with every DLL it needs, a zip, and an installer.

    <exe>-<version>-windows-x64/
      <exe>.exe  <exe>.ico
      SDL3.dll  freetype.dll  ...      found in --dll-dir (e.g. vcpkg bin)
      vcruntime140.dll ...             app-local Visual C++ runtime
      THIRD-PARTY.txt  licenses/

The installer is built with Inno Setup (free; ISCC.exe). It installs
per user by default, registers document types under
Software\\Classes, adds a Start menu entry and an uninstaller, and
upgrades in place because AppId stays the same across versions.
"""
from __future__ import annotations

import glob
import json
import os
import shutil
import subprocess
import zipfile
from pathlib import Path

from . import pe
from .icons import write_ico
from .manifest import Manifest
from .notices import add_static_notices
from .util import PackagingError, copy_file, env_value, fresh_dir, log, remove_output, run, write_text

# DLLs every supported Windows (10 1809+ / 11, x64) provides. They are
# never bundled. Anything else an app imports must be in the bundle.
OS_DLLS = {n.lower() for n in """
advapi32 avrt bcrypt cfgmgr32 combase comctl32 comdlg32 crypt32 d2d1 d3d11 d3d12
d3d9 d3dcompiler_47 dbghelp dcomp dinput8 dwmapi dwrite dxgi gdi32 gdiplus hid imm32
iphlpapi kernel32 kernelbase mf mfplat mfreadwrite mmdevapi msvcrt ncrypt netapi32
normaliz ntdll ole32 oleaut32 opengl32 powrprof propsys psapi rpcrt4 sechost secur32
setupapi shcore shell32 shlwapi sspicli ucrtbase user32 userenv uxtheme version
windowscodecs winhttp wininet winmm winspool.drv ws2_32 wtsapi32 xinput1_4
credui dnsapi imagehlp mpr msimg32 oleacc shfolder usp10 wintrust
""".split()}

# The Visual C++ runtime is not part of Windows; ship it app-locally
# (Microsoft permits redistributing these files from the VC redist folder).
VC_RUNTIME_PREFIXES = ("vcruntime140", "msvcp140", "concrt140", "vccorlib140")


def is_os_dll(name: str) -> bool:
    n = name.lower()
    if n.startswith(("api-ms-win-", "ext-ms-")):
        return True
    stem = n[:-4] if n.endswith(".dll") else n
    return stem in OS_DLLS or n in OS_DLLS


def parse_vswhere_paths(stdout: str) -> list[str]:
    """One installation path per line; paths contain spaces (C:\\Program Files\\...)."""
    return [line.strip() for line in stdout.splitlines() if line.strip()]


def vc_redist_dirs() -> list[Path]:
    dirs = []
    root = env_value("VCToolsRedistDir")
    roots = [root] if root else []
    vswhere = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / "Microsoft Visual Studio" / "Installer" / "vswhere.exe"
    if not roots and vswhere.is_file():
        p = subprocess.run([str(vswhere), "-latest", "-products", "*", "-property", "installationPath"],
                           capture_output=True, text=True)
        for inst in parse_vswhere_paths(p.stdout):
            roots += sorted(glob.glob(str(Path(inst) / "VC" / "Redist" / "MSVC" / "*")), reverse=True)
    for r in roots:
        dirs += [Path(d) for d in sorted(glob.glob(str(Path(r) / "x64" / "Microsoft.VC14*.CRT")), reverse=True)]
    return dirs


def dll_closure(exe: Path, search: list[Path]) -> dict[str, Path]:
    """{dll name: source path} for every non-OS DLL reachable from exe."""
    found: dict[str, Path] = {}
    queue = [exe]
    while queue:
        cur = queue.pop()
        for name in pe.read(cur).imports:
            key = name.lower()
            if is_os_dll(name) or key in found:
                continue
            for d in search:
                cand = d / name
                if not cand.is_file():
                    matches = [p for p in d.glob("*") if p.name.lower() == key] if d.is_dir() else []
                    cand = matches[0] if matches else cand
                if cand.is_file():
                    found[key] = cand
                    queue.append(cand)
                    break
            else:
                hint = (" — it is the Visual C++ runtime; install the MSVC build tools so its "
                        "redist folder can be found, or set VCToolsRedistDir") if key.startswith(VC_RUNTIME_PREFIXES) else ""
                raise PackagingError(f"{cur.name} imports {name}, which is not in Windows and was not found in "
                                     f"{', '.join(map(str, search)) or 'any --dll-dir'}{hint}")
    return found


def check_folder(folder: Path, system_dir: Path | None = None) -> list[str]:
    """Static proof the folder runs on a clean Windows: return unresolved imports.

    With `system_dir` (on Windows, %SystemRoot%\\System32), every import
    classified as part of Windows must also exist there, so the OS list is
    checked against the machine rather than trusted. API-set names
    (api-ms-win-*, ext-ms-*) are virtual and resolved by the loader.
    """
    present = {p.name.lower() for p in folder.iterdir() if p.is_file()}
    system = {p.name.lower() for p in system_dir.iterdir()} if system_dir else None
    problems = []
    for f in sorted(folder.iterdir()):
        if f.suffix.lower() not in (".exe", ".dll"):
            continue
        for name in pe.read(f).imports:
            key = name.lower()
            if key in present:
                continue
            if not is_os_dll(name):
                problems.append(f"{f.name} -> {name}")
            elif system is not None and not key.startswith(("api-ms-win-", "ext-ms-")) and key not in system:
                problems.append(f"{f.name} -> {name} (classified as part of Windows, but not in {system_dir})")
    return problems


def os_imports(folder: Path) -> list[str]:
    """Every import of the folder's binaries that is treated as part of Windows (for evidence logs)."""
    names = set()
    for f in folder.iterdir():
        if f.suffix.lower() in (".exe", ".dll"):
            names |= {n.lower() for n in pe.read(f).imports if is_os_dll(n)}
    return sorted(n for n in names if not n.startswith(("api-ms-win-", "ext-ms-")))


def _vcpkg_licenses(dll: Path) -> list[Path]:
    # <vcpkg>/installed/<triplet>/bin/x.dll; ownership lists live in
    # <vcpkg>/installed/vcpkg/info/<port>_<version>_<triplet>.list
    triplet_dir = dll.parent.parent
    info = triplet_dir.parent / "vcpkg" / "info"
    if not info.is_dir():
        return []
    rel = f"{triplet_dir.name}/bin/{dll.name}".lower()
    for lst in info.glob("*.list"):
        if rel in lst.read_text(errors="replace").lower().splitlines():
            port = lst.stem.split("_", 1)[0]
            c = triplet_dir / "share" / port / "copyright"
            return [c] if c.is_file() else []
    return []


def _iss_str(s: str) -> str:
    return s.replace("{", "{{").replace('"', '""')


def inno_script(m: Manifest, stage: Path, out: Path, icon: str, sign: bool,
                owned_files: list[str] | None = None) -> str:
    owned_files = owned_files or []
    base = f"{m.executable}-{m.version}-windows-x64-setup"
    lines = [
        "; Generated by dagda-package. Build with: ISCC.exe this-file.iss",
        "[Setup]",
        f"AppId={{{m.windows_app_id}",  # Inno wants the opening brace doubled
        f"AppName={_iss_str(m.name)}",
        f"AppVersion={m.version}",
        f"AppVerName={_iss_str(m.name)} {m.version}",
        f"AppPublisher={_iss_str(m.publisher)}",
        f"VersionInfoVersion={m.dotted_numeric_version}.0",
        f"VersionInfoDescription={_iss_str(m.name)} installer",
        f"DefaultDirName={{autopf}}\\{_iss_str(m.name)}",
        "DisableProgramGroupPage=yes",
        "PrivilegesRequired=lowest",
        "PrivilegesRequiredOverridesAllowed=dialog commandline",
        "ArchitecturesAllowed=x64compatible",
        "ArchitecturesInstallIn64BitMode=x64compatible",
        f"OutputDir={out}",
        f"OutputBaseFilename={base}",
        f"SetupIconFile={stage / icon}",
        f"UninstallDisplayIcon={{app}}\\{icon}",
        f"UninstallDisplayName={_iss_str(m.name)}",
        "Compression=lzma2",
        "SolidCompression=yes",
        "WizardStyle=modern",
        "CloseApplications=yes",
    ]
    if m.document_types or m.url_schemes:
        lines.append("ChangesAssociations=yes")
    if sign:
        lines += ["SignTool=dagda", "SignedUninstaller=yes"]
    lines += [
        "",
        "[Files]",
        f'Source: "{stage}\\*"; DestDir: "{{app}}"; Flags: ignoreversion recursesubdirs createallsubdirs',
        "",
        "[Icons]",
        f'Name: "{{autoprograms}}\\{_iss_str(m.name)}"; Filename: "{{app}}\\{m.executable}.exe"; IconFilename: "{{app}}\\{icon}"',
    ]
    if m.document_types or m.url_schemes:
        lines += ["", "[Registry]"]
        cls = "Software\\Classes"
        if m.document_types:
            # Inno doubles quotes inside a quoted value: ""x"" is the literal "x".
            open_cmd = f'""{{app}}\\{m.executable}.exe""' + (' ""%1""' if m.opens_files else "")
            for d in m.document_types:
                for ext in d.extensions:
                    progid = f"{m.id}.{ext}"
                    lines += [
                        f'Root: HKA; Subkey: "{cls}\\.{ext}\\OpenWithProgids"; ValueType: string; ValueName: "{progid}"; ValueData: ""; Flags: uninsdeletevalue',
                        f'Root: HKA; Subkey: "{cls}\\.{ext}"; ValueType: string; ValueName: ""; ValueData: "{progid}"; Flags: uninsdeletevalue',
                        f'Root: HKA; Subkey: "{cls}\\.{ext}"; ValueType: string; ValueName: "Content Type"; ValueData: "{d.mime}"; Flags: uninsdeletevalue',
                        f'Root: HKA; Subkey: "{cls}\\{progid}"; ValueType: string; ValueName: ""; ValueData: "{_iss_str(d.name)}"; Flags: uninsdeletekey',
                        f'Root: HKA; Subkey: "{cls}\\{progid}\\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{{app}}\\{icon},0"',
                        f'Root: HKA; Subkey: "{cls}\\{progid}\\shell\\open\\command"; ValueType: string; ValueName: ""; ValueData: "{open_cmd}"',
                    ]
        if m.url_schemes:
            url_cmd = f'""{{app}}\\{m.executable}.exe"" ""%1""'
            for u in m.url_schemes:
                lines += [
                    f'Root: HKA; Subkey: "{cls}\\{u.scheme}"; ValueType: string; ValueName: ""; ValueData: "URL:{_iss_str(u.name)}"; Flags: uninsdeletekey',
                    f'Root: HKA; Subkey: "{cls}\\{u.scheme}"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""',
                    f'Root: HKA; Subkey: "{cls}\\{u.scheme}\\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{{app}}\\{icon},0"',
                    f'Root: HKA; Subkey: "{cls}\\{u.scheme}\\shell\\open\\command"; ValueType: string; ValueName: ""; ValueData: "{url_cmd}"',
                ]
    lines += ["", upgrade_cleanup_code(owned_files)]
    return "\n".join(lines) + "\n"


OWNED_LIST = ".dagda-installed-files"


def owned_file_list(stage: Path) -> list[str]:
    """Relative Windows paths of every file this version installs, the list itself included."""
    files = {str(p.relative_to(stage)).replace("/", "\\") for p in stage.rglob("*") if p.is_file()}
    files.add(OWNED_LIST)
    return sorted(files, key=str.lower)


def _pascal_str(s: str) -> str:
    return "'" + s.replace("'", "''") + "'"


def upgrade_cleanup_code(owned_files: list[str]) -> str:
    """Inno [Code]: on upgrade, delete only files the previous version listed as its own
    and this version no longer ships. Nothing else in {app} is ever deleted."""
    checks = "\n".join(f"  if CompareText(F, {_pascal_str(f)}) = 0 then Result := True;" for f in owned_files)
    return f"""[Code]
function ShippedByThisVersion(F: String): Boolean;
begin
  Result := False;
{checks}
end;

function SafeRelative(F: String): Boolean;
begin
  Result := (F <> '') and (Pos('..', F) = 0) and (Pos(':', F) = 0) and (Pos('/', F) = 0)
    and (Copy(F, 1, 1) <> '\\');
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Lines: TArrayOfString;
  I: Integer;
  F: String;
begin
  if CurStep <> ssInstall then Exit;
  if not LoadStringsFromFile(ExpandConstant('{{app}}\\{OWNED_LIST}'), Lines) then Exit;
  for I := 0 to GetArrayLength(Lines) - 1 do
  begin
    F := Trim(Lines[I]);
    if SafeRelative(F) and not ShippedByThisVersion(F) then
    begin
      if DeleteFile(ExpandConstant('{{app}}\\') + F) then
        Log('Removed file from the previous version: ' + F);
    end;
  end;
end;
"""


def find_iscc(explicit: str | None) -> str | None:
    cands = [explicit] if explicit else []
    cands += [shutil.which("iscc") or "",
              str(Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / "Inno Setup 6" / "ISCC.exe"),
              str(Path(os.environ.get("LOCALAPPDATA", "")) / "Programs" / "Inno Setup 6" / "ISCC.exe")]
    for c in cands:
        if c and Path(c).is_file():
            return c
    return None


def find_signtool() -> str | None:
    w = shutil.which("signtool")
    if w:
        return w
    kits = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / "Windows Kits" / "10" / "bin"
    found = sorted(glob.glob(str(kits / "*" / "x64" / "signtool.exe")), reverse=True)
    return found[0] if found else None


def sign_command(cert_sha1: str | None, command_json: str | None, timestamp_url: str | None) -> list[str] | None:
    """The signing argv with "{file}" where the file goes, or None for unsigned."""
    if command_json:
        try:
            cmd = json.loads(command_json)
        except json.JSONDecodeError as e:
            raise PackagingError(f"the sign command must be a JSON array of strings: {e}")
        if not (isinstance(cmd, list) and all(isinstance(a, str) for a in cmd) and "{file}" in cmd):
            raise PackagingError('the sign command must be a JSON array of strings containing "{file}"')
        return cmd
    if cert_sha1:
        tool = find_signtool()
        if not tool:
            raise PackagingError("signtool.exe not found; install the Windows SDK")
        cmd = [tool, "sign", "/sha1", cert_sha1, "/fd", "sha256"]
        if timestamp_url:
            cmd += ["/tr", timestamp_url, "/td", "sha256"]
        return cmd + ["{file}"]
    return None


def _sign(cmd: list[str], f: Path, secrets: list[str]) -> None:
    run([str(f) if a == "{file}" else a for a in cmd], secrets=secrets)


def _inno_sign_param(cmd: list[str]) -> str:
    parts = []
    for a in cmd:
        if a == "{file}":
            parts.append("$f")
        elif " " in a or '"' in a:
            parts.append("$q" + a.replace('"', "") + "$q")
        else:
            parts.append(a)
    return "dagda=" + " ".join(parts)


def package(m: Manifest, binary: Path, out: Path, *, dll_dirs: list[Path], installer: bool = True,
            iscc: str | None = None, cert_sha1: str | None = None, sign_command_json: str | None = None,
            timestamp_url: str | None = None, require_installer: bool = False) -> dict[str, Path]:
    if not binary.is_file():
        raise PackagingError(f"binary not found: {binary}")
    top = f"{m.executable}-{m.version}-windows-x64"
    stage = fresh_dir(out / "staging" / top, out)
    exe = copy_file(binary, stage / f"{m.executable}.exe", 0o755)
    search = [binary.parent, *dll_dirs, *vc_redist_dirs()]
    dlls = dll_closure(binary, search)
    notices = [f"{m.name} {m.version} bundles the following third-party files.", ""]
    for key, src in sorted(dlls.items()):
        copy_file(src, stage / src.name, 0o755)
        notices.append(f"{src.name}  (from {src})")
        if key.startswith(VC_RUNTIME_PREFIXES):
            notices.append("    license: Microsoft Visual C++ runtime, a Distributable Code file redistributed "
                           "app-locally under the Microsoft Visual Studio license terms")
            continue
        lic = _vcpkg_licenses(src)
        for f in lic:
            name = f"{src.stem}--{f.name}"
            copy_file(f, stage / "licenses" / name, 0o644)
            notices.append(f"    license: licenses/{name}")
        if not lic:
            notices.append("    license: NOT FOUND by dagda-package; add it before distributing")
    log(f"bundled {len(dlls)} DLLs: {', '.join(sorted(p.name for p in dlls.values())) or 'none'}")
    icon = f"{m.executable}.ico"
    write_ico(m.icons, stage / icon)
    add_static_notices(notices, m, stage / "licenses", "licenses/", f"{m.executable}.exe")
    write_text(stage / "THIRD-PARTY.txt", "\n".join(notices) + "\n")
    owned = owned_file_list(stage)
    write_text(stage / OWNED_LIST, "\r\n".join(owned) + "\r\n")
    system_dir = Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32" if os.name == "nt" else None
    problems = check_folder(stage, system_dir)
    if problems:
        raise PackagingError("unresolved imports in the app folder:\n  " + "\n  ".join(problems))
    log(f"checked {top}: every import is bundled or part of Windows")

    sign_cmd = sign_command(cert_sha1, sign_command_json, timestamp_url)
    secrets = [a for a in (sign_cmd or []) if a not in ("{file}",)] if sign_command_json else []
    if sign_cmd:
        # Sign our executable and every bundled file that carries no signature yet.
        for f in sorted(stage.iterdir()):
            if f.suffix.lower() in (".exe", ".dll") and (f == exe or not pe.read(f).has_signature):
                _sign(sign_cmd, f, secrets)
    else:
        log("not signing: no certificate or sign command was given (unsigned build)")

    result = {"folder": stage}
    zpath = out / f"{top}.zip"
    remove_output(zpath, out)
    with zipfile.ZipFile(zpath, "w", zipfile.ZIP_DEFLATED) as z:
        for f in sorted(stage.rglob("*")):
            if f.is_file():
                z.write(f, Path(top) / f.relative_to(stage))
    result["zip"] = zpath
    log(f"wrote {zpath}")

    if installer:
        remove_output(out / f"{m.executable}-{m.version}-windows-x64-setup.exe", out)
        iss = write_text(out / "staging" / f"{m.executable}.iss", inno_script(m, stage, out, icon, bool(sign_cmd), owned))
        tool = find_iscc(iscc)
        if not tool:
            msg = "Inno Setup (ISCC.exe) not found; wrote the script but no installer"
            if require_installer:
                raise PackagingError(msg)
            log(msg)
        else:
            cmd = [tool, "/Qp"]
            if sign_cmd:
                cmd.append("/S" + _inno_sign_param(sign_cmd))
            run(cmd + [iss], secrets=secrets)
            setup = out / f"{m.executable}-{m.version}-windows-x64-setup.exe"
            if not setup.is_file():
                raise PackagingError(f"ISCC did not produce {setup}")
            result["installer"] = setup
            log(f"wrote {setup}")
    return result
