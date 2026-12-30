"""Linux: a relocatable prefix tree, an installer script and a tarball.

Layout (mirrors an install prefix, so install.sh is a copy):

    <exe>-<version>/
      install.sh  uninstall.sh  README.txt
      bin/<exe>                          launcher (sets font, app id)
      lib/<id>/<exe>                     the app, RUNPATH $ORIGIN
      lib/<id>/*.so.*                    bundled libraries, RUNPATH $ORIGIN
      lib/<id>/fonts/                    bundled font, when one is found
      share/applications/<id>.desktop
      share/mime/packages/<id>.xml
      share/icons/hicolor/<n>x<n>/apps/<id>.png
      share/doc/<id>/THIRD-PARTY.txt and licenses/
"""
from __future__ import annotations

import os
import platform
import re
import shutil
import subprocess
import tarfile
from pathlib import Path
from xml.sax.saxutils import escape

from .manifest import Manifest
from .notices import add_static_notices
from . import pdf as pdf_mod
from .util import PackagingError, copy_file, fresh_dir, log, remove_output, run, write_text

# Libraries the host system must provide; everything else the app links
# is bundled. Kept deliberately short, because a distribution's SDL3 may
# hard-link its whole display and audio stack: Ubuntu's links ALSA,
# PulseAudio, X11, Wayland, xkbcommon, libdecor, libdrm and libgbm, while
# Arch's opens them with dlopen(). Those client libraries have stable ABIs
# and are bundled, so the app starts even where they are absent.
#
# Left to the host:
# - glibc, which must match the system's dynamic loader;
# - the GL/EGL/Vulkan loaders, which must match the installed GPU driver
#   (SDL3 opens them with dlopen() when a window needs them);
# - libgcc_s and libstdc++, present on every glibc system and shared with
#   GPU drivers, which break if an older copy is loaded first.
HOST_LIBRARY_PATTERNS = [
    r"ld-linux.*", r"libc\.so.*", r"libm\.so.*", r"libdl\.so.*", r"libpthread\.so.*",
    r"librt\.so.*", r"libutil\.so.*", r"libresolv\.so.*", r"libanl\.so.*", r"libmvec\.so.*",
    r"libnsl\.so.*", r"libnss_.*", r"libthread_db\.so.*", r"libBrokenLocale\.so.*",
    r"libstdc\+\+\.so.*", r"libgcc_s\.so.*",
    r"libGL\.so.*", r"libGLX.*", r"libGLdispatch\.so.*", r"libOpenGL\.so.*", r"libEGL\.so.*",
    r"libGLES.*", r"libvulkan\.so.*",
]
_HOST_RE = re.compile("^(" + "|".join(HOST_LIBRARY_PATTERNS) + ")$")

FONT_DIRS = [
    "/usr/share/fonts/truetype/liberation",   # Debian, Ubuntu
    "/usr/share/fonts/liberation",            # Arch
    "/usr/share/fonts/liberation-sans",       # Fedora
    "/usr/share/fonts/truetype/liberation2",
]
FONT_FACES = ["LiberationSans-Regular.ttf", "LiberationSans-Bold.ttf",
              "LiberationSans-Italic.ttf", "LiberationSans-BoldItalic.ttf"]


def is_host_library(soname: str) -> bool:
    return bool(_HOST_RE.match(soname))


def parse_ldd(text: str) -> tuple[dict[str, Path], list[str]]:
    """Return ({soname: resolved path}, [sonames ldd could not find])."""
    found: dict[str, Path] = {}
    missing: list[str] = []
    for line in text.splitlines():
        line = line.strip()
        m = re.match(r"^(\S+)\s+=>\s+(not found|\S+)", line)
        if not m:
            continue
        name, target = Path(m.group(1)).name, m.group(2)
        if target == "not found":
            missing.append(name)
        else:
            found[name] = Path(target)
    return found, missing


def library_closure(binary: Path) -> dict[str, Path]:
    """Every shared library the binary needs that the app must carry."""
    proc = run(["ldd", binary], capture=True)
    found, missing = parse_ldd(proc.stdout)
    if missing:
        raise PackagingError(f"ldd could not resolve {', '.join(missing)} for {binary}; "
                             "install the development packages the app builds against")
    return {n: p for n, p in found.items() if not is_host_library(n)}


def _which(tool: str) -> str | None:
    return shutil.which(tool)


