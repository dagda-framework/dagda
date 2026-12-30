"""macOS: an .app bundle, optionally signed, a .dmg, optionally notarized.

    <Name>.app/Contents/
      Info.plist
      MacOS/<exe>
      Frameworks/*.dylib     every non-system dylib, rewritten to load
                             through @executable_path / @loader_path
      Resources/<exe>.icns
      Resources/THIRD-PARTY.txt and licenses/

Signing is ad hoc ("-") unless an identity is given. Ad hoc signing is
enough to run on the machine that built it and on Apple Silicon CI;
Gatekeeper on another Mac accepts only a Developer ID signature that
Apple has notarized.
"""
from __future__ import annotations

import json
import os
import plistlib
import re
import shutil
from pathlib import Path

from .icons import write_icns
from .manifest import Manifest
from .notices import add_static_notices
from . import pdf as pdf_mod
from .util import PackagingError, copy_file, env_value, fresh_dir, log, make_writable, remove_output, run, write_text

SYSTEM_PREFIXES = ("/usr/lib/", "/System/")


def info_plist(m: Manifest) -> dict:
    plist = {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleDisplayName": m.name,
        "CFBundleExecutable": m.executable,
        "CFBundleIconFile": f"{m.executable}.icns",
        "CFBundleIdentifier": m.id,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": m.name[:15],
        "CFBundlePackageType": "APPL",
        # The marketing version may carry a pre-release tag; the build
        # version must be numeric and must grow with every release.
        "CFBundleShortVersionString": m.version,
        "CFBundleVersion": m.dotted_numeric_version,
        "LSApplicationCategoryType": m.macos_category,
        "LSMinimumSystemVersion": m.macos_minimum_system_version,
        "NSHighResolutionCapable": True,
        "NSHumanReadableCopyright": f"© {m.publisher}",
    }
    if m.document_types:
        # An "open_with_only" type belongs to another app: rank Alternate so
        # Launch Services never picks this app as its default, and import
        # its UTI rather than export it.
        plist["CFBundleDocumentTypes"] = [{
            "CFBundleTypeName": d.name,
            "CFBundleTypeRole": "Editor",
            "LSHandlerRank": "Alternate" if d.open_with_only else "Owner",
            "LSItemContentTypes": [d.uti],
        } for d in m.document_types]

        def declaration(d) -> dict:
            return {
                "UTTypeIdentifier": d.uti,
                "UTTypeDescription": d.name,
                "UTTypeConformsTo": ["public.data"],
                "UTTypeTagSpecification": {
                    "public.filename-extension": d.extensions,
                    "public.mime-type": [d.mime],
                },
            }
        exported = [declaration(d) for d in m.document_types if not d.open_with_only]
        imported = [declaration(d) for d in m.document_types if d.open_with_only]
        if exported:
            plist["UTExportedTypeDeclarations"] = exported
        if imported:
            plist["UTImportedTypeDeclarations"] = imported
    if m.url_schemes:
        plist["CFBundleURLTypes"] = [{
            "CFBundleTypeRole": "Editor",
            "CFBundleURLName": f"{m.id}.{u.scheme}",
            "CFBundleURLSchemes": [u.scheme],
        } for u in m.url_schemes]
    return plist


def parse_otool_l(text: str) -> list[str]:
    """Install names from `otool -L` output, minus the header line(s)."""
    names = []
    for line in text.splitlines():
        if not line.startswith(("\t", " ")):
            continue
        m = re.match(r"^\s+(.+?) \(compatibility version", line)
        if m:
            names.append(m.group(1))
    return names


def _rpaths(binary: Path) -> list[str]:
    out = run(["otool", "-l", binary], capture=True, quiet=True).stdout
    return re.findall(r"cmd LC_RPATH\n\s+cmdsize \d+\n\s+path (.+?) \(offset", out)


def _resolve(name: str, loader: Path, exe: Path, rpaths: list[str]) -> Path | None:
    def sub(p: str) -> str:
        return (p.replace("@loader_path", str(loader.parent))
                .replace("@executable_path", str(exe.parent)))
    if name.startswith("@rpath/"):
        for rp in rpaths:
            cand = Path(sub(rp)) / name[len("@rpath/"):]
            if cand.exists():
                return cand
        return None
    cand = Path(sub(name))
    return cand if cand.exists() else None


