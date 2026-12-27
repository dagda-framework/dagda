"""Windows: an app folder with every DLL it needs, a zip, and an installer.

    <exe>-<version>-windows-x64/
      <exe>.exe  <exe>.ico
      SDL3.dll  freetype.dll  ...      found in --dll-dir (e.g. vcpkg bin)
      vcruntime140.dll ...             app-local Visual C++ runtime
      THIRD-PARTY.txt  licenses/

The installer is the Dagda installer (tools/dagda-setup, docs/installer.md):
setup.exe is a small stub followed by the app compressed with xz. It
installs per user, registers document types and URL schemes under
Software\\Classes, adds a Start menu entry and an uninstaller, and
upgrades in place because windows.app_id stays the same across versions.
installer_kind="inno" still builds an Inno Setup installer (ISCC.exe); it
is deprecated and goes in the next release.
"""
from __future__ import annotations

import glob
import hashlib
import json
import lzma
import os
import shutil
import struct
import subprocess
import zipfile
from collections.abc import Callable
from pathlib import Path

from . import pe
from .icons import write_ico
from .manifest import Manifest
from .notices import add_static_notices
from .util import PackagingError, copy_file, env_value, fresh_dir, log, remove_output, run, write_text

# DLLs every supported Windows (10 1903+ / 11, x64) provides. They are
# never bundled. Anything else an app imports must be in the bundle.
# icu: Windows' own ICU (10 1903+). Odin's core:time/timezone uses it on
# Windows, so any app reading or writing zip files imports it.
OS_DLLS = {n.lower() for n in """
advapi32 avrt bcrypt cfgmgr32 combase comctl32 comdlg32 crypt32 d2d1 d3d11 d3d12
d3d9 d3dcompiler_47 dbghelp dcomp dinput8 dwmapi dwrite dxgi gdi32 gdiplus hid imm32
iphlpapi kernel32 kernelbase mf mfplat mfreadwrite mmdevapi msvcrt ncrypt netapi32
normaliz ntdll ole32 oleaut32 opengl32 powrprof propsys psapi rpcrt4 sechost secur32
setupapi shcore shell32 shlwapi sspicli ucrtbase user32 userenv uxtheme version
windowscodecs winhttp wininet winmm winspool.drv ws2_32 wtsapi32 xinput1_4
credui dnsapi icu imagehlp mpr msimg32 oleacc shfolder usp10 wintrust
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
                    lines.append(
                        f'Root: HKA; Subkey: "{cls}\\.{ext}\\OpenWithProgids"; ValueType: string; ValueName: "{progid}"; ValueData: ""; Flags: uninsdeletevalue')
                    if not d.open_with_only:
                        # No uninsdeletevalue: [Code] removes these at uninstall
                        # only while they still point at this app.
                        lines += [
                            f'Root: HKA; Subkey: "{cls}\\.{ext}"; ValueType: string; ValueName: ""; ValueData: "{progid}"',
                            f'Root: HKA; Subkey: "{cls}\\.{ext}"; ValueType: string; ValueName: "Content Type"; ValueData: "{d.mime}"',
                        ]
                    lines += [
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
    lines += ["", upgrade_cleanup_code(owned_files, association_claims(m))]
    return "\n".join(lines) + "\n"


OWNED_LIST = ".dagda-installed-files"
INSTALL_MANIFEST_FILE = ".dagda-install.json"
FOOTER_MAGIC = b"DAGDASETUP\x00\x01"
ARCHIVE_MAGIC = b"DGAR\x00\x01"
ENTRY_MANIFEST = 0
ENTRY_UI_RUNTIME = 1
ENTRY_APP_FILE = 2


def install_manifest_dict(m: Manifest, icon: str, owned_files: list[str], total_bytes: int) -> dict:
    """Build install.json matching dagda/installer/manifest.odin."""
    return {
        "format": 1,
        "id": m.id,
        "name": m.name,
        "version": m.version,
        "publisher": m.publisher,
        "executable": f"{m.executable}.exe",
        "icon": icon,
        "app_id": m.windows_app_id,
        "opens_files": m.opens_files,
        "estimated_size_kb": max(1, (total_bytes + 1023) // 1024),
        "document_types": [
            {"name": d.name, "mime": d.mime, "extensions": list(d.extensions),
             "open_with_only": d.open_with_only}
            for d in m.document_types
        ],
        "url_schemes": [
            {"scheme": u.scheme, "name": u.name}
            for u in m.url_schemes
        ],
        "owned_files": list(owned_files),
    }


def build_archive(manifest_bytes: bytes, app_files: list[tuple[str, bytes]],
                  ui_files: list[tuple[str, bytes]] | None = None) -> bytes:
    """Pack install.json, reserved UI runtime entries, and app files into a solid xz archive."""
    ui_files = ui_files or []
    entries: list[tuple[int, str, bytes]] = [(ENTRY_MANIFEST, "install.json", manifest_bytes)]
    for rel, data in ui_files:
        entries.append((ENTRY_UI_RUNTIME, rel.replace("\\", "/"), data))
    for rel, data in app_files:
        entries.append((ENTRY_APP_FILE, rel.replace("\\", "/"), data))

    buf = bytearray()
    buf += ARCHIVE_MAGIC
    buf += struct.pack("<I", len(entries))
    for kind, rel, data in entries:
        rel_b = rel.encode("utf-8")
        if not rel_b or len(rel_b) > 4096:
            raise PackagingError(f"invalid archive entry path: {rel!r}")
        buf += struct.pack("<BHQ", kind, len(rel_b), len(data))
        buf += rel_b
        buf += data
    return lzma.compress(bytes(buf), format=lzma.FORMAT_XZ, preset=6)


def assemble_setup_exe(stub_bytes: bytes, archive_bytes: bytes) -> bytes:
    """Append the xz archive and 60-byte footer to the stub PE image, 8-byte aligned."""
    footer_len = 60
    pad = (8 - ((len(stub_bytes) + len(archive_bytes) + footer_len) % 8)) % 8
    archive_offset = len(stub_bytes) + pad
    sha = hashlib.sha256(archive_bytes).digest()
    footer = FOOTER_MAGIC + struct.pack("<QQ", archive_offset, len(archive_bytes)) + sha
    assert len(footer) == footer_len
    return stub_bytes + (b"\x00" * pad) + archive_bytes + footer


def odin_build_cmd(repo: Path, src: Path, out: Path, *extra: str) -> list[str]:
    """An "odin build" command line for a package that imports no SDL.

    On Windows this calls the pinned odin.exe directly: Windows PowerShell 5.1
    splits "-collection:dagda=..." at the colon when it is passed through
    "powershell -File scripts/odin.ps1", and these packages need none of the
    imgdec build odin.ps1 adds.
    """
    if os.name == "nt":
        try:
            version = json.loads((repo / "dagda.lock").read_text(encoding="utf-8"))["odin"]["version"]
        except (OSError, ValueError, KeyError) as e:
            raise PackagingError(f"cannot read the pinned Odin version from {repo / 'dagda.lock'}: {e}")
        odin = repo / ".tools" / f"odin-{version}" / "odin.exe"
        if not odin.is_file():
            raise PackagingError(f"pinned Odin is missing at {odin}; run scripts/setup-odin.ps1")
    else:
        odin = repo / "scripts" / "odin.sh"
    return [str(odin), "build", str(src), f"-collection:dagda={repo}", *extra, f"-out:{out}"]


def build_setup_ui(out_exe: Path, repo_root: Path | None = None) -> Path:
    """Build tools/installer-ui (the installer window) with the pinned Odin compiler.

    It links SDL3 like an app, so on Windows the imgdec library that
    scripts/odin.ps1 builds is built first, then odin.exe is called directly
    (see odin_build_cmd for why not through odin.ps1).
    """
    repo = repo_root or Path(__file__).resolve().parents[2]
    src = repo / "tools" / "installer-ui"
    if not src.is_dir():
        raise PackagingError(f"installer window source not found: {src}")
    out_exe.parent.mkdir(parents=True, exist_ok=True)
    imgdec = repo / "dagda" / "sdlhost" / "imgdec" / "build_windows.ps1"
    if imgdec.is_file():
        run(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(imgdec)])
    run(odin_build_cmd(repo, src, out_exe, "-o:speed", "-subsystem:windows"))
    if not out_exe.is_file():
        raise PackagingError(f"failed to build the installer window at {out_exe}")
    return out_exe


def setup_ui_files(ui_exe: Path, search: list[Path], icons: dict[int, Path], work: Path, out: Path,
                   sign: Callable[[Path], None] | None = None) -> list[tuple[str, bytes]]:
    """UI_Runtime entries: the window, every DLL it needs, and icon.png."""
    folder = fresh_dir(work, out)
    exe = copy_file(ui_exe, folder / "dagda-setup-ui.exe", 0o755)
    for src in dll_closure(ui_exe, search).values():
        copy_file(src, folder / src.name, 0o755)
    system_dir = Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32" if os.name == "nt" else None
    problems = check_folder(folder, system_dir)
    if problems:
        raise PackagingError("unresolved imports in the installer window:\n  " + "\n  ".join(problems))
    if sign is not None:
        for f in sorted(folder.iterdir()):
            if f.suffix.lower() in (".exe", ".dll") and (f == exe or not pe.read(f).has_signature):
                sign(f)
    # The window shows the icon at 96 points; prefer a 192px or larger image.
    usable = sorted(icons.items())
    if usable:
        size, png = next(((s, p) for s, p in usable if s >= 192), usable[-1])
        copy_file(Path(png), folder / "icon.png", 0o644)
    return [(f.name, f.read_bytes()) for f in sorted(folder.iterdir()) if f.is_file()]


def build_dagda_stub(out_exe: Path, repo_root: Path | None = None) -> Path:
    """Build tools/dagda-setup with the pinned Odin compiler."""
    repo = repo_root or Path(__file__).resolve().parents[2]
    src = repo / "tools" / "dagda-setup"
    if not src.is_dir():
        raise PackagingError(f"Dagda installer stub source not found: {src}")
    out_exe.parent.mkdir(parents=True, exist_ok=True)
    extra = ["-o:speed", "-subsystem:windows"] if os.name == "nt" else ["-o:speed"]
    run(odin_build_cmd(repo, src, out_exe, *extra))
    if not out_exe.is_file():
        raise PackagingError(f"failed to build Dagda installer stub at {out_exe}")
    return out_exe


def owned_file_list(stage: Path) -> list[str]:
    """Relative Windows paths of every file this version installs, the list itself included."""
    files = {str(p.relative_to(stage)).replace("/", "\\") for p in stage.rglob("*") if p.is_file()}
    files.add(OWNED_LIST)
    return sorted(files, key=str.lower)


def _pascal_str(s: str) -> str:
    return "'" + s.replace("'", "''") + "'"


def association_claims(m: Manifest) -> list[tuple[str, str, str, bool]]:
    """(extension key, ProgID, MIME type, open_with_only) for every document extension."""
    return [(f"Software\\Classes\\.{ext}", f"{m.id}.{ext}", d.mime, d.open_with_only)
            for d in m.document_types for ext in d.extensions]


def _release_if_owned_calls(claims: list[tuple[str, str, str, bool]]) -> str:
    return "\n".join(f"  ReleaseIfOwned({_pascal_str(key)}, {_pascal_str(progid)}, {_pascal_str(mime)});"
                     for key, progid, mime, _ in claims)


def upgrade_cleanup_code(owned_files: list[str], claims: list[tuple[str, str, str, bool]] | None = None) -> str:
    """Inno [Code]: on upgrade, delete only files the previous version listed as its own
    and this version no longer ships. Nothing else in {app} is ever deleted.

    It also does what dagda/installer/plan.odin's Delete_Value_If_Owned steps
    do: after install, an "open_with_only" extension gives up a default an
    earlier version claimed; at uninstall, a default extension's default and
    Content Type are removed only while they still point at this app."""
    claims = claims or []
    checks = "\n".join(f"  if CompareText(F, {_pascal_str(f)}) = 0 then Result := True;" for f in owned_files)
    post_install = _release_if_owned_calls([c for c in claims if c[3]])
    uninstall = _release_if_owned_calls([c for c in claims if not c[3]])
    return f"""[Code]
procedure DeleteValueIfOwned(Subkey, Name, Expected, Owner: String);
var
  CurDefault, Current: String;
begin
  if not RegQueryStringValue(HKA, Subkey, '', CurDefault) then Exit;
  if CompareText(CurDefault, Owner) <> 0 then Exit;
  if Name = '' then
    Current := CurDefault
  else if not RegQueryStringValue(HKA, Subkey, Name, Current) then
    Exit;
  if CompareText(Current, Expected) <> 0 then Exit;
  if RegDeleteValue(HKA, Subkey, Name) then
    Log('Removed ' + Subkey + ' value "' + Name + '"');
end;

// Content Type first: its check reads the default.
procedure ReleaseIfOwned(Subkey, ProgId, Mime: String);
begin
  DeleteValueIfOwned(Subkey, 'Content Type', Mime, ProgId);
  DeleteValueIfOwned(Subkey, '', ProgId, ProgId);
end;

procedure ReleaseOpenWithOnlyDefaults();
begin
{post_install}
end;

procedure ReleaseOwnedDefaults();
begin
{uninstall}
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then ReleaseOwnedDefaults();
end;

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
  if CurStep = ssPostInstall then ReleaseOpenWithOnlyDefaults();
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
            installer_kind: str = "dagda", setup_stub: Path | None = None,
            setup_ui: Path | None = None, with_setup_ui: bool = True,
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
        setup = out / f"{m.executable}-{m.version}-windows-x64-setup.exe"
        remove_output(setup, out)
        if installer_kind == "dagda":
            if setup_stub is not None:
                if not setup_stub.is_file():
                    raise PackagingError(f"setup stub not found: {setup_stub}")
                stub_path = setup_stub
            else:
                stub_path = build_dagda_stub(out / "staging" / "dagda-setup-stub.exe")

            # Verify the stub has no non-OS DLL imports so it runs on a clean machine.
            bad_stub_imports = [n for n in pe.read(stub_path).imports if not is_os_dll(n)]
            if bad_stub_imports:
                raise PackagingError(f"setup stub imports non-OS DLLs: {', '.join(bad_stub_imports)}")

            uninst_path = copy_file(stub_path, out / "staging" / "uninstall.exe", 0o755)
            if sign_cmd:
                _sign(sign_cmd, uninst_path, secrets)

            # Build the installer payload file list from stage, plus uninstall.exe
            # and .dagda-install.json (keeping the portable zip untouched).
            app_entries: dict[str, bytes] = {}
            for f in sorted(stage.rglob("*")):
                if f.is_file():
                    rel = str(f.relative_to(stage)).replace("\\", "/")
                    if rel != OWNED_LIST:
                        app_entries[rel] = f.read_bytes()
            app_entries["uninstall.exe"] = uninst_path.read_bytes()

            dagda_owned = sorted(
                {rel.replace("/", "\\") for rel in app_entries} | {OWNED_LIST, INSTALL_MANIFEST_FILE},
                key=str.lower,
            )
            owned_bytes = ("\r\n".join(dagda_owned) + "\r\n").encode("utf-8")
            total_bytes = sum(len(b) for b in app_entries.values()) + len(owned_bytes)
            manifest_dict = install_manifest_dict(m, icon, dagda_owned, total_bytes)
            manifest_bytes = (json.dumps(manifest_dict, indent=2) + "\n").encode("utf-8")

            app_entries[INSTALL_MANIFEST_FILE] = manifest_bytes
            app_entries[OWNED_LIST] = owned_bytes
            ordered_files = sorted(app_entries.items(), key=lambda kv: kv[0].lower())

            ui_files: list[tuple[str, bytes]] = []
            if setup_ui is not None:
                if not setup_ui.is_file():
                    raise PackagingError(f"installer window not found: {setup_ui}")
                ui_path: Path | None = setup_ui
            elif with_setup_ui and os.name == "nt":
                ui_path = build_setup_ui(out / "staging" / "dagda-setup-ui.exe")
            else:
                ui_path = None
                if with_setup_ui:
                    log("not building the installer window off Windows; setup.exe installs silently")
            if ui_path is not None:
                ui_files = setup_ui_files(
                    ui_path, search, m.icons, out / "staging" / "setup-ui", out,
                    (lambda f: _sign(sign_cmd, f, secrets)) if sign_cmd else None)
                log(f"installer window: {len(ui_files)} files")

            archive_bytes = build_archive(manifest_bytes, ordered_files, ui_files)
            setup.write_bytes(assemble_setup_exe(stub_path.read_bytes(), archive_bytes))
            if sign_cmd:
                _sign(sign_cmd, setup, secrets)
            result["installer"] = setup
            log(f"wrote {setup} ({len(archive_bytes)} bytes compressed)")
        elif installer_kind == "inno":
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
                if not setup.is_file():
                    raise PackagingError(f"ISCC did not produce {setup}")
                result["installer"] = setup
                log(f"wrote {setup}")
        else:
            raise PackagingError(f"unknown installer backend: {installer_kind!r}")
    return result