def owning_license_files(path: Path) -> list[Path]:
    """Best-effort: the distribution's license files for the package owning `path`."""
    real = Path(os.path.realpath(path))
    candidates = [str(real)]
    s = str(real)
    if s.startswith("/usr/"):
        candidates.append(s[4:])
    else:
        candidates.append("/usr" + s)
    if _which("dpkg-query"):
        for c in candidates:
            p = subprocess.run(["dpkg-query", "-S", c], capture_output=True, text=True)
            if p.returncode == 0 and p.stdout:
                pkg = p.stdout.split(":", 1)[0].strip()
                f = Path("/usr/share/doc") / pkg / "copyright"
                if f.is_file():
                    return [f]
    if _which("pacman"):
        p = subprocess.run(["pacman", "-Qqo", str(real)], capture_output=True, text=True)
        if p.returncode == 0:
            d = Path("/usr/share/licenses") / p.stdout.strip()
            if d.is_dir():
                return sorted(x for x in d.iterdir() if x.is_file())
    if _which("rpm"):
        p = subprocess.run(["rpm", "-qf", "--qf", "%{NAME}", str(real)], capture_output=True, text=True)
        if p.returncode == 0:
            d = Path("/usr/share/licenses") / p.stdout.strip()
            if d.is_dir():
                return sorted(x for x in d.iterdir() if x.is_file())
    return []


def owning_package(path: str | Path) -> str | None:
    """Best-effort: the distribution package (and source package) providing `path`, with versions.

    Recorded in THIRD-PARTY.txt so a publisher can meet source-availability
    terms (LGPL) for the exact versions bundled.
    """
    real = Path(os.path.realpath(path))
    s = str(real)
    candidates = [s, s[4:] if s.startswith("/usr/") else "/usr" + s]
    if _which("dpkg-query"):
        for c in candidates:
            p = subprocess.run(["dpkg-query", "-S", c], capture_output=True, text=True)
            if p.returncode == 0 and p.stdout:
                pkg = p.stdout.split(":", 1)[0].strip()
                q = subprocess.run(["dpkg-query", "-W", "-f",
                                    "${Package} ${Version} (source package ${source:Package} ${source:Version})", pkg],
                                   capture_output=True, text=True)
                if q.returncode == 0 and q.stdout.strip():
                    return q.stdout.strip()
    if _which("pacman"):
        p = subprocess.run(["pacman", "-Qo", str(real)], capture_output=True, text=True)
        if p.returncode == 0 and " is owned by " in p.stdout:
            return p.stdout.split(" is owned by ", 1)[1].strip()
    if _which("rpm"):
        p = subprocess.run(["rpm", "-qf", "--qf", "%{NAME} %{VERSION}-%{RELEASE} (source package %{SOURCERPM})",
                            str(real)], capture_output=True, text=True)
        if p.returncode == 0 and p.stdout.strip():
            return p.stdout.strip()
    return None


def find_fonts(spec: list[str]) -> list[Path]:
    fonts: list[Path] = []
    for entry in spec:
        if entry == "auto":
            for d in FONT_DIRS:
                regular = Path(d) / FONT_FACES[0]
                if regular.is_file():
                    fonts += [Path(d) / f for f in FONT_FACES if (Path(d) / f).is_file()]
                    break
            else:
                raise PackagingError(
                    "linux.fonts is \"auto\" but Liberation Sans was not found; install "
                    "fonts-liberation (Debian/Ubuntu), ttf-liberation (Arch) or "
                    "liberation-sans-fonts (Fedora), or list font files in linux.fonts")
        else:
            p = Path(entry)
            if not p.is_file():
                raise PackagingError(f"font not found: {p}")
            fonts.append(p)
    return fonts


def desktop_entry(m: Manifest, exec_target: str | None = None, extra: list[str] | None = None) -> str:
    """The .desktop file. exec_target defaults to the installed launcher, @PREFIX@/bin/<exe>."""
    target = exec_target if exec_target is not None else "@PREFIX@/bin/" + m.executable
    if m.url_schemes:
        exec_line = target + " %u"
    elif m.opens_files:
        exec_line = target + " %f"
    else:
        exec_line = target
    lines = [
        "[Desktop Entry]",
        "Type=Application",
        "Version=1.5",
        f"Name={m.name}",
        f"Comment={m.summary}",
        f"Exec={exec_line}",
        f"Icon={m.id}",
        "Terminal=false",
        f"StartupWMClass={m.id}",
    ]
    if m.categories:
        lines.append("Categories=" + ";".join(m.categories) + ";")
    mime_types = [d.mime for d in m.document_types] + [f"x-scheme-handler/{u.scheme}" for u in m.url_schemes]
    if mime_types:
        lines.append("MimeType=" + ";".join(mime_types) + ";")
    lines += extra or []
    return "\n".join(lines) + "\n"


