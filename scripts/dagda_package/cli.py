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
    p.add_argument("--update", action="store_true", help="also write this platform's update artifact and its "
                   "update-<platform>.json fragment for update-manifest (docs/updates.md)")
    p.add_argument("--with-pdf", action="store_true", help="bundle the dagda-pdf-render helper, the pinned "
                   "PDFium shared library, and LICENSES/pdfium/ notices")
    p.add_argument("--pdf-helper", help="prebuilt dagda-pdf-render helper (default: built from tools/dagda-pdf-render)")
    p.add_argument("--pdfium-dir", help="directory holding the pinned PDFium library (default: .tools/pdfium-<version>)")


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

    wp = sub.add_parser("windows", help="app folder, .zip and installer")
    _common(wp)
    wp.add_argument("--dll-dir", action="append", default=[], help="where to find DLLs (repeatable), e.g. vcpkg bin")
    wp.add_argument("--no-installer", action="store_true")
    wp.add_argument("--installer", default="dagda", metavar="dagda",
                    help="installer backend: dagda, the only one (docs/installer.md); "
                    "kept so build scripts that name it still run")
    wp.add_argument("--setup-stub", help="prebuilt Dagda setup.exe stub (default: built from tools/dagda-setup)")
    wp.add_argument("--setup-ui", help="prebuilt Dagda installer window (default: built from tools/installer-ui)")
    wp.add_argument("--no-setup-ui", action="store_true",
                    help="leave the window out: setup.exe always installs silently")
    # Inno Setup flags removed in v0.30.0 (#429): still parsed, so the error
    # can say what to do instead of argparse's "unrecognized arguments".
    wp.add_argument("--require-installer", action="store_true", help=argparse.SUPPRESS)
    wp.add_argument("--iscc", help=argparse.SUPPRESS)
    wp.add_argument("--sign-cert-sha1", help="thumbprint of a code signing certificate in the Windows "
                    "certificate store; default DAGDA_WINDOWS_SIGN_SHA1")
    wp.add_argument("--timestamp-url", help="RFC 3161 timestamp server; default DAGDA_TIMESTAMP_URL")

    cw = sub.add_parser("check-windows", help="check that a Windows app folder needs nothing but Windows")
    cw.add_argument("folder")

    kg = sub.add_parser("update-keygen", help="make an Ed25519 key for signing update manifests")
    kg.add_argument("--out", required=True, help="directory for update-signing-key.txt (kept secret, mode 600)")

    um = sub.add_parser("update-manifest", help="merge update fragments into a signed update.json, "
                        "with the artifacts, ready to upload")
    um.add_argument("--manifest", required=True, help="the app's package.json (for its id and version)")
    um.add_argument("--version", help="override the manifest version")
    um.add_argument("--fragment", action="append", required=True,
                    help="an update-<platform>.json written with --update (repeatable)")
    um.add_argument("--base-url", help="https:// directory the files will be served from; "
                    "default: URLs relative to update.json")
    notes = um.add_mutually_exclusive_group()
    notes.add_argument("--notes", default="", help="release notes shown by the app (at most 4096 bytes)")
    notes.add_argument("--notes-file", help="read the release notes from a UTF-8 file")
    exp = um.add_mutually_exclusive_group()
    exp.add_argument("--expires", help="signed RFC 3339 expiry timestamp (e.g. 2027-01-15T00:00:00Z)")
    exp.add_argument("--max-age", help="manifest lifetime from now (e.g. 30d, 72h); default 30d")
    exp.add_argument("--no-expiry", action="store_true",
                     help="omit \"expires\" (legacy format; refused by v0.18+ apps by default)")
    um.add_argument("--allow-past-expiry", action="store_true",
                    help="allow an --expires timestamp in the past (for tests)")
    um.add_argument("--issued", help="override signed RFC 3339 \"issued\" timestamp (default: now UTC)")
    nk = um.add_mutually_exclusive_group()
    nk.add_argument("--next-key", help="next Ed25519 public key (64 hex digits) to announce for key rotation")
    nk.add_argument("--cancel-next-key", action="store_true",
                    help="write \"next_key\": null to cancel a previously staged rotation key")
    um.add_argument("--key-file", help="update-signing-key.txt; default DAGDA_UPDATE_KEY (hex) or "
                    "DAGDA_UPDATE_SIGN_COMMAND")
    um.add_argument("--public-key", help="the public key the app ships (64 hex digits); checked against "
                    "the signature, required with DAGDA_UPDATE_SIGN_COMMAND")
    um.add_argument("--out", required=True, help="output directory: update.json, update.json.sig and artifacts")

    uf = sub.add_parser("update-fragment", help="describe an artifact built without the platform "
                        "commands as an update fragment")
    uf.add_argument("--manifest", required=True, help="the app's package.json")
    uf.add_argument("--version", help="override the manifest version")
    uf.add_argument("--platform", required=True, help="e.g. linux-x86_64, macos-arm64, windows-x64")
    uf.add_argument("--file", required=True, help="the artifact: AppImage, .app zip or installer")
    uf.add_argument("--out", required=True, help="output directory for the artifact copy and fragment")

    uv = sub.add_parser("update-verify", help="check a published update directory as an app would")
    uv.add_argument("--dir", required=True, help="directory holding update.json and update.json.sig")
    uv.add_argument("--public-key", required=True, help="the public key the app ships (64 hex digits)")
    uv.add_argument("--next-key", help="rotated public key (64 hex digits) also trusted during a transition")
    uv.add_argument("--app-id", help="require this app id")
    uv.add_argument("--allow-no-expiry", action="store_true", help="accept legacy manifests without \"expires\"")
    uv.add_argument("--clock-tolerance", help="clock skew tolerance (e.g. 24h, 0s); default 24h")
    uv.add_argument("--now", help="override current UTC time (RFC 3339) for checking expiry")

    loc = sub.add_parser("i18n", help="extract translation keys or check catalogue coverage")
    loc.add_argument("mode", choices=("extract", "check"))
    loc.add_argument("app", type=Path, help="directory containing the Odin sources")
    loc.add_argument("--locales", type=Path, help="catalogue directory (default: APP/locales)")
    loc.add_argument("--strict", action="store_true", help="fail on missing translations")
    loc.add_argument("--source", default="en", help="source catalogue tag (default: en)")

    args = ap.parse_args(argv)
    try:
        if args.cmd == "i18n":
            from . import i18n
            return i18n.run(args)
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

        if args.cmd.startswith("update-"):
            return _update_command(args)

        if args.cmd == "windows":
            _check_windows_installer_flags(args)
        m = manifest_mod.load(args.manifest, args.version)
        binary = Path(args.binary).resolve()
        if args.update and (getattr(args, "no_appimage", False) or getattr(args, "no_installer", False)):
            raise PackagingError("--update needs the AppImage (Linux) or the installer (Windows); "
                                 "drop --no-appimage / --no-installer")
        _require_host(args.cmd)
        out = prepare_out(Path(args.out))
        result: dict = {}
        pdf_helper = Path(args.pdf_helper).resolve() if args.pdf_helper else None
        pdfium_dir = Path(args.pdfium_dir).resolve() if args.pdfium_dir else None
        if args.cmd == "linux":
            from .linux import package
            result = package(m, binary, out, appimage=not args.no_appimage,
                    tools_dir=Path(args.tools_dir) if args.tools_dir else None,
                    with_pdf=args.with_pdf, pdf_helper=pdf_helper, pdfium_dir=pdfium_dir)
        elif args.cmd == "macos":
            from .macos import package
            identity = args.sign_identity or env_value("DAGDA_MACOS_SIGN_IDENTITY") or "-"
            result = package(m, binary, out, identity=identity,
                    keychain=args.keychain or env_value("DAGDA_MACOS_KEYCHAIN"),
                    timestamp=False if args.no_timestamp else None,
                    hardened_runtime=False if args.no_hardened_runtime else None,
                    entitlements=Path(args.entitlements) if args.entitlements else None,
                    dmg=not args.no_dmg, do_notarize=args.notarize,
                    notarize_profile=args.notary_profile or env_value("DAGDA_NOTARY_PROFILE"),
                    with_pdf=args.with_pdf, pdf_helper=pdf_helper, pdfium_dir=pdfium_dir)
        elif args.cmd == "windows":
            from .windows import package
            result = package(m, binary, out, dll_dirs=[Path(d) for d in args.dll_dir],
                    installer=not args.no_installer,
                    setup_stub=Path(args.setup_stub) if args.setup_stub else None,
                    setup_ui=Path(args.setup_ui) if args.setup_ui else None,
                    with_setup_ui=not args.no_setup_ui,
                    cert_sha1=args.sign_cert_sha1 or env_value("DAGDA_WINDOWS_SIGN_SHA1"),
                    sign_command_json=env_value("DAGDA_WINDOWS_SIGN_COMMAND"),
                    timestamp_url=args.timestamp_url or env_value("DAGDA_TIMESTAMP_URL"),
                    with_pdf=args.with_pdf, pdf_helper=pdf_helper, pdfium_dir=pdfium_dir)
        if args.update:
            _write_update(args.cmd, m, out, result)
    except PackagingError as e:
        print(f"dagda-package: error: {e}", file=sys.stderr)
        return 1
    return 0


