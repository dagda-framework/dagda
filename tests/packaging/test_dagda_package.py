#!/usr/bin/env python3
"""Unit tests for scripts/dagda_package that run on any host.

    python3 tests/packaging/test_dagda_package.py

Set DAGDA_TEST_PE to a built .exe to also check the PE import reader
against a real binary (the Windows CI job does).
"""
import io
import json
import os
import plistlib
import sys
import shutil
import tempfile
import unittest
from contextlib import contextmanager, redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

from dagda_package import icons, linux, macos, manifest, notices, pdf as pdf_pkg, pe, windows  # noqa: E402
from dagda_package.util import OUT_MARKER, PackagingError, fresh_dir, prepare_out, remove_output, run  # noqa: E402

COUNTER = ROOT / "examples" / "counter" / "package.json"


@contextmanager
def scratch_dir(prefix=None):
    """A temporary directory whose removal never fails the test.

    TemporaryDirectory(ignore_cleanup_errors=True) needs Python 3.10, and
    macOS ships 3.9 as /usr/bin/python3. Windows may still lock a fresh exe.
    """
    d = tempfile.mkdtemp(prefix=prefix)
    try:
        yield d
    finally:
        shutil.rmtree(d, ignore_errors=True)


def write_manifest(tmp: Path, **changes) -> Path:
    data = json.loads(COUNTER.read_text())
    data["icons"] = [str((COUNTER.parent / p).resolve()) for p in data["icons"]]
    for k, v in changes.items():
        if v is None:
            data.pop(k, None)
        else:
            data[k] = v
    p = tmp / "package.json"
    p.write_text(json.dumps(data))
    return p


class ManifestTests(unittest.TestCase):
    def test_counter_manifest_loads(self):
        m = manifest.load(COUNTER)
        self.assertEqual(m.id, "dev.dagda.Counter")
        self.assertEqual(sorted(m.icons), [32, 128, 256, 512])
        self.assertEqual(m.dotted_numeric_version, "0.5.0")
        self.assertEqual(m.document_types[0].extensions, ["dcounter"])

    def test_version_override_and_prerelease(self):
        m = manifest.load(COUNTER, "1.2.3-rc.1")
        self.assertEqual(m.version, "1.2.3-rc.1")
        self.assertEqual(m.dotted_numeric_version, "1.2.3")

    def test_rejections(self):
        cases = {
            "id": ("Counter", "reverse-DNS"),
            "version": ("1.2", "MAJOR.MINOR.PATCH"),
            "executable": ("my app", "plain file name"),
            "windows": ({"app_id": "not-a-guid"}, "GUID"),
            "surprise": (1, "unknown field"),
        }
        for key, (value, message) in cases.items():
            with self.subTest(key=key), tempfile.TemporaryDirectory() as t:
                with self.assertRaises(PackagingError) as cm:
                    manifest.load(write_manifest(Path(t), **{key: value}))
                self.assertIn(message, str(cm.exception))

    def test_open_with_only(self):
        m = manifest.load(COUNTER)
        self.assertEqual([(d.extensions, d.open_with_only) for d in m.document_types],
                         [(["dcounter"], False), (["dshared"], True)])
        doc = {"name": "Doc", "mime": "application/x-doc", "extensions": ["doc1"], "uti": "dev.example.doc"}
        with tempfile.TemporaryDirectory() as t:
            # Absent means false: every existing manifest keeps its defaults.
            m = manifest.load(write_manifest(Path(t), document_types=[doc]))
            self.assertFalse(m.document_types[0].open_with_only)
            m = manifest.load(write_manifest(Path(t), document_types=[dict(doc, open_with_only=True)]))
            self.assertTrue(m.document_types[0].open_with_only)
            for bad, message in [(dict(doc, open_with_only="yes"), "must be true or false"),
                                 (dict(doc, open_with_only=1), "must be true or false"),
                                 (dict(doc, default=False), "unknown field(s): default"),
                                 ("doc", "must be an object")]:
                with self.subTest(bad=bad), self.assertRaises(PackagingError) as cm:
                    manifest.load(write_manifest(Path(t), document_types=[bad]))
                self.assertIn(message, str(cm.exception))

    def test_icons_must_include_256(self):
        with tempfile.TemporaryDirectory() as t:
            small = [str(ROOT / "assets/brand/app-icon/dagda-d-32.png")]
            with self.assertRaises(PackagingError):
                manifest.load(write_manifest(Path(t), icons=small))


class IconTests(unittest.TestCase):
    def test_ico_round_trip_skips_sizes_over_256(self):
        m = manifest.load(COUNTER)
        with tempfile.TemporaryDirectory() as t:
            out = icons.write_ico(m.icons, Path(t) / "a.ico")
            entries = icons.read_ico(out)
        self.assertEqual([s for s, _ in entries], [32, 128, 256])
        for size, blob in entries:
            self.assertEqual(blob, m.icons[size].read_bytes())

    def test_icns_round_trip(self):
        m = manifest.load(COUNTER)
        with tempfile.TemporaryDirectory() as t:
            out = icons.write_icns(m.icons, Path(t) / "a.icns")
            entries = icons.read_icns(out)
        self.assertEqual([k for k, _ in entries], [b"icp5", b"ic07", b"ic08", b"ic09"])
        self.assertEqual(entries[-1][1], m.icons[512].read_bytes())


