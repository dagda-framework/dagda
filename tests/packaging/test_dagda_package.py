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
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

from dagda_package import icons, linux, macos, manifest, pe, windows  # noqa: E402
from dagda_package.util import OUT_MARKER, PackagingError, fresh_dir, prepare_out, remove_output, run  # noqa: E402

COUNTER = ROOT / "examples" / "counter" / "package.json"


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
        for name in ["libc.so.6", "libm.so.6", "ld-linux-x86-64.so.2", "libGL.so.1", "libX11.so.6",
                     "libwayland-client.so.0", "libstdc++.so.6", "libasound.so.2", "libudev.so.1"]:
            self.assertTrue(linux.is_host_library(name), name)
        for name in ["libSDL3.so.0", "libfreetype.so.6", "libpng16.so.16", "libz.so.1", "libbrotlidec.so.1"]:
            self.assertFalse(linux.is_host_library(name), name)

    def test_desktop_entry_and_mime(self):
        m = manifest.load(COUNTER)
        d = linux.desktop_entry(m)
        self.assertIn("Exec=@PREFIX@/bin/counter\n", d)
        self.assertIn("Icon=dev.dagda.Counter\n", d)
        self.assertIn("MimeType=application/x-dagda-counter;\n", d)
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


class WindowsTests(unittest.TestCase):
    def test_vswhere_paths_with_spaces(self):
        out = ("C:\\Program Files\\Microsoft Visual Studio\\2022\\Enterprise\r\n"
               "D:\\VS Build Tools\\2022\r\n\r\n")
        self.assertEqual(windows.parse_vswhere_paths(out), [
            "C:\\Program Files\\Microsoft Visual Studio\\2022\\Enterprise",
            "D:\\VS Build Tools\\2022",
        ])

    def test_upgrade_cleanup_only_touches_previously_owned_files(self):
        with tempfile.TemporaryDirectory() as t:
            stage = Path(t) / "My App"
            (stage / "licenses").mkdir(parents=True)
            for f in ["counter.exe", "SDL3.dll", "licenses/SDL3--copyright"]:
                (stage / f).write_text("x")
            owned = windows.owned_file_list(stage)
        self.assertEqual(owned, [".dagda-installed-files", "counter.exe", "licenses\\SDL3--copyright", "SDL3.dll"])
        m = manifest.load(COUNTER)
        s = windows.inno_script(m, Path("C:/Build Dir/stage"), Path("C:/Build Dir/out"), "counter.ico",
                                sign=False, owned_files=owned)
        self.assertNotIn("[InstallDelete]", s)
        self.assertNotIn("*.dll", s)
        self.assertIn("[Code]", s)
        self.assertIn("if CompareText(F, 'SDL3.dll') = 0 then Result := True;", s)
        self.assertIn("ExpandConstant('{app}\\.dagda-installed-files')", s)
        self.assertIn("SafeRelative(F) and not ShippedByThisVersion(F)", s)
        self.assertIn("Pos('..', F) = 0", s)
        self.assertIn('Source: "C:/Build Dir/stage\\*"', s)

    def test_os_dlls(self):
        for name in ["KERNEL32.dll", "api-ms-win-crt-runtime-l1-1-0.dll", "USER32.dll", "ucrtbase.dll"]:
            self.assertTrue(windows.is_os_dll(name), name)
        for name in ["SDL3.dll", "freetype.dll", "VCRUNTIME140.dll", "MSVCP140.dll", "zlib1.dll"]:
            self.assertFalse(windows.is_os_dll(name), name)

    def test_inno_script(self):
        m = manifest.load(COUNTER)
        s = windows.inno_script(m, Path("C:/stage"), Path("C:/out"), "counter.ico", sign=False)
        self.assertIn("AppId={{" + m.windows_app_id[1:], s)
        self.assertIn("PrivilegesRequired=lowest", s)
        self.assertIn("ChangesAssociations=yes", s)
        self.assertIn('Subkey: "Software\\Classes\\.dcounter\\OpenWithProgids"', s)
        self.assertIn('ValueData: """{app}\\counter.exe"""', s)
        self.assertNotIn("SignTool", s)
        self.assertIn("SignTool=dagda", windows.inno_script(m, Path("C:/s"), Path("C:/o"), "c.ico", sign=True))

    def test_sign_command_validation(self):
        self.assertIsNone(windows.sign_command(None, None, None))
        cmd = windows.sign_command(None, json.dumps(["tool", "sign", "{file}"]), None)
        self.assertEqual(cmd, ["tool", "sign", "{file}"])
        for bad in ["not json", json.dumps(["tool", "sign"]), json.dumps("tool {file}")]:
            with self.assertRaises(PackagingError):
                windows.sign_command(None, bad, None)

    def test_inno_sign_param(self):
        p = windows._inno_sign_param([r"C:\Program Files\x\signtool.exe", "sign", "/sha1", "AB", "{file}"])
        self.assertEqual(p, r"dagda=$qC:\Program Files\x\signtool.exe$q sign /sha1 AB $f")

    @unittest.skipUnless(os.environ.get("DAGDA_TEST_PE"), "set DAGDA_TEST_PE to a built .exe")
    def test_pe_reader_on_real_binary(self):
        info = pe.read(Path(os.environ["DAGDA_TEST_PE"]))
        names = [n.lower() for n in info.imports]
        self.assertEqual(info.machine, 0x8664)
        self.assertIn("sdl3.dll", names)
        self.assertIn("kernel32.dll", names)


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
