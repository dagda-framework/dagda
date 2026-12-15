#!/usr/bin/env python3
"""Unit tests for update manifests and signing (#353), on any host.

    python3 tests/packaging/test_update_manifest.py

The app side (dagda/update) verifies with Odin's core:crypto/ed25519; both
sides are checked against the RFC 8032 test vectors, and the end-to-end test
(examples/updates/tests/updates_e2e_test.py) has a real app verify what this
signs.
"""
import base64
import hashlib
import io
import json
import os
import stat
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

from dagda_package import cli, ed25519, manifest, update  # noqa: E402
from dagda_package.util import PackagingError, prepare_out  # noqa: E402

PACKAGE = ROOT / "examples" / "updates" / "package.json"

# RFC 8032 section 7.1: TEST 1, TEST 2, TEST 3 (secret, public, message, signature).
RFC_VECTORS = [
    ("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
     "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", "",
     "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"),
    ("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
     "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", "72",
     "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"),
    ("c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
     "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025", "af82",
     "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a"),
]


def quiet(fn, *a, **kw):
    with redirect_stdout(io.StringIO()):
        return fn(*a, **kw)


class Ed25519Tests(unittest.TestCase):
    def test_rfc8032_vectors(self):
        for secret, public, msg, sig in RFC_VECTORS:
            s, p, m, g = (bytes.fromhex(x) for x in (secret, public, msg, sig))
            self.assertEqual(ed25519.public_key(s), p)
            self.assertEqual(ed25519.sign(s, m), g)
            self.assertTrue(ed25519.verify(p, m, g))

    def test_verify_rejects_tampering(self):
        secret, public, msg, sig = (bytes.fromhex(x) for x in RFC_VECTORS[2])
        self.assertFalse(ed25519.verify(public, msg + b"\x00", sig))
        self.assertFalse(ed25519.verify(public, msg, sig[:-1] + bytes([sig[-1] ^ 1])))
        self.assertFalse(ed25519.verify(bytes.fromhex(RFC_VECTORS[0][1]), msg, sig))
        self.assertFalse(ed25519.verify(public, msg, sig[:63]))
        # s >= L is refused (no malleability).
        s = int.from_bytes(sig[32:], "little") + ed25519.L
        self.assertFalse(ed25519.verify(public, msg, sig[:32] + s.to_bytes(32, "little")))


class Fixture(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="dagda-update-test-"))
        self.m = manifest.load(PACKAGE, "1.1.0")
        self.key_path, self.public = quiet(update.keygen, self.tmp / "keys")

    def tearDown(self):
        import shutil
        shutil.rmtree(self.tmp)

    def fragment(self, platform="linux-x86_64", name="updates-1.1.0.AppImage", body=b"\x7fELF new", m=None):
        out = prepare_out(self.tmp / f"dist-{platform}")
        art = out / name
        art.write_bytes(body)
        return quiet(update.write_fragment, m or self.m, out, platform, art)


class KeyTests(Fixture):
    def test_keygen_is_private_and_never_overwrites(self):
        if os.name == "posix":
            self.assertEqual(stat.S_IMODE(self.key_path.stat().st_mode), 0o600)
        secret = update.read_secret_key(self.key_path)
        self.assertEqual(ed25519.public_key(secret).hex(), self.public)
        with self.assertRaises(PackagingError):
            update.keygen(self.tmp / "keys")

    @unittest.skipUnless(os.name == "posix", "file modes")
    def test_group_readable_key_is_refused(self):
        os.chmod(self.key_path, 0o640)
        with self.assertRaisesRegex(PackagingError, "chmod 600"):
            update.read_secret_key(self.key_path)