class LinuxTests(unittest.TestCase):
    def test_parse_ldd(self):
        text = """\tlinux-vdso.so.1 (0x1)
\tlibSDL3.so.0 => /usr/lib/libSDL3.so.0 (0x2)
\tlibmissing.so.1 => not found
\t/lib64/ld-linux-x86-64.so.2 => /usr/lib64/ld-linux-x86-64.so.2 (0x3)
"""
        found, missing = linux.parse_ldd(text)
        self.assertEqual(missing, ["libmissing.so.1"])
        self.assertIn("ld-linux-x86-64.so.2", found)
        self.assertEqual(found["libSDL3.so.0"], Path("/usr/lib/libSDL3.so.0"))

    def test_host_libraries_are_not_bundled(self):
        for name in ["libc.so.6", "libm.so.6", "ld-linux-x86-64.so.2", "libmvec.so.1", "libGL.so.1",
                     "libEGL.so.1", "libGLX.so.0", "libvulkan.so.1", "libstdc++.so.6", "libgcc_s.so.1"]:
            self.assertTrue(linux.is_host_library(name), name)

    def test_distro_sdl3_hard_dependencies_are_bundled(self):
        # The NEEDED closure of Ubuntu 26.04's libSDL3.so.0 and libfreetype.so.6.
        # A clean host may lack every one of these, so none may be left to it.
        ubuntu_closure = """libFLAC.so.14 libX11-xcb.so.1 libX11.so.6 libXau.so.6 libXcursor.so.1
            libXdmcp.so.6 libXext.so.6 libXfixes.so.3 libXi.so.6 libXrandr.so.2 libXrender.so.1
            libXss.so.1 libXtst.so.6 libapparmor.so.1 libasound.so.2 libasyncns.so.0
            libbrotlicommon.so.1 libbrotlidec.so.1 libbz2.so.1.0 libdbus-1.so.3 libdecor-0.so.0
            libdrm.so.2 libexpat.so.1 libffi.so.8 libfribidi.so.0 libgbm.so.1 libmp3lame.so.0
            libmpg123.so.0 libogg.so.0 libopus.so.0 libpng16.so.16 libpulse.so.0
            libpulsecommon-17.0.so libsndfile.so.1 libsystemd.so.0 libvorbis.so.0 libvorbisenc.so.2
            libwayland-client.so.0 libwayland-cursor.so.0 libwayland-egl.so.1 libxcb.so.1
            libxkbcommon.so.0 libz.so.1 libSDL3.so.0 libfreetype.so.6""".split()
        for name in ubuntu_closure:
            self.assertFalse(linux.is_host_library(name), name)

    def test_desktop_entry_and_mime(self):
        m = manifest.load(COUNTER)
        d = linux.desktop_entry(m)
        self.assertIn("Exec=@PREFIX@/bin/counter\n", d)
        self.assertIn("Icon=dev.dagda.Counter\n", d)
        # Linux leaves the default to the user (mimeapps.list): open_with_only
        # types are listed like any other.
        self.assertIn("MimeType=application/x-dagda-counter;application/x-dagda-shared;\n", d)
        m.opens_files = True
        self.assertIn("Exec=@PREFIX@/bin/counter %f\n", linux.desktop_entry(m))
        x = linux.mime_xml(m)
        self.assertIn('<mime-type type="application/x-dagda-counter">', x)
        self.assertIn('<glob pattern="*.dcounter"/>', x)

    def test_launcher_sets_font_and_app_id_only_when_unset(self):
        sh = linux.launcher(manifest.load(COUNTER), "LiberationSans-Regular.ttf")
        self.assertIn('if [ -z "${DAGDA_FONT:-}" ]', sh)
        self.assertIn("SDL_APP_ID=dev.dagda.Counter", sh)
        self.assertTrue(sh.rstrip().endswith('exec "$app_dir/counter" "$@"'))


class MacTests(unittest.TestCase):
    def test_info_plist(self):
        m = manifest.load(COUNTER, "0.6.1-beta.2")
        p = plistlib.loads(plistlib.dumps(macos.info_plist(m)))
        self.assertEqual(p["CFBundleIdentifier"], "dev.dagda.Counter")
        self.assertEqual(p["CFBundleShortVersionString"], "0.6.1-beta.2")
        self.assertEqual(p["CFBundleVersion"], "0.6.1")
        self.assertEqual(p["CFBundleExecutable"], "counter")
        self.assertEqual(p["CFBundleDocumentTypes"][0]["LSItemContentTypes"], ["dev.dagda.counter-document"])
        tags = p["UTExportedTypeDeclarations"][0]["UTTypeTagSpecification"]
        self.assertEqual(tags["public.filename-extension"], ["dcounter"])
        # open_with_only: Alternate rank, and the UTI is imported, not exported.
        self.assertEqual([(d["LSItemContentTypes"], d["LSHandlerRank"]) for d in p["CFBundleDocumentTypes"]],
                         [(["dev.dagda.counter-document"], "Owner"), (["dev.dagda.shared-document"], "Alternate")])
        self.assertEqual([u["UTTypeIdentifier"] for u in p["UTExportedTypeDeclarations"]], ["dev.dagda.counter-document"])
        self.assertEqual([u["UTTypeIdentifier"] for u in p["UTImportedTypeDeclarations"]], ["dev.dagda.shared-document"])
        self.assertEqual(p["UTImportedTypeDeclarations"][0]["UTTypeTagSpecification"]["public.filename-extension"],
                         ["dshared"])
        with tempfile.TemporaryDirectory() as t:
            m = manifest.load(write_manifest(Path(t), document_types=[dict(
                name="Doc", mime="application/x-doc", extensions=["doc1"], uti="dev.example.doc")]))
            p = macos.info_plist(m)
            self.assertEqual(p["CFBundleDocumentTypes"][0]["LSHandlerRank"], "Owner")
            self.assertNotIn("UTImportedTypeDeclarations", p)

    def test_parse_otool(self):
        text = """/x/counter:
\t/opt/homebrew/opt/sdl3/lib/libSDL3.0.dylib (compatibility version 1.0.0, current version 1.0.0)
\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1351.0.0)
"""
        self.assertEqual(macos.parse_otool_l(text),
                         ["/opt/homebrew/opt/sdl3/lib/libSDL3.0.dylib", "/usr/lib/libSystem.B.dylib"])


    def test_duplicate_dylib_basenames_are_rejected(self):
        found = {}
        macos.add_unique(found, "libz.1.dylib", Path("/opt/homebrew/Cellar/zlib/1.3/lib/libz.1.dylib"), Path("a"))
        macos.add_unique(found, "libz.1.dylib", Path("/opt/homebrew/Cellar/zlib/1.3/lib/libz.1.dylib"), Path("b"))
        with self.assertRaises(PackagingError) as cm:
            macos.add_unique(found, "libz.1.dylib", Path("/usr/local/lib/libz.1.dylib"), Path("c"))
        self.assertIn("two different libraries are both named libz.1.dylib", str(cm.exception))
        self.assertEqual(found["libz.1.dylib"], Path("/opt/homebrew/Cellar/zlib/1.3/lib/libz.1.dylib"))


DLV = "com.apple.security.cs.disable-library-validation"
TEST_ENTITLEMENTS = ROOT / "tests" / "packaging" / "macos-test-identity.entitlements"