def dylib_closure(exe: Path) -> dict[str, Path]:
    """{basename: real path} for every non-system dylib reachable from exe."""
    found: dict[str, Path] = {}
    queue = [exe]
    seen: set[str] = set()
    while queue:
        cur = queue.pop()
        key = os.path.realpath(cur)
        if key in seen:
            continue
        seen.add(key)
        rpaths = _rpaths(cur) + _rpaths(exe)
        names = parse_otool_l(run(["otool", "-L", cur], capture=True, quiet=True).stdout)
        for name in names:
            if name.startswith(SYSTEM_PREFIXES):
                continue
            if cur != exe and Path(name).name == Path(cur).name:
                continue  # a dylib's own install name
            path = _resolve(name, cur, exe, rpaths)
            if path is None:
                raise PackagingError(f"{cur} needs {name}, which could not be found")
            add_unique(found, Path(name).name, Path(os.path.realpath(path)), cur)
            queue.append(path)
    return found


def add_unique(found: dict[str, Path], base: str, real: Path, needed_by: Path) -> None:
    """Record a dylib by basename; two different files with one basename cannot share Frameworks/."""
    prev = found.get(base)
    if prev is not None and prev != real:
        raise PackagingError(
            f"two different libraries are both named {base}: {prev} and {real} (needed by {needed_by}). "
            "Bundling would silently replace one with the other; rebuild so the app links a single copy")
    found[base] = real


def _brew_license_files(dylib: Path) -> list[Path]:
    # /opt/homebrew/Cellar/<formula>/<version>/lib/libx.dylib
    parts = dylib.parts
    if "Cellar" in parts:
        i = parts.index("Cellar")
        keg = Path(*parts[: i + 3])
        return sorted(p for p in keg.iterdir()
                      if p.is_file() and re.match(r"(?i)^(license|copying|copyright|notice)", p.name))
    return []


def _rewrite(app: Path, m: Manifest, libs: dict[str, Path]) -> None:
    exe = app / "Contents" / "MacOS" / m.executable
    frameworks = app / "Contents" / "Frameworks"
    targets = [exe] + [frameworks / b for b in libs]
    for t in targets:
        make_writable(t)
        is_exe = t == exe
        if not is_exe:
            run(["install_name_tool", "-id", f"@rpath/{t.name}", t], quiet=True)
        names = parse_otool_l(run(["otool", "-L", t], capture=True, quiet=True).stdout)
        for name in names:
            base = Path(name).name
            if base in libs and not (not is_exe and base == t.name):
                new = (f"@executable_path/../Frameworks/{base}" if is_exe else f"@loader_path/{base}")
                if name != new:
                    run(["install_name_tool", "-change", name, new, t], quiet=True)
        # Drop build-machine rpaths so nothing can resolve outside the bundle.
        for rp in _rpaths(t):
            if not rp.startswith(("@executable_path", "@loader_path")):
                run(["install_name_tool", "-delete_rpath", rp, t], quiet=True)


def check_bundle(app: Path) -> None:
    """Every load command in the bundle points at the system or inside the bundle."""
    bad = []
    for f in [*(app / "Contents" / "MacOS").iterdir(), *(app / "Contents" / "Frameworks").glob("*.dylib")]:
        for name in parse_otool_l(run(["otool", "-L", f], capture=True, quiet=True).stdout):
            if name.startswith(SYSTEM_PREFIXES) or name.startswith(("@executable_path/", "@loader_path/", "@rpath/")):
                if name.startswith(("@executable_path/", "@loader_path/")):
                    target = _resolve(name, f, app / "Contents" / "MacOS" / "x", [])
                    if target is None or app.resolve() not in target.resolve().parents:
                        bad.append(f"{f.name} -> {name}")
                continue
            bad.append(f"{f.name} -> {name}")
    if bad:
        raise PackagingError("the bundle still loads code from outside itself:\n  " + "\n  ".join(bad))
    log(f"checked {app.name}: every dylib reference stays inside the bundle or the OS")


def _rewrite_pdf_helper(helper_dst: Path, pdfium_dst: Path) -> None:
    make_writable(pdfium_dst)
    run(["install_name_tool", "-id", f"@rpath/{pdfium_dst.name}", pdfium_dst], quiet=True)
    for rp in _rpaths(pdfium_dst):
        if not rp.startswith(("@executable_path", "@loader_path")):
            run(["install_name_tool", "-delete_rpath", rp, pdfium_dst], quiet=True)

    make_writable(helper_dst)
    names = parse_otool_l(run(["otool", "-L", helper_dst], capture=True, quiet=True).stdout)
    for name in names:
        if Path(name).name == pdfium_dst.name:
            new = f"@executable_path/{pdfium_dst.name}"
            if name != new:
                run(["install_name_tool", "-change", name, new, helper_dst], quiet=True)
    for rp in _rpaths(helper_dst):
        if not rp.startswith(("@executable_path", "@loader_path")):
            run(["install_name_tool", "-delete_rpath", rp, helper_dst], quiet=True)


