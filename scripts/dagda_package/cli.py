"""Command line for dagda-package. See docs/packaging.md."""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

from . import manifest as manifest_mod
from .util import PackagingError, env_value, host_os, log, prepare_out


def _common(p: argparse.ArgumentParser) -> None:
    p.add_argument("--manifest", required=True, help="the app's package.json")
    p.add_argument("--binary", required=True, help="the built app executable")
    p.add_argument("--out", default="dist", help="output directory (default: dist); must be new, empty, "
                   "or an earlier dagda-package output - nothing outside it is ever removed")
    p.add_argument("--version", help="override the manifest version, e.g. from a git tag")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="dagda-package", description="Bundle a Dagda app for distribution.")
    sub = ap.add_subparsers(dest="cmd", required=True)

    lp = sub.add_parser("linux", help="AppImage, plus the prefix tree with install.sh as a .tar.gz")
    _common(lp)
    lp.add_argument("--no-appimage", action="store_true", help="only build the prefix tree and tarball")
    lp.add_argument("--tools-dir", help="where pinned appimagetool and runtime live (default: .tools/appimage)")

    mp = sub.add_parser("macos", help=".app and .dmg, signed ad hoc unless an identity is given")
    _common(mp)
    mp.add_argument("--sign-identity", help="codesign identity; default DAGDA_MACOS_SIGN_IDENTITY, else ad hoc")
    mp.add_argument("--keychain", help="keychain holding the identity; default DAGDA_MACOS_KEYCHAIN")
    mp.add_argument("--entitlements", help="entitlements plist for the app")
    mp.add_argument("--no-timestamp", action="store_true", help="skip the secure timestamp (test identities)")
    mp.add_argument("--no-hardened-runtime", action="store_true")
    mp.add_argument("--no-dmg", action="store_true")
    mp.add_argument("--notarize", action="store_true", help="submit the .dmg to Apple and staple the ticket")
    mp.add_argument("--notary-profile", help="notarytool keychain profile; default DAGDA_NOTARY_PROFILE")

    wp = sub.add_parser("windows", help="app folder, .zip and Inno Setup installer")
    _common(wp)
    wp.add_argument("--dll-dir", action="append", default=[], help="where to find DLLs (repeatable), e.g. vcpkg bin")
    wp.add_argument("--no-installer", action="store_true")
    wp.add_argument("--require-installer", action="store_true", help="fail when ISCC.exe is missing")
    wp.add_argument("--iscc", help="path to ISCC.exe")
    wp.add_argument("--sign-cert-sha1", help="thumbprint of a code signing certificate in the Windows "
                    "certificate store; default DAGDA_WINDOWS_SIGN_SHA1")
    wp.add_argument("--timestamp-url", help="RFC 3161 timestamp server; default DAGDA_TIMESTAMP_URL")

    cw = sub.add_parser("check-windows", help="check that a Windows app folder needs nothing but Windows")
    cw.add_argument("folder")

    args = ap.parse_args(argv)
    try:
        if args.cmd == "check-windows":
            import os
            from .windows import check_folder, os_imports
            folder = Path(args.folder)
            system_dir = Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32" if host_os() == "windows" else None
            problems = check_folder(folder, system_dir)
            for p in problems:
                print(f"unresolved: {p}")
            if problems:
                return 1
            used = os_imports(folder)
            if system_dir:
                log(f"verified in {system_dir}: {', '.join(used)}")
            else:
                log(f"treated as part of Windows (not verified on this host): {', '.join(used)}")
            log(f"{args.folder}: every import is bundled or part of Windows")
            return 0

        m = manifest_mod.load(args.manifest, args.version)
        binary = Path(args.binary).resolve()
        _require_host(args.cmd)
        out = prepare_out(Path(args.out))
        if args.cmd == "linux":
            from .linux import package
            package(m, binary, out, appimage=not args.no_appimage,
                    tools_dir=Path(args.tools_dir) if args.tools_dir else None)
        elif args.cmd == "macos":
            from .macos import package
            identity = args.sign_identity or env_value("DAGDA_MACOS_SIGN_IDENTITY") or "-"
            package(m, binary, out, identity=identity,
                    keychain=args.keychain or env_value("DAGDA_MACOS_KEYCHAIN"),
                    timestamp=False if args.no_timestamp else None,
                    hardened_runtime=False if args.no_hardened_runtime else None,
                    entitlements=Path(args.entitlements) if args.entitlements else None,
                    dmg=not args.no_dmg, do_notarize=args.notarize,
                    notarize_profile=args.notary_profile or env_value("DAGDA_NOTARY_PROFILE"))
        elif args.cmd == "windows":
            from .windows import package
            package(m, binary, out, dll_dirs=[Path(d) for d in args.dll_dir],
                    installer=not args.no_installer, iscc=args.iscc,
                    cert_sha1=args.sign_cert_sha1 or env_value("DAGDA_WINDOWS_SIGN_SHA1"),
                    sign_command_json=env_value("DAGDA_WINDOWS_SIGN_COMMAND"),
                    timestamp_url=args.timestamp_url or env_value("DAGDA_TIMESTAMP_URL"),
                    require_installer=args.require_installer)
    except PackagingError as e:
        print(f"dagda-package: error: {e}", file=sys.stderr)
        return 1
    return 0


def _require_host(target: str) -> None:
    if host_os() != target:
        raise PackagingError(f"packaging for {target} runs on {target} (this host is {host_os()})")