class MacLibraryValidationTests(unittest.TestCase):
    """#378: only the throwaway CI test identity turns library validation off."""

    def _codesign_commands(self, identity, entitlements=None):
        calls = []
        real = macos.run
        macos.run = lambda cmd, **kw: calls.append([str(c) for c in cmd])
        try:
            with tempfile.TemporaryDirectory() as td:
                app = Path(td) / "A.app"
                (app / "Contents" / "Frameworks").mkdir(parents=True)
                (app / "Contents" / "Frameworks" / "libSDL3.0.dylib").write_bytes(b"")
                macos.codesign(app, identity, None, identity != "-", identity != "-", entitlements, [])
        finally:
            macos.run = real
        return calls

    def test_ad_hoc_and_publisher_signing_pass_no_entitlements(self):
        for identity in ("-", "Developer ID Application: Example Ltd (TEAMID1234)"):
            calls = self._codesign_commands(identity)
            self.assertEqual(len(calls), 3, calls)  # dylib, app, verify
            for cmd in calls:
                self.assertNotIn("--entitlements", cmd, (identity, cmd))
                self.assertFalse(any(DLV in c for c in cmd), (identity, cmd))

    def test_entitlements_apply_to_the_app_only_when_given(self):
        dylib, app, _verify = self._codesign_commands("ABC123", TEST_ENTITLEMENTS)
        self.assertNotIn("--entitlements", dylib)
        self.assertEqual(app[app.index("--entitlements") + 1], str(TEST_ENTITLEMENTS))
        self.assertIn("runtime", app)

    def test_cli_default_is_no_entitlements(self):
        from dagda_package import cli
        seen = {}
        real_package, real_host = macos.package, cli._require_host
        saved_identity = os.environ.pop("DAGDA_MACOS_SIGN_IDENTITY", None)
        macos.package = lambda *a, **kw: seen.update(kw) or {}
        cli._require_host = lambda *_: None
        try:
            with tempfile.TemporaryDirectory() as td, redirect_stdout(io.StringIO()):
                binary = Path(td) / "counter"
                binary.write_bytes(b"")
                cli.main(["macos", "--manifest", str(COUNTER), "--binary", str(binary),
                          "--out", str(Path(td) / "out")])
        finally:
            macos.package, cli._require_host = real_package, real_host
            if saved_identity is not None:
                os.environ["DAGDA_MACOS_SIGN_IDENTITY"] = saved_identity
        self.assertEqual(seen.get("identity"), "-")
        self.assertIsNone(seen.get("entitlements"))

    def test_packager_never_adds_library_validation_itself(self):
        for f in (ROOT / "scripts" / "dagda_package").glob("*.py"):
            self.assertNotIn("disable-library-validation", f.read_text(encoding="utf-8"), f)

    def test_test_identity_entitlements_hold_only_that_key(self):
        self.assertEqual(plistlib.loads(TEST_ENTITLEMENTS.read_bytes()), {DLV: True})

    def test_only_the_test_signed_ci_build_uses_them(self):
        """Every workflow step that passes the test entitlements writes
        dist/macos-test-signed, the build made with the throwaway identity."""
        uses = 0
        for wf in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
            for step in wf.read_text(encoding="utf-8").split("- name:"):
                if TEST_ENTITLEMENTS.name in step or DLV in step:
                    uses += 1
                    self.assertIn("--out dist/macos-test-signed", step, (wf.name, step))
                    self.assertNotIn("dist/macos-adhoc", step, (wf.name, step))
        self.assertEqual(uses, 1)