class FragmentTests(Fixture):
    def test_fragment_records_size_and_digest(self):
        frag_path = self.fragment()
        frag = json.loads(frag_path.read_text())
        self.assertEqual(frag_path.name, "update-linux-x86_64.json")
        self.assertEqual(frag["kind"], "appimage")
        self.assertEqual(frag["size"], len(b"\x7fELF new"))
        self.assertEqual(frag["sha256"], hashlib.sha256(b"\x7fELF new").hexdigest())
        self.assertEqual(update.load_fragment(frag_path)["file"], "updates-1.1.0.AppImage")

    def test_artifact_changed_after_fragment_is_refused(self):
        frag_path = self.fragment()
        (frag_path.parent / "updates-1.1.0.AppImage").write_bytes(b"\x7fELF evil")
        with self.assertRaisesRegex(PackagingError, "changed after"):
            update.load_fragment(frag_path)

    def test_kinds_per_platform(self):
        self.assertEqual(update.kind_for("macos-arm64"), "app-zip")
        self.assertEqual(update.kind_for("windows-x64"), "installer")
        with self.assertRaises(PackagingError):
            self.fragment(platform="plan9-x")


class ManifestTests(Fixture):
    def frags(self):
        a = update.load_fragment(self.fragment())
        b = update.load_fragment(self.fragment("macos-arm64", "Dagda Updates-1.1.0.app.zip", b"PK zip"))
        return [a, b]

    def test_manifest_shape_and_relative_quoted_urls(self):
        doc = json.loads(update.build_manifest(self.m.id, "1.1.0", self.frags(), "Notes"))
        self.assertEqual(doc["format"], 1)
        self.assertEqual(doc["id"], "dev.dagda.Updates")
        self.assertEqual([a["platform"] for a in doc["artifacts"]], ["linux-x86_64", "macos-arm64"])
        self.assertEqual(doc["artifacts"][1]["url"], "Dagda%20Updates-1.1.0.app.zip")
        doc = json.loads(update.build_manifest(self.m.id, "1.1.0", self.frags(), "", "https://example.com/u/"))
        self.assertEqual(doc["artifacts"][0]["url"], "https://example.com/u/updates-1.1.0.AppImage")

    def test_refusals(self):
        frags = self.frags()
        with self.assertRaisesRegex(PackagingError, "not 1.2.0"):
            update.build_manifest(self.m.id, "1.2.0", frags)
        with self.assertRaisesRegex(PackagingError, "not 'dev.other"):
            update.build_manifest("dev.other.App", "1.1.0", frags)
        with self.assertRaisesRegex(PackagingError, "two fragments"):
            update.build_manifest(self.m.id, "1.1.0", frags + frags[:1])
        with self.assertRaisesRegex(PackagingError, "4096"):
            update.build_manifest(self.m.id, "1.1.0", frags, "n" * 4097)
        with self.assertRaisesRegex(PackagingError, "https"):
            update.build_manifest(self.m.id, "1.1.0", frags, "", "http://example.com/")
        with self.assertRaises(PackagingError):
            update.build_manifest(self.m.id, "1.1", frags)


class PublishTests(Fixture):
    def publish(self, **kw):
        out = prepare_out(self.tmp / "site")
        frag = self.fragment()
        return out, quiet(update.publish, self.m.id, "1.1.0", [frag], out, key_file=self.key_path, **kw)

    def test_publish_then_verify_like_an_app(self):
        out, res = self.publish(notes="Hello", public_key_hex=self.public)
        self.assertTrue((out / "updates-1.1.0.AppImage").is_file())
        data = (out / "update.json").read_bytes()
        sig = base64.b64decode((out / "update.json.sig").read_bytes())
        self.assertTrue(ed25519.verify(bytes.fromhex(self.public), data, sig))
        doc = quiet(update.verify_dir, out, self.public, "dev.dagda.Updates")
        self.assertEqual(doc["notes"], "Hello")

    def test_verify_refuses_tampering(self):
        out, _ = self.publish()
        manifest_bytes = (out / "update.json").read_bytes()
        (out / "update.json").write_bytes(manifest_bytes.replace(b'"1.1.0"', b'"9.9.9"'))
        with self.assertRaisesRegex(PackagingError, "signature"):
            quiet(update.verify_dir, out, self.public)
        (out / "update.json").write_bytes(manifest_bytes)
        (out / "updates-1.1.0.AppImage").write_bytes(b"\x7fELF evi")
        with self.assertRaisesRegex(PackagingError, "SHA-256"):
            quiet(update.verify_dir, out, self.public)
        _, other = quiet(update.keygen, self.tmp / "other")
        with self.assertRaisesRegex(PackagingError, "signature"):
            quiet(update.verify_dir, out, other)

    def test_wrong_public_key_is_refused_at_signing(self):
        _, other = quiet(update.keygen, self.tmp / "other")
        with self.assertRaisesRegex(PackagingError, "does not match"):
            self.publish(public_key_hex=other)

    def test_sign_command(self):
        secret = update.read_secret_key(self.key_path).hex()
        script = ("import base64,sys; sys.path.insert(0, %r); from dagda_package import ed25519; "
                  "print(base64.b64encode(ed25519.sign(bytes.fromhex(%r), open(sys.argv[1],'rb').read())).decode())"
                  % (str(ROOT / "scripts"), secret))
        out = prepare_out(self.tmp / "site-cmd")
        frag = self.fragment()
        env = dict(os.environ)
        os.environ["DAGDA_UPDATE_SIGN_COMMAND"] = json.dumps([sys.executable, "-c", script, "{file}"])
        try:
            with self.assertRaisesRegex(PackagingError, "needs --public-key"):
                quiet(update.publish, self.m.id, "1.1.0", [frag], out)
            quiet(update.publish, self.m.id, "1.1.0", [frag], out, public_key_hex=self.public)
            quiet(update.verify_dir, out, self.public)
            _, other = quiet(update.keygen, self.tmp / "other")
            with self.assertRaisesRegex(PackagingError, "does not verify"):
                quiet(update.publish, self.m.id, "1.1.0", [frag], out, public_key_hex=other)
        finally:
            os.environ.clear()
            os.environ.update(env)