def codesign(app: Path, identity: str, keychain: str | None, timestamp: bool,
             hardened_runtime: bool, entitlements: Path | None, secrets: list[str]) -> None:
    base = ["codesign", "--force", "--sign", identity]
    if keychain:
        base += ["--keychain", keychain]
    if identity != "-":
        base += ["--timestamp"] if timestamp else ["--timestamp=none"]
    # Sign inside-out: nested libraries and helper executables first, then the bundle seals it.
    for lib in sorted((app / "Contents" / "Frameworks").glob("*.dylib")):
        run(base + [lib], secrets=secrets)
    macos_dir = app / "Contents" / "MacOS"
    if macos_dir.is_dir():
        main_exe: str | None = None
        plist_path = app / "Contents" / "Info.plist"
        if plist_path.is_file():
            try:
                main_exe = plistlib.loads(plist_path.read_bytes()).get("CFBundleExecutable")
            except Exception:
                main_exe = None
        for lib in sorted(macos_dir.glob("*.dylib")):
            run(base + [lib], secrets=secrets)
        helper_cmd = list(base)
        if hardened_runtime:
            helper_cmd += ["--options", "runtime"]
        for entry in sorted(macos_dir.iterdir()):
            if not entry.is_file() or entry.suffix == ".dylib":
                continue
            if main_exe is not None and entry.name == main_exe:
                continue
            if main_exe is None and entry.name != pdf_mod.helper_name("macos"):
                continue
            run(helper_cmd + [entry], secrets=secrets)
    outer = list(base)
    if hardened_runtime:
        outer += ["--options", "runtime"]
    if entitlements:
        outer += ["--entitlements", entitlements]
    run(outer + [app], secrets=secrets)
    run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", app])


def make_dmg(app: Path, m: Manifest, out: Path) -> Path:
    src = fresh_dir(out / "staging" / "dmg-root", out)
    shutil.copytree(app, src / app.name, symlinks=True)
    os.symlink("/Applications", src / "Applications")
    dmg = out / f"{m.executable}-{m.version}-macos-{os.uname().machine}.dmg"
    remove_output(dmg, out)
    run(["hdiutil", "create", "-volname", f"{m.name} {m.version}", "-srcfolder", src,
         "-fs", "HFS+", "-format", "UDZO", "-ov", dmg])
    remove_output(src, out)
    return dmg


def notarize(path: Path, profile: str | None, keychain: str | None) -> None:
    """Submit to Apple's notary service and wait. Credentials never reach the log.

    Either a keychain profile created with `xcrun notarytool
    store-credentials` (preferred on a publisher's Mac), or an App
    Store Connect API key in DAGDA_NOTARY_KEY (path to the .p8),
    DAGDA_NOTARY_KEY_ID and DAGDA_NOTARY_ISSUER (for CI).
    """
    cmd = ["xcrun", "notarytool", "submit", path, "--wait", "--output-format", "json"]
    secrets: list[str] = []
    if profile:
        cmd += ["--keychain-profile", profile]
        if keychain:
            cmd += ["--keychain", keychain]
        secrets.append(profile)
    else:
        key, key_id, issuer = env_value("DAGDA_NOTARY_KEY"), env_value("DAGDA_NOTARY_KEY_ID"), env_value("DAGDA_NOTARY_ISSUER")
        if not (key and key_id and issuer):
            raise PackagingError(
                "notarization needs publisher credentials: --notary-profile (or DAGDA_NOTARY_PROFILE), "
                "or DAGDA_NOTARY_KEY, DAGDA_NOTARY_KEY_ID and DAGDA_NOTARY_ISSUER. None were set.")
        cmd += ["--key", key, "--key-id", key_id, "--issuer", issuer]
        secrets += [key, key_id, issuer]
    proc = run(cmd, secrets=secrets, capture=True, check=False)
    try:
        result = json.loads(proc.stdout)
    except json.JSONDecodeError:
        result = {}
    status = result.get("status")
    log(f"notary status: {status or 'unknown'} (submission {result.get('id', '?')})")
    if proc.returncode != 0 or status != "Accepted":
        raise PackagingError("notarization was not accepted; run `xcrun notarytool log <submission id>` "
                             "with the same credentials to see why")
    run(["xcrun", "stapler", "staple", path])