class WindowsTests(unittest.TestCase):
    def test_vswhere_paths_with_spaces(self):
        out = ("C:\\Program Files\\Microsoft Visual Studio\\2022\\Enterprise\r\n"
               "D:\\VS Build Tools\\2022\r\n\r\n")
        self.assertEqual(windows.parse_vswhere_paths(out), [
            "C:\\Program Files\\Microsoft Visual Studio\\2022\\Enterprise",
            "D:\\VS Build Tools\\2022",
        ])

    def test_check_folder_verifies_os_classification_against_system_dir(self):
        imports = {
            "counter.exe": ["KERNEL32.dll", "SDL3.dll", "api-ms-win-crt-runtime-l1-1-0.dll"],
            "SDL3.dll": ["USER32.dll", "VCRUNTIME140.dll"],
            "helper.exe": ["mpr.dll", "msimg32.dll", "kernel32.dll"],
        }
        real_read = windows.pe.read
        windows.pe.read = lambda p: pe.PEInfo(machine=0x8664, imports=imports.get(Path(p).name, []),
                                             has_signature=False)
        try:
            with tempfile.TemporaryDirectory() as t:
                app, sys32 = Path(t) / "App With Spaces", Path(t) / "System32"
                app.mkdir(); sys32.mkdir()
                for n in ["counter.exe", "SDL3.dll", "helper.exe"]:
                    (app / n).write_bytes(b"MZ")
                # No system dir: classification alone; the VC runtime is missing from the folder.
                self.assertEqual(windows.check_folder(app), ["SDL3.dll -> VCRUNTIME140.dll"])
                (app / "vcruntime140.dll").write_bytes(b"MZ")
                self.assertEqual(windows.check_folder(app), [])
                # With a system dir, every OS-classified import must exist there (API sets excepted).
                for n in ["kernel32.dll", "user32.dll", "mpr.dll"]:
                    (sys32 / n).write_bytes(b"MZ")
                problems = windows.check_folder(app, sys32)
                self.assertEqual(len(problems), 1)
                self.assertIn("helper.exe -> msimg32.dll (classified as part of Windows, but not in", problems[0])
                (sys32 / "MSIMG32.DLL").write_bytes(b"MZ")
                self.assertEqual(windows.check_folder(app, sys32), [])
                self.assertEqual(windows.os_imports(app), ["kernel32.dll", "mpr.dll", "msimg32.dll", "user32.dll"])
        finally:
            windows.pe.read = real_read

    def test_os_dlls(self):
        # mpr/msimg32: part of Windows, so a bundled file importing them needs nothing else.
        for name in ["KERNEL32.dll", "api-ms-win-crt-runtime-l1-1-0.dll", "USER32.dll", "ucrtbase.dll",
                     "mpr.dll", "MSIMG32.dll", "icu.dll"]:
            self.assertTrue(windows.is_os_dll(name), name)
        for name in ["SDL3.dll", "freetype.dll", "VCRUNTIME140.dll", "MSVCP140.dll", "zlib1.dll"]:
            self.assertFalse(windows.is_os_dll(name), name)

    def test_sign_command_validation(self):
        self.assertIsNone(windows.sign_command(None, None, None))
        cmd = windows.sign_command(None, json.dumps(["tool", "sign", "{file}"]), None)
        self.assertEqual(cmd, ["tool", "sign", "{file}"])
        for bad in ["not json", json.dumps(["tool", "sign"]), json.dumps("tool {file}")]:
            with self.assertRaises(PackagingError):
                windows.sign_command(None, bad, None)

    @unittest.skipUnless(os.environ.get("DAGDA_TEST_PE"), "set DAGDA_TEST_PE to a built .exe")
    def test_pe_reader_on_real_binary(self):
        info = pe.read(Path(os.environ["DAGDA_TEST_PE"]))
        names = [n.lower() for n in info.imports]
        self.assertEqual(info.machine, 0x8664)
        self.assertIn("sdl3.dll", names)
        self.assertIn("kernel32.dll", names)

    @unittest.skipUnless(os.environ.get("DAGDA_TEST_PE"), "set DAGDA_TEST_PE to a built .exe")
    def test_setup_ui_files_bundle_window_dlls_and_icon(self):
        # The counter stands in for the window: both link SDL3 and FreeType.
        exe = Path(os.environ["DAGDA_TEST_PE"]).resolve()
        dll_dir = Path(os.environ.get("DAGDA_TEST_DLL_DIR", r"C:\vcpkg\installed\x64-windows\bin"))
        m = manifest.load(COUNTER)
        with scratch_dir() as td, redirect_stdout(io.StringIO()):
            out = prepare_out(Path(td) / "out")
            files = dict(windows.setup_ui_files(exe, [exe.parent, dll_dir, *windows.vc_redist_dirs()],
                                                m.icons, out / "staging" / "setup-ui", out))
        self.assertTrue(files["dagda-setup-ui.exe"].startswith(b"MZ"))
        self.assertIn("SDL3.dll", files)
        self.assertIn("freetype.dll", files)
        self.assertTrue(files["icon.png"].startswith(b"\x89PNG"))

    def test_dagda_installer_cli_default_and_removed_inno_flags(self):
        from contextlib import redirect_stderr
        from dagda_package import cli
        seen = {}
        real_package, real_host = windows.package, cli._require_host
        windows.package = lambda *a, **kw: seen.update(kw) or {}
        cli._require_host = lambda *_: None

        def run_windows(td, out, *extra):
            seen.clear()
            err = io.StringIO()
            with redirect_stderr(err):
                code = cli.main(["windows", "--manifest", str(COUNTER), "--binary", str(Path(td) / "counter.exe"),
                                 "--out", str(Path(td) / out), *extra])
            return code, err.getvalue()

        try:
            with tempfile.TemporaryDirectory() as td, redirect_stdout(io.StringIO()):
                (Path(td) / "counter.exe").write_bytes(b"MZ")

                # The Dagda installer, with nothing on stderr.
                code, err = run_windows(td, "out1")
                self.assertEqual((code, err), (0, ""))
                self.assertIsNone(seen.get("setup_stub"))
                self.assertNotIn("installer_kind", seen)

                # --installer dagda still runs, for build scripts that name it.
                stub = Path(td) / "stub.exe"
                stub.write_bytes(b"MZ")
                code, err = run_windows(td, "out2", "--installer", "dagda", "--setup-stub", str(stub))
                self.assertEqual((code, err), (0, ""))
                self.assertEqual(seen.get("setup_stub"), stub)

                # Every removed Inno flag fails before packaging, saying what to do.
                for extra, fix in ((["--installer", "inno"], "Drop --installer inno"),
                                   (["--installer", "inno", "--no-installer"], "Drop --installer inno"),
                                   (["--iscc", str(Path(td) / "ISCC.exe")], "Drop --iscc"),
                                   (["--require-installer"], "drop --require-installer")):
                    with self.subTest(extra=extra):
                        code, err = run_windows(td, "out3", *extra)
                        self.assertEqual(code, 1)
                        self.assertEqual(seen, {})
                        self.assertIn("Inno Setup support was removed in v0.30.0", err)
                        self.assertIn("takes over existing Inno installs", err)
                        self.assertIn(fix, err)
                        self.assertIn("docs/", err)
                        self.assertFalse((Path(td) / "out3").exists())

                code, err = run_windows(td, "out4", "--installer", "wix")
                self.assertEqual(code, 1)
                self.assertIn("the only installer is dagda", err)

                # The removed flags are not offered in --help.
                out = io.StringIO()
                with redirect_stdout(out), self.assertRaises(SystemExit):
                    cli.main(["windows", "--help"])
                self.assertNotIn("--iscc", out.getvalue())
                self.assertNotIn("--require-installer", out.getvalue())
                self.assertNotIn("inno", out.getvalue().lower())
        finally:
            windows.package, cli._require_host = real_package, real_host

    def test_package_has_no_inno_backend(self):
        import inspect
        params = inspect.signature(windows.package).parameters
        for gone in ("installer_kind", "iscc", "require_installer"):
            self.assertNotIn(gone, params)
        for gone in ("inno_script", "find_iscc", "owned_file_list"):
            self.assertFalse(hasattr(windows, gone), gone)

    def test_dagda_installer_archive_and_footer_round_trip(self):
        import hashlib
        import struct
        import subprocess

        m = manifest.load(COUNTER)
        owned = [".dagda-install.json", ".dagda-installed-files", "counter.exe", "licenses\\SDL3--copyright", "uninstall.exe"]
        app_files = [
            ("counter.exe", b"MZ-fake-counter-binary"),
            ("licenses/SDL3--copyright", b"zlib license text\n"),
            ("uninstall.exe", b"MZ-fake-uninstaller"),
            (".dagda-installed-files", ("\r\n".join(owned) + "\r\n").encode("utf-8")),
        ]
        total_bytes = sum(len(b) for _, b in app_files)
        mdict = windows.install_manifest_dict(m, "counter.ico", owned, total_bytes)
        self.assertEqual([(d["extensions"], d["open_with_only"]) for d in mdict["document_types"]],
                         [(["dcounter"], False), (["dshared"], True)])
        mbytes = (json.dumps(mdict, indent=2) + "\n").encode("utf-8")
        app_files.append((".dagda-install.json", mbytes))

        archive = windows.build_archive(mbytes, app_files)
        # Build a minimal valid PE32+ stub image (512 bytes)
        stub = bytearray(512)
        stub[0:2] = b"MZ"
        pe_off = 0x80
        struct.pack_into("<I", stub, 0x3C, pe_off)
        stub[pe_off:pe_off + 4] = b"PE\0\0"
        struct.pack_into("<H", stub, pe_off + 20, 240)  # SizeOfOptionalHeader
        opt = pe_off + 24
        struct.pack_into("<H", stub, opt, 0x20B)        # PE32+
        dd = opt + 112
        struct.pack_into("<I", stub, dd - 4, 16)        # NumberOfRvaAndSizes

        setup_bytes = windows.assemble_setup_exe(bytes(stub), archive)
        self.assertEqual(len(setup_bytes) % 8, 0)
        footer = setup_bytes[-60:]
        self.assertEqual(footer[:12], windows.FOOTER_MAGIC)
        arch_off, arch_len = struct.unpack_from("<QQ", footer, 12)
        self.assertEqual(arch_len, len(archive))
        self.assertEqual(setup_bytes[arch_off:arch_off + arch_len], archive)
        self.assertEqual(footer[28:60], hashlib.sha256(archive).digest())

        # Also test with an appended Authenticode-like certificate table (5 bytes padding + 64-byte cert).
        signed_bytes = bytearray(setup_bytes)
        signed_bytes += b"\x00" * 5
        cert_off = len(signed_bytes)
        cert_blob = b"\x40\x00\x00\x00\x00\x02\x02\x00" + b"\xAB" * 56
        signed_bytes += cert_blob
        struct.pack_into("<II", signed_bytes, dd + 4 * 8, cert_off, len(cert_blob))

        # Run the real Odin reader (dagda/installer) against both unsigned and signed payloads
        # whenever the pinned compiler is available.
        has_tools = (ROOT / ".tools").exists()
        if not has_tools:
            return
        with scratch_dir() as td:  # Windows may still lock the fresh exe
            unsigned_p = Path(td) / "unsigned-setup.exe"
            signed_p = Path(td) / "signed-setup.exe"
            unsigned_p.write_bytes(setup_bytes)
            signed_p.write_bytes(bytes(signed_bytes))
            checker = ROOT / "tests" / "packaging" / "installer_roundtrip"
            checker_bin = Path(td) / ("roundtrip.exe" if os.name == "nt" else "roundtrip")
            subprocess.run(windows.odin_build_cmd(ROOT, checker, checker_bin), check=True)
            for p, expect_signed in [(unsigned_p, "false"), (signed_p, "true")]:
                out = subprocess.check_output([str(checker_bin), str(p)], text=True)
                self.assertIn(f"OK id=dev.dagda.Counter version=0.5.0 signed={expect_signed} entries={1 + len(app_files)}", out)
                self.assertIn("ENTRY kind=0 path=install.json", out)
                self.assertIn("ENTRY kind=2 path=counter.exe", out)
                self.assertIn("DOC ext=dcounter mime=application/x-dagda-counter open_with_only=false", out)
                self.assertIn("DOC ext=dshared mime=application/x-dagda-shared open_with_only=true", out)