INNO_REMOVED = ("Inno Setup support was removed in v0.30.0; the Dagda installer is the only one, "
                "and it takes over existing Inno installs on their next install or update. ")


def _check_windows_installer_flags(args) -> None:
    """Refuse the Inno Setup flags removed in v0.30.0 with what to do instead."""
    if args.installer == "inno":
        raise PackagingError("--installer inno: " + INNO_REMOVED +
                             "Drop --installer inno (see docs/installer.md and docs/upgrading.md).")
    if args.installer != "dagda":
        raise PackagingError(f"--installer {args.installer}: the only installer is dagda (docs/installer.md)")
    if args.iscc is not None:
        raise PackagingError("--iscc: " + INNO_REMOVED + "Drop --iscc (see docs/installer.md).")
    if args.require_installer:
        raise PackagingError("--require-installer: " + INNO_REMOVED + "The installer is always built, "
                             "or packaging fails, so drop --require-installer (see docs/upgrading.md).")


def _require_host(target: str) -> None:
    if host_os() != target:
        raise PackagingError(f"packaging for {target} runs on {target} (this host is {host_os()})")


def _write_update(target: str, m, out: Path, result: dict) -> None:
    import os
    from . import update
    if target == "linux":
        artifact = result.get("appimage")
        platform = f"linux-{os.uname().machine}"
    elif target == "macos":
        artifact = update.make_app_zip(result["app"], m, out)
        platform = f"macos-{os.uname().machine}"
    else:
        artifact = result.get("installer")
        platform = "windows-x64"
    if artifact is None:
        raise PackagingError(f"--update: no {target} update artifact was built")
    update.write_fragment(m, out, platform, Path(artifact))