class CliTests(Fixture):
    def test_keygen_fragment_manifest_verify(self):
        art = self.tmp / "my build.AppImage"
        art.write_bytes(b"\x7fELF built elsewhere")
        art.chmod(0o755)
        buf = io.StringIO()
        with redirect_stdout(buf):
            self.assertEqual(cli.main(["update-keygen", "--out", str(self.tmp / "k2")]), 0)
            self.assertEqual(cli.main(["update-fragment", "--manifest", str(PACKAGE), "--version", "1.1.0",
                                       "--platform", "linux-x86_64", "--file", str(art),
                                       "--out", str(self.tmp / "frag")]), 0)
            self.assertEqual(cli.main(["update-manifest", "--manifest", str(PACKAGE), "--version", "1.1.0",
                                       "--fragment", str(self.tmp / "frag" / "update-linux-x86_64.json"),
                                       "--notes", "From the CLI", "--key-file", str(self.tmp / "k2" / update.KEY_FILE_NAME),
                                       "--out", str(self.tmp / "site")]), 0)
        public = [l for l in buf.getvalue().splitlines() if l.startswith("public key: ")][0].split(": ")[1]
        self.assertIn(f"-define:DAGDA_UPDATE_PUBLIC_KEY={public}", buf.getvalue())
        with redirect_stdout(io.StringIO()):
            self.assertEqual(cli.main(["update-verify", "--dir", str(self.tmp / "site"), "--public-key", public,
                                       "--app-id", "dev.dagda.Updates"]), 0)
            # A wrong key fails with exit status 1 and a message, not a traceback.
            err = io.StringIO()
            from contextlib import redirect_stderr
            with redirect_stderr(err):
                self.assertEqual(cli.main(["update-verify", "--dir", str(self.tmp / "site"),
                                           "--public-key", self.public]), 1)
        self.assertIn("does not verify", err.getvalue())
        doc = json.loads((self.tmp / "site" / "update.json").read_text())
        self.assertEqual(doc["artifacts"][0]["url"], "my%20build.AppImage")

    def test_update_refuses_no_appimage_and_no_installer(self):
        from contextlib import redirect_stderr
        for args in (["linux", "--no-appimage"], ["windows", "--no-installer"]):
            err = io.StringIO()
            with redirect_stderr(err), redirect_stdout(io.StringIO()):
                code = cli.main(args + ["--manifest", str(PACKAGE), "--binary", "x", "--out",
                                        str(self.tmp / "o"), "--update"])
            self.assertEqual(code, 1)
            self.assertIn("--update needs", err.getvalue())


if __name__ == "__main__":
    unittest.main(verbosity=2)