class StaticNoticeTests(unittest.TestCase):
    def fake_repo(self, t: Path) -> Path:
        (t / "LICENSE").write_text("Apache License 2.0")
        (t / "dagda.lock").write_text(json.dumps({"odin": {"version": "dev-test"}}))
        (t / ".tools" / "odin-dev-test").mkdir(parents=True)
        (t / ".tools" / "odin-dev-test" / "LICENSE").write_text("zlib")
        (t / "LICENSES").mkdir()
        (t / "LICENSES" / "Unicode-3.0.txt").write_text("UNICODE LICENSE V3")
        (t / "LICENSES" / ".hidden").write_text("ignored")
        return t

    def test_dagda_odin_and_licenses_dir_are_always_included(self):
        with tempfile.TemporaryDirectory() as t:
            repo = self.fake_repo(Path(t))
            app = notices.Notice("My app's parser", repo / "LICENSE")
            got = notices.static_notices([app], repo)
            self.assertEqual([n.component for n in got],
                             ["Dagda", "Odin core, base and runtime packages", "Unicode-3.0", "My app's parser"])
            self.assertEqual(got[1].file, repo / ".tools" / "odin-dev-test" / "LICENSE")

    def test_optional_pdfium_notices_are_not_bundled_by_default(self):
        with tempfile.TemporaryDirectory() as t:
            repo = self.fake_repo(Path(t))
            (repo / "LICENSES" / "pdfium").mkdir()
            (repo / "LICENSES" / "pdfium" / "pdfium-BSD-3-Clause.txt").write_text("BSD-3-Clause")
            got = notices.static_notices([], repo)
            self.assertFalse(any("pdfium" in n.component.lower() or "pdfium" in str(n.file).lower() for n in got), got)

        pdfium_dir = ROOT / "LICENSES" / "pdfium"
        for name in ("pdfium-BSD-3-Clause.txt", "pdfium-binaries-MIT.txt", "THIRD-PARTY-NOTICES.txt"):
            self.assertTrue((pdfium_dir / name).is_file(), name)
        if (ROOT / ".tools").exists():
            got_real = notices.static_notices([], ROOT)
            self.assertFalse(
                any("pdfium" in n.component.lower() or "pdfium" in str(n.file).lower() for n in got_real),
                got_real,
            )

    def test_missing_odin_license_is_an_error(self):
        with tempfile.TemporaryDirectory() as t:
            repo = self.fake_repo(Path(t))
            (repo / ".tools" / "odin-dev-test" / "LICENSE").unlink()
            with self.assertRaises(PackagingError) as cm:
                notices.static_notices([], repo)
            self.assertIn("setup-odin", str(cm.exception))

    def test_written_into_third_party_list(self):
        with tempfile.TemporaryDirectory() as t:
            repo = self.fake_repo(Path(t))
            lic = Path(t) / "app-LICENSE.txt"
            lic.write_text("MIT")
            m = manifest.load(write_manifest(Path(t), notices=[{"component": "Example parser", "file": str(lic)}]))
            lines = []
            notices.add_static_notices(lines, m, Path(t) / "out" / "licenses", "licenses/", "counter.exe", repo)
            text = "\n".join(lines)
            self.assertIn("Compiled into counter.exe:", text)
            for want in ("Dagda", "Odin core, base and runtime packages", "Example parser"):
                self.assertIn(want, text)
            for line in lines:
                if line.strip().startswith("license: licenses/"):
                    self.assertTrue((Path(t) / "out" / line.split("license: ", 1)[1]).is_file(), line)

    def test_manifest_notice_validation(self):
        with tempfile.TemporaryDirectory() as t:
            for bad, message in [({"component": "x", "file": "missing.txt"}, "not found"),
                                 ({"component": "x"}, "file"), ("LICENSE", "must be an object")]:
                with self.subTest(bad=bad), self.assertRaises(PackagingError) as cm:
                    manifest.load(write_manifest(Path(t), notices=[bad]))
                self.assertIn(message, str(cm.exception))

    def test_same_file_names_and_components_never_overwrite(self):
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            (t / "repo").mkdir()
            repo = self.fake_repo(t / "repo")
            entries = []
            contents = {"lib-a": b"lib-a: MIT\n", "lib-b": b"lib-b: BSD-2-Clause\n",
                        "lib-c": b"lib-c: Zlib\n", "lib-d": b"lib-d: ISC\n"}
            components = {"lib-a": "Parser", "lib-b": "Parser", "lib-c": "parser", "lib-d": "PARSER"}
            for lib, data in contents.items():
                (t / lib / "LICENSES").mkdir(parents=True)
                (t / lib / "LICENSES" / "LICENSE").write_bytes(data)
                entries.append({"component": components[lib], "file": str(t / lib / "LICENSES" / "LICENSE")})
            m = manifest.load(write_manifest(t, notices=entries))
            out = t / "out"
            lines = []
            notices.add_static_notices(lines, m, out / "licenses", "licenses/", "counter.exe", repo)

            refs = [l.split("license: ", 1)[1] for l in lines if l.strip().startswith("license: ")]
            self.assertEqual(len(refs), 3 + len(contents))     # Dagda, Odin, Unicode-3.0, then the four
            self.assertEqual(len({r.lower() for r in refs}), len(refs), refs)
            self.assertEqual(sorted(p.name for p in (out / "licenses").iterdir()), sorted(r.split("/")[-1] for r in refs))
            want = [(repo / "LICENSE").read_bytes(), (repo / ".tools/odin-dev-test/LICENSE").read_bytes(),
                    (repo / "LICENSES/Unicode-3.0.txt").read_bytes()] + list(contents.values())
            for ref, data in zip(refs, want):
                self.assertEqual((out / ref).read_bytes(), data, ref)
            # The same inputs give the same names.
            again = []
            notices.add_static_notices(again, m, t / "out2" / "licenses", "licenses/", "counter.exe", repo)
            self.assertEqual(again, lines)

    def test_collision_with_an_existing_license_file_is_refused_before_copying(self):
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            (t / "repo").mkdir()
            repo = self.fake_repo(t / "repo")
            m = manifest.load(write_manifest(t))
            lic = t / "out" / "licenses"
            lic.mkdir(parents=True)
            first = notices.static_notice_names(notices.static_notices([], repo))[1]
            (lic / first.upper()).write_bytes(b"bundled library notice")
            with self.assertRaises(PackagingError) as cm:
                notices.add_static_notices([], m, lic, "licenses/", "counter.exe", repo)
            self.assertIn("collides", str(cm.exception))
            self.assertEqual(sorted(p.name for p in lic.iterdir()), [first.upper()])   # nothing copied
            self.assertEqual((lic / first.upper()).read_bytes(), b"bundled library notice")