def _update_command(args) -> int:
    from . import update
    if args.cmd == "update-keygen":
        path, public = update.keygen(Path(args.out))
        log(f"wrote {path} (keep it secret; it signs every update)")
        print(f"public key: {public}")
        print(f"build the app with: -define:DAGDA_UPDATE_PUBLIC_KEY={public}  (or put it in your Config.public_key)")
        return 0
    if args.cmd == "update-verify":
        tol = update.parse_duration(args.clock_tolerance, allow_zero=True, what="--clock-tolerance") \
            if args.clock_tolerance is not None else None
        now = update.parse_rfc3339(args.now, "--now") if args.now is not None else None
        doc = update.verify_dir(Path(args.dir), args.public_key, args.app_id,
                                next_key_hex=args.next_key, allow_no_expiry=args.allow_no_expiry,
                                clock_tolerance=tol, now=now)
        log(f"{args.dir}: signature and {len(doc.get('artifacts', []))} artifact(s) verified for "
            f"{doc.get('id')} {doc.get('version')}")
        return 0
    m = manifest_mod.load(args.manifest, args.version)
    out = prepare_out(Path(args.out))
    if args.cmd == "update-fragment":
        update.fragment_for_file(m, out, args.platform, Path(args.file))
        return 0
    notes = args.notes
    if args.notes_file:
        notes = Path(args.notes_file).read_text(encoding="utf-8")
    update.publish(m.id, m.version, [Path(f) for f in args.fragment], out, notes=notes,
                   base_url=args.base_url, key_file=Path(args.key_file) if args.key_file else None,
                   public_key_hex=args.public_key, expires=args.expires, max_age=args.max_age,
                   no_expiry=args.no_expiry, allow_past_expiry=args.allow_past_expiry,
                   issued=args.issued, next_key=args.next_key, cancel_next_key=args.cancel_next_key)
    return 0