def mime_xml(m: Manifest) -> str:
    out = ['<?xml version="1.0" encoding="UTF-8"?>',
           '<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">']
    for d in m.document_types:
        out.append(f'  <mime-type type="{escape(d.mime)}">')
        out.append(f"    <comment>{escape(d.name)}</comment>")
        for e in d.extensions:
            out.append(f'    <glob pattern="*.{escape(e)}"/>')
        out.append("  </mime-type>")
    out.append("</mime-info>")
    return "\n".join(out) + "\n"


def launcher(m: Manifest, font: str | None) -> str:
    font_block = ""
    if font:
        font_block = (
            f'if [ -z "${{DAGDA_FONT:-}}" ] && [ -f "$app_dir/fonts/{font}" ]; then\n'
            f'  DAGDA_FONT="$app_dir/fonts/{font}"; export DAGDA_FONT\n'
            "fi\n")
    return (
        "#!/bin/sh\n"
        f"# {m.name} {m.version} launcher, generated by dagda-package.\n"
        "set -e\n"
        'self=$(readlink -f "$0")\n'
        f'app_dir=$(dirname "$self")/../lib/{m.id}\n'
        + font_block +
        f'if [ -z "${{SDL_APP_ID:-}}" ]; then SDL_APP_ID={m.id}; export SDL_APP_ID; fi\n'
        f'exec "$app_dir/{m.executable}" "$@"\n')


INSTALL_SH = r"""#!/bin/sh
# Install @NAME@ @VERSION@ into a prefix. Generated by dagda-package.
#   sh install.sh                 installs for this user into ~/.local
#   sudo PREFIX=/usr/local sh install.sh   installs for every user
# Installing over an earlier version replaces it (see uninstall.sh).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
PREFIX=${PREFIX:-"$HOME/.local"}
APP_ID=@ID@
app_dir="$PREFIX/lib/$APP_ID"

if [ -f "$app_dir/uninstall.sh" ]; then
  echo "Replacing the installed copy in $app_dir"
  PREFIX="$PREFIX" DAGDA_KEEP_CACHES=1 sh "$app_dir/uninstall.sh"
fi

mkdir -p "$PREFIX"
list=$(mktemp)
trap 'rm -f "$list"' EXIT
(cd "$here" && find bin lib share -type f) > "$list"
while IFS= read -r rel; do
  mkdir -p "$PREFIX/$(dirname "$rel")"
  cp "$here/$rel" "$PREFIX/$rel"
  chmod "$( [ -x "$here/$rel" ] && echo 755 || echo 644 )" "$PREFIX/$rel"
done < "$list"

desktop="$PREFIX/share/applications/$APP_ID.desktop"
sed "s|@PREFIX@|$PREFIX|g" "$desktop" > "$desktop.tmp" && mv "$desktop.tmp" "$desktop"
chmod 644 "$desktop"

cp "$list" "$app_dir/installed-files"
echo "lib/$APP_ID/installed-files" >> "$app_dir/installed-files"
echo "lib/$APP_ID/uninstall.sh" >> "$app_dir/installed-files"
cp "$here/uninstall.sh" "$app_dir/uninstall.sh"

command -v update-mime-database >/dev/null 2>&1 && update-mime-database "$PREFIX/share/mime" || true
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q "$PREFIX/share/applications" || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -t "$PREFIX/share/icons/hicolor" || true

echo "Installed @NAME@ @VERSION@: $PREFIX/bin/@EXE@"
"""