class RepositoryNoticeTests(unittest.TestCase):
    # Odin vendor packages that are only bindings to a shared library the
    # packager bundles with that library's own notice. Every other vendor
    # package compiles third-party code into the app executable.
    # sdl3 binds a shared library that ships separately. darwin binds Apple's
    # system frameworks; its Odin code falls under the Odin license, which
    # dagda-package already ships. x11 binds the desktop's own libX11 and
    # libXrandr (loaded at run time for the LCD stripe probe, #413); its Odin
    # code also falls under the Odin license.
    BINDINGS_ONLY = {"sdl3", "darwin", "x11"}

    def test_statically_linked_vendor_packages_have_a_notice_in_LICENSES(self):
        import re
        imported = set()
        for f in (ROOT / "dagda").rglob("*.odin"):
            imported |= set(re.findall(r'"vendor:([A-Za-z0-9_]+)', f.read_text(encoding="utf-8")))
        lic_dir = ROOT / "LICENSES"
        have = {p.name.lower() for p in lic_dir.iterdir()} if lic_dir.is_dir() else set()
        for pkg in sorted(imported - self.BINDINGS_ONLY):
            with self.subTest(vendor=pkg):
                self.assertTrue(any(n.startswith(pkg.lower()) for n in have),
                                f"dagda/ imports vendor:{pkg}, which is compiled into every app; add its license "
                                f"as LICENSES/{pkg}-<SPDX>.txt so dagda-package ships it")

    def test_unicode_derived_tables_ship_the_unicode_license(self):
        derived = [f for f in (ROOT / "dagda").rglob("*.odin")
                   if "Unicode Character Database" in f.read_text(encoding="utf-8")]
        if derived:
            self.assertTrue((ROOT / "LICENSES" / "Unicode-3.0.txt").is_file(),
                            f"{derived[0]} is derived from Unicode data; LICENSES/Unicode-3.0.txt must ship with it")


class OutputOwnershipTests(unittest.TestCase):
    def test_refuses_unmarked_non_empty_directory(self):
        with tempfile.TemporaryDirectory() as t:
            (Path(t) / "precious.txt").write_text("keep me")
            with self.assertRaises(PackagingError):
                prepare_out(Path(t))
            self.assertEqual((Path(t) / "precious.txt").read_text(), "keep me")

    def test_new_or_empty_directory_is_claimed_and_reusable(self):
        with tempfile.TemporaryDirectory() as t:
            out = prepare_out(Path(t) / "dist")
            self.assertTrue((out / OUT_MARKER).is_file())
            stage = fresh_dir(out / "staging" / "app", out)
            (stage / "f").write_text("x")
            out2 = prepare_out(out)                      # second run reuses its own directory
            fresh_dir(out2 / "staging" / "app", out2)
            self.assertFalse((stage / "f").exists())

    def test_never_removes_outside_or_through_symlinks(self):
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            victim = root / "victim"
            victim.mkdir()
            (victim / "data").write_text("keep")
            out = prepare_out(root / "dist")
            for bad in [root / "victim", out, out / ".." / "victim"]:
                with self.assertRaises(PackagingError):
                    remove_output(bad, out)
            os.symlink(victim, out / "link")
            with self.assertRaises(PackagingError):
                fresh_dir(out / "link" / "sub", out)
            with self.assertRaises(PackagingError):
                remove_output(out / "link", out)
            self.assertEqual((victim / "data").read_text(), "keep")
            link_out = root / "linked-out"
            os.symlink(victim, link_out)
            with self.assertRaises(PackagingError):
                prepare_out(link_out)


class FileWriterTests(unittest.TestCase):
    """The helpers every packager writes through, run on this interpreter.

    The macOS job runs these with /usr/bin/python3 (3.9) before packaging,
    so an API newer than the oldest supported Python fails here first.
    """

    def test_write_text_uses_lf_and_mode(self):
        from dagda_package.util import copy_file, write_text
        with tempfile.TemporaryDirectory() as t:
            p = write_text(Path(t) / "a" / "launcher", "line1\nline2\n", 0o755)
            self.assertEqual(p.read_bytes(), b"line1\nline2\n")
            self.assertTrue(os.access(p, os.X_OK) or os.name == "nt")
            q = copy_file(p, Path(t) / "b" / "copy", 0o644)
            self.assertEqual(q.read_bytes(), b"line1\nline2\n")

    def test_generated_files_write_on_this_python(self):
        from dagda_package.util import write_text
        m = manifest.load(COUNTER)
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            write_text(d / "x.desktop", linux.desktop_entry(m))
            write_text(d / "x.xml", linux.mime_xml(m))
            write_text(d / "install.json", json.dumps(windows.install_manifest_dict(m, "c.ico", ["counter.exe"], 1)))
            with open(d / "Info.plist", "wb") as f:
                plistlib.dump(macos.info_plist(m), f)
            icons.write_icns(m.icons, d / "x.icns")
            icons.write_ico(m.icons, d / "x.ico")
            self.assertEqual(plistlib.loads((d / "Info.plist").read_bytes())["CFBundleExecutable"], "counter")


class URLSchemePackagingTests(unittest.TestCase):
    def test_manifest_url_schemes_parsing_and_validation(self):
        with tempfile.TemporaryDirectory() as t:
            m = manifest.load(write_manifest(
                Path(t),
                url_schemes=["myapp", {"scheme": "my-app+2", "name": "My App Deep Link"}],
            ))
            self.assertEqual([(u.scheme, u.name) for u in m.url_schemes], [
                ("myapp", "Dagda Counter URL"),
                ("my-app+2", "My App Deep Link"),
            ])

        bad_cases = [
            ("not-a-list", "must be a list"),
            (["MyApp"], "invalid URL scheme"),
            (["c"], "invalid URL scheme"),
            (["1app"], "invalid URL scheme"),
            (["my_app"], "invalid URL scheme"),
            (["myapp", "myapp"], "duplicate URL scheme"),
            ([{"scheme": "myapp", "extra": 1}], "unknown field"),
            ([123], "must be a scheme string"),
        ]
        for raw, msg in bad_cases:
            with self.subTest(raw=raw), tempfile.TemporaryDirectory() as t:
                with self.assertRaises(PackagingError) as cm:
                    manifest.load(write_manifest(Path(t), url_schemes=raw))
                self.assertIn(msg, str(cm.exception))

    def test_macos_info_plist_url_schemes(self):
        # Manifest without url_schemes omits CFBundleURLTypes.
        plain = manifest.load(COUNTER)
        self.assertNotIn("CFBundleURLTypes", macos.info_plist(plain))

        with tempfile.TemporaryDirectory() as t:
            m = manifest.load(write_manifest(
                Path(t),
                url_schemes=[{"scheme": "dagda-demo", "name": "Dagda Demo link"}],
            ))
            p = plistlib.loads(plistlib.dumps(macos.info_plist(m)))
            self.assertEqual(p["CFBundleURLTypes"], [{
                "CFBundleTypeRole": "Editor",
                "CFBundleURLName": "dev.dagda.Counter.dagda-demo",
                "CFBundleURLSchemes": ["dagda-demo"],
            }])

    def test_linux_desktop_entry_url_schemes(self):
        with tempfile.TemporaryDirectory() as t:
            # Combined with document_types
            m = manifest.load(write_manifest(
                Path(t),
                opens_files=False,
                url_schemes=[{"scheme": "dagda-demo", "name": "Dagda Demo link"}],
            ))
            d = linux.desktop_entry(m)
            self.assertIn("Exec=@PREFIX@/bin/counter %u\n", d)
            self.assertIn("MimeType=application/x-dagda-counter;application/x-dagda-shared;x-scheme-handler/dagda-demo;\n", d)
            # AppImage desktop entry uses bare executable with %u as well
            ai = linux.desktop_entry(m, exec_target=m.executable, extra=[f"X-AppImage-Version={m.version}"])
            self.assertIn("Exec=counter %u\n", ai)
            self.assertIn("MimeType=application/x-dagda-counter;application/x-dagda-shared;x-scheme-handler/dagda-demo;\n", ai)

            # URL schemes only (no document_types)
            m2 = manifest.load(write_manifest(
                Path(t),
                document_types=[],
                opens_files=False,
                url_schemes=["myapp"],
            ))
            d2 = linux.desktop_entry(m2)
            self.assertIn("Exec=@PREFIX@/bin/counter %u\n", d2)
            self.assertIn("MimeType=x-scheme-handler/myapp;\n", d2)

    def test_windows_install_manifest_url_schemes(self):
        # The Dagda installer registers what install.json lists;
        # dagda/installer/plan_test.odin checks the registry keys it writes.
        with tempfile.TemporaryDirectory() as t:
            m = manifest.load(write_manifest(
                Path(t),
                document_types=[],
                opens_files=False,
                url_schemes=[{"scheme": "dagda-demo", "name": "Dagda Demo link"}],
            ))
            d = windows.install_manifest_dict(m, "counter.ico", ["counter.exe"], 1)
            self.assertEqual(d["url_schemes"], [{"scheme": "dagda-demo", "name": "Dagda Demo link"}])
            self.assertEqual(d["document_types"], [])
            self.assertEqual(d["executable"], "counter.exe")
            self.assertEqual(d["icon"], "counter.ico")