def package(m: Manifest, binary: Path, out: Path, *, identity: str = "-", keychain: str | None = None,
            timestamp: bool | None = None, hardened_runtime: bool | None = None,
            entitlements: Path | None = None, dmg: bool = True, notarize_profile: str | None = None,
            do_notarize: bool = False, with_pdf: bool = False,
            pdf_helper: Path | None = None, pdfium_dir: Path | None = None) -> dict[str, Path]:
    if not binary.is_file():
        raise PackagingError(f"binary not found: {binary}")
    if do_notarize and identity == "-":
        raise PackagingError("notarization needs a Developer ID signing identity, not ad hoc signing")
    app = out / f"{m.name}.app"
    remove_output(app, out)
    contents = app / "Contents"
    exe = copy_file(binary, contents / "MacOS" / m.executable, 0o755)

    libs = dylib_closure(binary)
    notices = [f"{m.name} {m.version} bundles the following third-party files.", ""]
    for base, src in sorted(libs.items()):
        copy_file(src, contents / "Frameworks" / base, 0o755)
        notices.append(f"Frameworks/{base}  (from {src})")
        lic = _brew_license_files(src)
        for f in lic:
            name = f"{base}--{f.name}"
            copy_file(f, contents / "Resources" / "licenses" / name, 0o644)
            notices.append(f"    license: Resources/licenses/{name}")
        if not lic:
            notices.append("    license: NOT FOUND by dagda-package; add it before distributing")
    log(f"bundled {len(libs)} dylibs: {', '.join(sorted(libs)) or 'none'}")
    (contents / "Frameworks").mkdir(exist_ok=True)
    _rewrite(app, m, libs)
    if with_pdf:
        helper_src = pdf_mod.resolve_pdf_helper(
            "macos", out / "staging" / pdf_mod.helper_name("macos"), pdf_helper=pdf_helper
        )
        pdfium_src = pdf_mod.pdfium_library_path("macos", pdfium_dir=pdfium_dir)
        helper_dst = copy_file(helper_src, contents / "MacOS" / pdf_mod.helper_name("macos"), 0o755)
        pdfium_dst = copy_file(Path(os.path.realpath(pdfium_src)), contents / "MacOS" / pdfium_src.name, 0o755)
        _rewrite_pdf_helper(helper_dst, pdfium_dst)
        log(f"bundled PDF helper {helper_dst.name} and {pdfium_dst.name}")
    check_bundle(app)

    write_icns(m.icons, (contents / "Resources").joinpath(f"{m.executable}.icns"))
    add_static_notices(notices, m, contents / "Resources" / "licenses", "Resources/licenses/", f"MacOS/{m.executable}")
    if with_pdf:
        pdf_mod.add_pdf_notices(notices, contents / "Resources" / "licenses", "Resources/licenses/")
    write_text(contents / "Resources" / "THIRD-PARTY.txt", "\n".join(notices) + "\n")
    with open(contents / "Info.plist", "wb") as f:
        plistlib.dump(info_plist(m), f)
    write_text(contents / "PkgInfo", "APPL????")

    if timestamp is None:
        timestamp = identity != "-"
    if hardened_runtime is None:
        hardened_runtime = identity != "-"
    secrets = [identity] if identity != "-" else []
    log("signing " + ("ad hoc" if identity == "-" else "with the supplied identity"))
    codesign(app, identity, keychain, timestamp, hardened_runtime, entitlements, secrets)

    result = {"app": app}
    if dmg:
        d = make_dmg(app, m, out)
        if identity != "-":
            cmd = ["codesign", "--force", "--sign", identity]
            if keychain:
                cmd += ["--keychain", keychain]
            cmd += ["--timestamp"] if timestamp else ["--timestamp=none"]
            run(cmd + [d], secrets=secrets)
        if do_notarize:
            notarize(d, notarize_profile, keychain)
            run(["xcrun", "stapler", "staple", app])
        result["dmg"] = d
        log(f"wrote {d}")
    elif do_notarize:
        raise PackagingError("notarization submits the .dmg; do not pass --no-dmg with --notarize")
    return result