UNINSTALL_SH = r"""#!/bin/sh
# Remove @NAME@ from a prefix. Generated by dagda-package.
set -eu
PREFIX=${PREFIX:-"$HOME/.local"}
app_dir="$PREFIX/lib/@ID@"
[ -f "$app_dir/installed-files" ] || { echo "@NAME@ is not installed in $PREFIX" >&2; exit 1; }
while IFS= read -r rel; do
  case "$rel" in */../*|../*|/*) continue ;; esac
  rm -f "$PREFIX/$rel"
done < "$app_dir/installed-files"
rmdir "$app_dir/fonts" "$app_dir" 2>/dev/null || true
if [ -z "${DAGDA_KEEP_CACHES:-}" ]; then
  command -v update-mime-database >/dev/null 2>&1 && update-mime-database "$PREFIX/share/mime" || true
  command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q "$PREFIX/share/applications" || true
fi
echo "Removed @NAME@ from $PREFIX"
"""


def _fill(template: str, m: Manifest) -> str:
    return (template.replace("@NAME@", m.name).replace("@VERSION@", m.version)
            .replace("@ID@", m.id).replace("@EXE@", m.executable))


def package(m: Manifest, binary: Path, out: Path, *, appimage: bool = True,
            tools_dir: Path | None = None, with_pdf: bool = False,
            pdf_helper: Path | None = None, pdfium_dir: Path | None = None) -> dict[str, Path]:
    if not binary.is_file():
        raise PackagingError(f"binary not found: {binary}")
    patchelf = _which("patchelf")
    if not patchelf:
        raise PackagingError("patchelf is required to package for Linux "
                             "(apt install patchelf / pacman -S patchelf / dnf install patchelf)")
    arch = platform.machine()
    top_name = f"{m.executable}-{m.version}-linux-{arch}"
    stage = fresh_dir(out / "staging" / top_name, out)
    app_dir = stage / "lib" / m.id
    doc_dir = stage / "share" / "doc" / m.id

    exe = copy_file(binary, app_dir / m.executable, 0o755)
    notices = [f"{m.name} {m.version} bundles the following third-party files.", ""]

    libs = library_closure(binary)
    for soname, src in sorted(libs.items()):
        dst = copy_file(Path(os.path.realpath(src)), app_dir / soname, 0o755)
        run([patchelf, "--set-rpath", "$ORIGIN", dst], quiet=True)
        lic = owning_license_files(src)
        notices.append(f"{soname}  (from {os.path.realpath(src)})")
        pkg = owning_package(src)
        if pkg:
            notices.append(f"    package: {pkg}")
        for f in lic:
            name = f"{soname}--{f.name}"
            copy_file(f, doc_dir / "licenses" / name, 0o644)
            notices.append(f"    license: share/doc/{m.id}/licenses/{name}")
        if not lic:
            notices.append("    license: NOT FOUND by dagda-package; add it before distributing")
    log(f"bundled {len(libs)} libraries: {', '.join(sorted(libs)) or 'none'}")

    # The app binary must look beside itself first.
    rp = run([patchelf, "--print-rpath", exe], capture=True, quiet=True).stdout.strip()
    if "$ORIGIN" not in rp.split(":"):
        run([patchelf, "--set-rpath", "$ORIGIN" + (":" + rp if rp else ""), exe], quiet=True)

    if with_pdf:
        helper_src = pdf_mod.resolve_pdf_helper(
            "linux", out / "staging" / pdf_mod.helper_name("linux"), pdf_helper=pdf_helper
        )
        pdfium_src = pdf_mod.pdfium_library_path("linux", pdfium_dir=pdfium_dir)
        helper_dst = copy_file(helper_src, app_dir / pdf_mod.helper_name("linux"), 0o755)
        pdfium_dst = copy_file(Path(os.path.realpath(pdfium_src)), app_dir / pdfium_src.name, 0o755)
        run([patchelf, "--set-rpath", "$ORIGIN", helper_dst], quiet=True)
        run([patchelf, "--set-rpath", "$ORIGIN", pdfium_dst], quiet=True)
        log(f"bundled PDF helper {helper_dst.name} and {pdfium_dst.name}")

    fonts = find_fonts(m.linux_fonts)
    for f in fonts:
        copy_file(f, app_dir / "fonts" / f.name, 0o644)
        notices.append(f"fonts/{f.name}  (from {f})")
    if fonts:
        for lf in owning_license_files(fonts[0]):
            name = f"fonts--{lf.name}"
            copy_file(lf, doc_dir / "licenses" / name, 0o644)
            notices.append(f"    license: share/doc/{m.id}/licenses/{name}")

    write_text(stage / "bin" / m.executable, launcher(m, fonts[0].name if fonts else None), 0o755)
    write_text(stage / "share" / "applications" / f"{m.id}.desktop", desktop_entry(m))
    if m.document_types:
        write_text(stage / "share" / "mime" / "packages" / f"{m.id}.xml", mime_xml(m))
    for size, png in m.icons.items():
        copy_file(png, stage / "share" / "icons" / "hicolor" / f"{size}x{size}" / "apps" / f"{m.id}.png", 0o644)
    add_static_notices(notices, m, doc_dir / "licenses", f"share/doc/{m.id}/licenses/", m.executable)
    if with_pdf:
        pdf_mod.add_pdf_notices(notices, doc_dir / "licenses", f"share/doc/{m.id}/licenses/")
    write_text(doc_dir / "THIRD-PARTY.txt", "\n".join(notices) + "\n")
    write_text(stage / "install.sh", _fill(INSTALL_SH, m), 0o755)
    write_text(stage / "uninstall.sh", _fill(UNINSTALL_SH, m), 0o755)
    write_text(stage / "README.txt",
               f"{m.name} {m.version}\n\n"
               "Install for this user:   sh install.sh\n"
               "Install for all users:   sudo PREFIX=/usr/local sh install.sh\n"
               "Remove:                  sh ~/.local/lib/" + m.id + "/uninstall.sh\n"
               f"Run without installing:  ./bin/{m.executable}\n")

    validator = _which("desktop-file-validate")
    if validator:
        probe = out / "staging" / f"{m.id}.desktop"
        probe.write_text(desktop_entry(m).replace("@PREFIX@", "/usr/local"))
        run([validator, probe])
        remove_output(probe, out)
    else:
        log("desktop-file-validate not found; skipping desktop entry validation")

    tarball = out / f"{top_name}.tar.gz"
    remove_output(tarball, out)
    with tarfile.open(tarball, "w:gz") as tf:
        tf.add(stage, arcname=top_name, filter=_tar_filter)
    log(f"wrote {tarball}")
    result = {"stage": stage, "tarball": tarball}
    if appimage:
        result["appimage"] = build_appimage(m, stage, out, arch, tools_dir)
    return result