class PdfPackagingTests(unittest.TestCase):
    def test_without_with_pdf_has_no_pdfium_notices(self):
        found = notices.static_notices([])
        self.assertTrue(found)
        for n in found:
            self.assertNotIn("pdfium", str(n.file).lower(), n)
            self.assertNotIn("pdfium", n.component.lower(), n)

        with tempfile.TemporaryDirectory() as td:
            lic_dir = Path(td) / "licenses"
            lines = []
            notices.add_static_notices(lines, manifest.load(COUNTER), lic_dir, "licenses/", "counter")
            for p in lic_dir.iterdir():
                self.assertNotIn("pdfium", p.name.lower(), p)
            self.assertNotIn("pdfium", "\n".join(lines).lower())

    def test_pdfium_lock_library_and_notices(self):
        for target, rel in (
            ("linux", Path("lib") / "libpdfium.so"),
            ("macos", Path("lib") / "libpdfium.dylib"),
            ("windows", Path("bin") / "pdfium.dll"),
        ):
            ver = pdf_pkg.pdfium_version(target)
            self.assertTrue(ver.startswith("chromium-"), (target, ver))
            with tempfile.TemporaryDirectory() as td:
                fake_dir = Path(td)
                with self.assertRaises(PackagingError) as cm:
                    pdf_pkg.pdfium_library_path(target, pdfium_dir=fake_dir)
                self.assertIn("setup-pdfium", str(cm.exception))
                lib = fake_dir / rel
                lib.parent.mkdir(parents=True, exist_ok=True)
                lib.write_bytes(b"fake-pdfium")
                self.assertEqual(pdf_pkg.pdfium_library_path(target, pdfium_dir=fake_dir), lib)

        pdf_notes = pdf_pkg.pdfium_notices()
        names = {n.file.name for n in pdf_notes}
        self.assertIn("pdfium-BSD-3-Clause.txt", names)
        self.assertIn("pdfium-binaries-MIT.txt", names)
        self.assertIn("THIRD-PARTY-NOTICES.txt", names)

    def test_cli_forwards_with_pdf_flags(self):
        from dagda_package import cli
        for target, mod in (("linux", linux), ("macos", macos), ("windows", windows)):
            seen = {}
            real_package, real_host = mod.package, cli._require_host
            mod.package = lambda *a, **kw: seen.update(kw) or {}
            cli._require_host = lambda *_: None
            try:
                with tempfile.TemporaryDirectory() as td, redirect_stdout(io.StringIO()):
                    binary = Path(td) / "counter"
                    helper = Path(td) / "helper"
                    pdf_dir = Path(td) / "pdfium"
                    binary.write_bytes(b"bin")
                    helper.write_bytes(b"hlp")
                    pdf_dir.mkdir()
                    cli.main([target, "--manifest", str(COUNTER), "--binary", str(binary),
                              "--out", str(Path(td) / "out1")])
                    self.assertFalse(seen.get("with_pdf"))
                    seen.clear()
                    cli.main([target, "--manifest", str(COUNTER), "--binary", str(binary),
                              "--out", str(Path(td) / "out2"),
                              "--with-pdf", "--pdf-helper", str(helper), "--pdfium-dir", str(pdf_dir)])
                    self.assertTrue(seen.get("with_pdf"))
                    self.assertEqual(seen.get("pdf_helper"), helper.resolve())
                    self.assertEqual(seen.get("pdfium_dir"), pdf_dir.resolve())
            finally:
                mod.package, cli._require_host = real_package, real_host

    def test_linux_package_with_and_without_pdf(self):
        import tarfile

        class FakeProc:
            def __init__(self, stdout=""):
                self.stdout = stdout

        m = manifest.load(COUNTER)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            binary = root / "counter"
            binary.write_bytes(b"elf-app")
            helper = root / "dagda-pdf-render"
            helper.write_bytes(b"elf-helper")
            pdf_dir = root / "pdfium"
            (pdf_dir / "lib").mkdir(parents=True)
            (pdf_dir / "lib" / "libpdfium.so").write_bytes(b"elf-pdfium")

            patchelf_calls = []
            real_which = linux._which
            real_closure = linux.library_closure
            real_fonts = linux.find_fonts
            real_run = linux.run

            def fake_run(cmd, **kw):
                s = [str(c) for c in cmd]
                patchelf_calls.append(s)
                if "--print-rpath" in s:
                    return FakeProc("")
                return FakeProc("")

            linux._which = lambda tool: "/usr/bin/patchelf" if tool == "patchelf" else None
            linux.library_closure = lambda _: {}
            linux.find_fonts = lambda _: []
            linux.run = fake_run
            try:
                out_no = prepare_out(root / "out-no")
                with redirect_stdout(io.StringIO()):
                    res_no = linux.package(m, binary, out_no, appimage=False, with_pdf=False)
                app_dir_no = res_no["stage"] / "lib" / m.id
                doc_dir_no = res_no["stage"] / "share" / "doc" / m.id
                self.assertFalse((app_dir_no / "dagda-pdf-render").exists())
                self.assertFalse((app_dir_no / "libpdfium.so").exists())
                self.assertNotIn("pdfium", (doc_dir_no / "THIRD-PARTY.txt").read_text().lower())
                self.assertFalse(any("pdfium" in p.name.lower() for p in (doc_dir_no / "licenses").iterdir()))

                patchelf_calls.clear()
                out_yes = prepare_out(root / "out-yes")
                with redirect_stdout(io.StringIO()):
                    res_yes = linux.package(
                        m, binary, out_yes, appimage=False,
                        with_pdf=True, pdf_helper=helper, pdfium_dir=pdf_dir,
                    )
                app_dir = res_yes["stage"] / "lib" / m.id
                doc_dir = res_yes["stage"] / "share" / "doc" / m.id
                self.assertTrue((app_dir / "dagda-pdf-render").is_file())
                self.assertTrue((app_dir / "libpdfium.so").is_file())
                third = (doc_dir / "THIRD-PARTY.txt").read_text()
                self.assertIn("Bundled PDF renderer", third)
                lic_names = [p.name for p in (doc_dir / "licenses").iterdir()]
                self.assertTrue(any("pdfium-BSD-3-Clause.txt" in n for n in lic_names), lic_names)
                self.assertTrue(any("THIRD-PARTY-NOTICES.txt" in n for n in lic_names), lic_names)
                self.assertTrue(any("--set-rpath" in c and str(app_dir / "dagda-pdf-render") in c for c in patchelf_calls))
                self.assertTrue(any("--set-rpath" in c and str(app_dir / "libpdfium.so") in c for c in patchelf_calls))
                with tarfile.open(res_yes["tarball"], "r:gz") as tf:
                    members = tf.getnames()
                    self.assertTrue(any(name.endswith(f"/lib/{m.id}/dagda-pdf-render") for name in members))
                    self.assertTrue(any(name.endswith(f"/lib/{m.id}/libpdfium.so") for name in members))
            finally:
                linux._which = real_which
                linux.library_closure = real_closure
                linux.find_fonts = real_fonts
                linux.run = real_run

    def test_macos_codesign_signs_pdf_helper_and_dylib(self):
        calls = []
        real_run = macos.run
        macos.run = lambda cmd, **kw: calls.append([str(c) for c in cmd])
        try:
            with tempfile.TemporaryDirectory() as td:
                app = Path(td) / "Counter.app"
                (app / "Contents" / "Frameworks").mkdir(parents=True)
                (app / "Contents" / "MacOS").mkdir(parents=True)
                with open(app / "Contents" / "Info.plist", "wb") as f:
                    plistlib.dump({"CFBundleExecutable": "counter"}, f)
                (app / "Contents" / "Frameworks" / "libSDL3.0.dylib").write_bytes(b"")
                (app / "Contents" / "MacOS" / "counter").write_bytes(b"")
                (app / "Contents" / "MacOS" / "dagda-pdf-render").write_bytes(b"")
                (app / "Contents" / "MacOS" / "libpdfium.dylib").write_bytes(b"")

                macos.codesign(app, "Developer ID Application: Example (TEAM)", None, True, True, None, [])
        finally:
            macos.run = real_run

        # Order: Frameworks dylib, MacOS libpdfium.dylib, MacOS dagda-pdf-render, outer app, verify.
        self.assertEqual(len(calls), 5, calls)
        self.assertTrue(calls[0][-1].endswith("libSDL3.0.dylib"), calls[0])
        self.assertTrue(calls[1][-1].endswith("libpdfium.dylib"), calls[1])
        self.assertTrue(calls[2][-1].endswith("dagda-pdf-render"), calls[2])
        self.assertIn("runtime", calls[2])
        self.assertTrue(calls[3][-1].endswith("Counter.app"), calls[3])
        self.assertIn("--verify", calls[4])

    def test_windows_package_with_and_without_pdf(self):
        import zipfile

        m = manifest.load(COUNTER)
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            binary = root / "counter.exe"
            binary.write_bytes(b"pe-app")
            helper = root / "dagda-pdf-render.exe"
            helper.write_bytes(b"pe-helper")
            pdf_dir = root / "pdfium"
            (pdf_dir / "bin").mkdir(parents=True)
            (pdf_dir / "bin" / "pdfium.dll").write_bytes(b"pe-pdfium")

            real_closure = windows.dll_closure
            real_check = windows.check_folder
            real_vc = windows.vc_redist_dirs
            windows.dll_closure = lambda *a, **kw: {}
            windows.check_folder = lambda *a, **kw: []
            windows.vc_redist_dirs = lambda: []
            try:
                out_no = prepare_out(root / "out-no")
                with redirect_stdout(io.StringIO()):
                    res_no = windows.package(m, binary, out_no, dll_dirs=[], installer=False, with_pdf=False)
                self.assertFalse((res_no["folder"] / "dagda-pdf-render.exe").exists())
                self.assertFalse((res_no["folder"] / "pdfium.dll").exists())
                self.assertNotIn("pdfium", (res_no["folder"] / "THIRD-PARTY.txt").read_text().lower())

                out_yes = prepare_out(root / "out-yes")
                with redirect_stdout(io.StringIO()):
                    res_yes = windows.package(
                        m, binary, out_yes, dll_dirs=[], installer=False,
                        with_pdf=True, pdf_helper=helper, pdfium_dir=pdf_dir,
                    )
                self.assertTrue((res_yes["folder"] / "dagda-pdf-render.exe").is_file())
                self.assertTrue((res_yes["folder"] / "pdfium.dll").is_file())
                self.assertIn("Bundled PDF renderer", (res_yes["folder"] / "THIRD-PARTY.txt").read_text())
                lic_names = [p.name for p in (res_yes["folder"] / "licenses").iterdir()]
                self.assertTrue(any("pdfium-BSD-3-Clause.txt" in n for n in lic_names), lic_names)
                with zipfile.ZipFile(res_yes["zip"]) as zf:
                    names = zf.namelist()
                    self.assertTrue(any(n.endswith("/dagda-pdf-render.exe") for n in names))
                    self.assertTrue(any(n.endswith("/pdfium.dll") for n in names))
                    self.assertTrue(any("pdfium-BSD-3-Clause.txt" in n for n in names))
            finally:
                windows.dll_closure = real_closure
                windows.check_folder = real_check
                windows.vc_redist_dirs = real_vc


class RedactionTests(unittest.TestCase):
    def test_secrets_never_reach_the_log_or_error(self):
        secret = "s3cr3t-value"
        buf = io.StringIO()
        with redirect_stdout(buf):
            run([sys.executable, "-c", "pass", secret], secrets=[secret])
            with self.assertRaises(PackagingError) as cm:
                run([sys.executable, "-c", f"import sys; print({secret!r}); sys.exit(3)", secret],
                    secrets=[secret], capture=True)
        self.assertNotIn(secret, buf.getvalue())
        self.assertNotIn(secret, str(cm.exception))
        self.assertIn("***", str(cm.exception))


if __name__ == "__main__":
    unittest.main(verbosity=2)