APPRUN = """#!/bin/sh
# AppImage entry point, generated by dagda-package.
HERE=$(dirname "$(readlink -f "$0")")
exec "$HERE/usr/bin/@EXE@" "$@"
"""


def build_appimage(m: Manifest, stage: Path, out: Path, arch: str, tools_dir: Path | None) -> Path:
    """Wrap the staged prefix in an AppImage (one file; runs without installing)."""
    if arch != "x86_64":
        raise PackagingError(f"AppImage builds are pinned for x86_64 only (this host is {arch}); "
                             "pass --no-appimage")
    from .tools import appimage_tools
    tool, runtime = appimage_tools(tools_dir)
    appdir = fresh_dir(out / "staging" / f"{m.id}.AppDir", out)
    for part in ("bin", "lib", "share"):
        shutil.copytree(stage / part, appdir / "usr" / part, symlinks=True)
    entry = desktop_entry(m, exec_target=m.executable, extra=[f"X-AppImage-Version={m.version}"])
    write_text(appdir / "usr" / "share" / "applications" / f"{m.id}.desktop", entry)
    write_text(appdir / f"{m.id}.desktop", entry)
    write_text(appdir / "AppRun", APPRUN.replace("@EXE@", m.executable), 0o755)
    icon = m.icons[256] if 256 in m.icons else m.largest_icon()
    copy_file(icon, appdir / f"{m.id}.png", 0o644)
    os.symlink(f"{m.id}.png", appdir / ".DirIcon")
    target = out / f"{m.executable}-{m.version}-{arch}.AppImage"
    remove_output(target, out)
    env = {**os.environ, "ARCH": arch, "VERSION": m.version}
    # --appimage-extract-and-run lets appimagetool (itself an AppImage) run without FUSE.
    run([tool, "--appimage-extract-and-run", "--runtime-file", runtime, appdir, target], env=env)
    if not target.is_file():
        raise PackagingError(f"appimagetool did not produce {target}")
    os.chmod(target, 0o755)
    log(f"wrote {target}")
    return target


def _tar_filter(info: tarfile.TarInfo) -> tarfile.TarInfo:
    info.uid = info.gid = 0
    info.uname = info.gname = ""
    return info
