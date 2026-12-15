#!/usr/bin/env python3
"""Unit tests for update manifests and signing (#353), on any host.

    python3 tests/packaging/test_update_manifest.py

The app side (dagda/update) verifies with Odin's core:crypto/ed25519; both
sides are checked against the RFC 8032 test vectors, and the end-to-end test
(examples/updates/tests/updates_e2e_test.py) has a real app verify what this
signs.
"""
import base64
from datetime import datetime, timedelta, timezone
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


class ExpiryAndRotationTests(Fixture):
    def setUp(self):
        super().setUp()
        self.key2_path, self.public2 = quiet(update.keygen, self.tmp / "keys2")
        self.key3_path, self.public3 = quiet(update.keygen, self.tmp / "keys3")

    def test_duration_and_rfc3339_parsing(self):
        self.assertEqual(update.parse_duration("30d"), timedelta(days=30))
        self.assertEqual(update.parse_duration("24h"), timedelta(hours=24))
        self.assertEqual(update.parse_duration("15m"), timedelta(minutes=15))
        self.assertEqual(update.parse_duration("60s"), timedelta(seconds=60))
        self.assertEqual(update.parse_duration("0s", allow_zero=True), timedelta(0))
        for bad in ("", "0d", "-5h", "30", "1y", "abc", "999999999999999d"):
            with self.assertRaises(PackagingError):
                update.parse_duration(bad)

        dt_z = update.parse_rfc3339("2027-06-01T12:30:00Z")
        dt_off = update.parse_rfc3339("2027-06-01T14:30:00+02:00")
        self.assertEqual(dt_z, dt_off)
        self.assertEqual(update.format_rfc3339(dt_off), "2027-06-01T12:30:00Z")
        for bad in (
            "2027-06-01",
            "2027-06-01T12:30:00",
            "2025-02-29T00:00:00Z",
            "2027-06-01T12:30:00+25:00",
            "2261-01-01T00:00:00Z",
            "2260-12-31T23:59:59-05:00",     # rolls over to UTC year 2261
            "\u0662\u0660\u0662\u0667-01-15T00:00:00Z",  # Unicode Arabic-Indic digits
        ):
            with self.assertRaises(PackagingError):
                update.parse_rfc3339(bad)

    def test_resolve_expires_validation_and_warnings(self):
        fixed_now = datetime(2027, 6, 1, 12, 0, 0, tzinfo=timezone.utc)
        # Past or equal expiry is refused unless allow_past_expiry=True.
        for past in ("2027-06-01T12:00:00Z", "2020-01-01T00:00:00Z"):
            with self.assertRaisesRegex(PackagingError, "not in the future"):
                update.resolve_expires(expires=past, now=fixed_now)
            buf = io.StringIO()
            with redirect_stdout(buf):
                got = update.resolve_expires(expires=past, allow_past_expiry=True, now=fixed_now)
            self.assertEqual(got, past)
            self.assertIn("warning:", buf.getvalue())

        # Huge --max-age or resolved year > 2260 raises PackagingError (never OverflowError).
        for huge in ("999999999999d", "100000d"):
            with self.assertRaises(PackagingError):
                update.resolve_expires(max_age=huge, now=fixed_now)

        # Lifetime > 90 days logs a warning.
        buf = io.StringIO()
        with redirect_stdout(buf):
            exp = update.resolve_expires(max_age="120d", now=fixed_now)
        self.assertEqual(exp, "2027-09-29T12:00:00Z")
        self.assertIn("exceeds 90 days", buf.getvalue())

        # Lifetime <= 90 days does not warn.
        buf = io.StringIO()
        with redirect_stdout(buf):
            update.resolve_expires(max_age="90d", now=fixed_now)
        self.assertNotIn("warning:", buf.getvalue())

    def test_issued_future_bound_in_publish_verify_and_cli(self):
        from contextlib import redirect_stderr
        fixed_now = datetime(2027, 6, 1, 12, 0, 0, tzinfo=timezone.utc)
        frag = self.fragment()

        # Far-future --issued (e.g. 2099) or > now + clock_tolerance is refused in publish.
        for bad_issued in ("2099-01-01T00:00:00Z", "2027-06-02T12:00:01Z"):
            out_bad = prepare_out(self.tmp / f"site-iss-{bad_issued[:4]}-{bad_issued[17:19]}")
            with self.assertRaisesRegex(PackagingError, "future"):
                quiet(update.publish, self.m.id, "1.1.0", [frag], out_bad, key_file=self.key_path,
                      expires="2099-07-01T00:00:00Z", issued=bad_issued, now=fixed_now)

        # Boundary: issued == now + 24h is accepted.
        out_ok = prepare_out(self.tmp / "site-iss-ok")
        quiet(update.publish, self.m.id, "1.1.0", [frag], out_ok, key_file=self.key_path,
              expires="2027-07-01T00:00:00Z", issued="2027-06-02T12:00:00Z", now=fixed_now)
        quiet(update.verify_dir, out_ok, self.public, now=fixed_now)

        # verify_dir refuses a manifest whose issued is > now + clock_tolerance.
        with self.assertRaisesRegex(PackagingError, "future"):
            quiet(update.verify_dir, out_ok, self.public, now=fixed_now - timedelta(seconds=1))
        with self.assertRaisesRegex(PackagingError, "future"):
            quiet(update.verify_dir, out_ok, self.public, clock_tolerance=timedelta(0), now=fixed_now)

        # CLI update-manifest refuses --issued in 2099 cleanly with exit 1.
        site_cli = self.tmp / "cli-iss-2099"
        err = io.StringIO()
        with redirect_stdout(io.StringIO()), redirect_stderr(err):
            self.assertEqual(cli.main([
                "update-manifest", "--manifest", str(PACKAGE), "--version", "1.1.0",
                "--fragment", str(frag), "--expires", "2099-07-01T00:00:00Z",
                "--issued", "2099-01-01T00:00:00Z",
                "--key-file", str(self.key_path), "--out", str(site_cli),
            ]), 1)
        self.assertIn("future", err.getvalue())

    def test_publish_default_expiry_max_age_explicit_and_legacy(self):
        fixed_now = datetime(2027, 6, 1, 12, 0, 0, tzinfo=timezone.utc)
        frag = self.fragment()

        # Default: 30 days from now, with signed "issued".
        out_def = prepare_out(self.tmp / "site-default")
        quiet(update.publish, self.m.id, "1.1.0", [frag], out_def, key_file=self.key_path, now=fixed_now)
        doc_def = json.loads((out_def / "update.json").read_text())
        self.assertEqual(doc_def["expires"], "2027-07-01T12:00:00Z")
        self.assertEqual(doc_def["issued"], "2027-06-01T12:00:00Z")

        # --max-age 72h.
        out_age = prepare_out(self.tmp / "site-age")
        quiet(update.publish, self.m.id, "1.1.0", [frag], out_age, key_file=self.key_path,
              max_age="72h", now=fixed_now)
        doc_age = json.loads((out_age / "update.json").read_text())
        self.assertEqual(doc_age["expires"], "2027-06-04T12:00:00Z")

        # Explicit --expires normalized to UTC.
        out_exp = prepare_out(self.tmp / "site-exp")
        quiet(update.publish, self.m.id, "1.1.0", [frag], out_exp, key_file=self.key_path,
              expires="2027-06-15T14:00:00+02:00", now=fixed_now)
        doc_exp = json.loads((out_exp / "update.json").read_text())
        self.assertEqual(doc_exp["expires"], "2027-06-15T12:00:00Z")

        # Legacy --no-expiry omits "expires"; verify_dir refuses by default, accepts with allow_no_expiry.
        out_leg = prepare_out(self.tmp / "site-legacy")
        quiet(update.publish, self.m.id, "1.1.0", [frag], out_leg, key_file=self.key_path,
              no_expiry=True, now=fixed_now)
        doc_leg = json.loads((out_leg / "update.json").read_text())
        self.assertNotIn("expires", doc_leg)
        with self.assertRaisesRegex(PackagingError, 'no "expires"'):
            quiet(update.verify_dir, out_leg, self.public, now=fixed_now)
        quiet(update.verify_dir, out_leg, self.public, allow_no_expiry=True, now=fixed_now)

        # Combining expiry options is refused.
        with self.assertRaises(PackagingError):
            update.resolve_expires(expires="2027-07-01T00:00:00Z", max_age="30d")

    def test_verify_expiry_and_clock_tolerance(self):
        fixed_now = datetime(2027, 6, 1, 12, 0, 0, tzinfo=timezone.utc)
        out = prepare_out(self.tmp / "site-exp-check")
        frag = self.fragment()
        quiet(update.publish, self.m.id, "1.1.0", [frag], out, key_file=self.key_path,
              expires="2027-06-01T12:00:00Z", allow_past_expiry=True, now=fixed_now)

        # Within default 24 h clock tolerance -> accepted.
        quiet(update.verify_dir, out, self.public, now=fixed_now + timedelta(hours=24))
        # Past default 24 h clock tolerance -> refused.
        with self.assertRaisesRegex(PackagingError, "expired"):
            quiet(update.verify_dir, out, self.public, now=fixed_now + timedelta(hours=24, seconds=1))
        # Even with allow_no_expiry=True, an expired timestamp is still refused.
        with self.assertRaisesRegex(PackagingError, "expired"):
            quiet(update.verify_dir, out, self.public, allow_no_expiry=True,
                  now=fixed_now + timedelta(hours=25))
        # Custom clock tolerance 0s.
        quiet(update.verify_dir, out, self.public, clock_tolerance=timedelta(0), now=fixed_now)
        with self.assertRaisesRegex(PackagingError, "expired"):
            quiet(update.verify_dir, out, self.public, clock_tolerance=timedelta(0),
                  now=fixed_now + timedelta(seconds=1))

        # Tampering with expires breaks the signature.
        raw = (out / "update.json").read_bytes()
        (out / "update.json").write_bytes(raw.replace(b"2027-06-01T12:00:00Z", b"2029-06-01T12:00:00Z"))
        with self.assertRaisesRegex(PackagingError, "signature"):
            quiet(update.verify_dir, out, self.public, now=fixed_now)

    def test_next_key_publish_verify_and_refusals(self):
        fixed_now = datetime(2027, 6, 1, 12, 0, 0, tzinfo=timezone.utc)
        frag = self.fragment()

        # Publishing with --next-key equal to signing key is refused.
        out_bad = prepare_out(self.tmp / "site-self-key")
        with self.assertRaisesRegex(PackagingError, "must differ"):
            quiet(update.publish, self.m.id, "1.1.0", [frag], out_bad, key_file=self.key_path,
                  next_key=self.public, now=fixed_now)

        # Small-order / invalid public key is refused.
        small_order = "01" + "00" * 31
        with self.assertRaisesRegex(PackagingError, "not a valid Ed25519"):
            quiet(update.publish, self.m.id, "1.1.0", [frag], out_bad, key_file=self.key_path,
                  next_key=small_order, now=fixed_now)

        # Valid transition manifest: signed by K1, announces next_key=K2.
        out_tr = prepare_out(self.tmp / "site-transition")
        quiet(update.publish, self.m.id, "1.1.0", [frag], out_tr, key_file=self.key_path,
              next_key=self.public2, max_age="30d", now=fixed_now)
        doc = quiet(update.verify_dir, out_tr, self.public, "dev.dagda.Updates", now=fixed_now)
        self.assertEqual(doc["next_key"], self.public2)

        # Tampering with next_key breaks signature.
        raw = (out_tr / "update.json").read_bytes()
        (out_tr / "update.json").write_bytes(raw.replace(self.public2.encode(), self.public3.encode()))
        with self.assertRaisesRegex(PackagingError, "signature"):
            quiet(update.verify_dir, out_tr, self.public, now=fixed_now)

        # Cutover manifest: signed by K2. Accepted when verifying with --public-key K1 --next-key K2,
        # or directly with --public-key K2, and refused with --public-key K1 alone.
        out_cut = prepare_out(self.tmp / "site-cutover")
        quiet(update.publish, self.m.id, "1.1.0", [frag], out_cut, key_file=self.key2_path,
              public_key_hex=self.public2, max_age="30d", now=fixed_now)
        with self.assertRaisesRegex(PackagingError, "signature"):
            quiet(update.verify_dir, out_cut, self.public, now=fixed_now)
        quiet(update.verify_dir, out_cut, self.public, next_key_hex=self.public2, now=fixed_now)
        quiet(update.verify_dir, out_cut, self.public2, now=fixed_now)

        # Signed cancel manifest ("next_key": null): published and verified cleanly.
        out_cancel = prepare_out(self.tmp / "site-cancel")
        quiet(update.publish, self.m.id, "1.1.0", [frag], out_cancel, key_file=self.key_path,
              cancel_next_key=True, max_age="30d", now=fixed_now)
        doc_cancel = quiet(update.verify_dir, out_cancel, self.public, "dev.dagda.Updates", now=fixed_now)
        self.assertIn("next_key", doc_cancel)
        self.assertIsNone(doc_cancel["next_key"])

    def test_cli_expiry_and_next_key_flags(self):
        from contextlib import redirect_stderr
        frag = self.fragment()
        site = self.tmp / "cli-site"
        with redirect_stdout(io.StringIO()):
            self.assertEqual(cli.main([
                "update-manifest", "--manifest", str(PACKAGE), "--version", "1.1.0",
                "--fragment", str(frag), "--expires", "2027-07-01T00:00:00Z",
                "--next-key", self.public2, "--key-file", str(self.key_path),
                "--public-key", self.public, "--out", str(site),
            ]), 0)
            self.assertEqual(cli.main([
                "update-verify", "--dir", str(site), "--public-key", self.public,
                "--app-id", "dev.dagda.Updates", "--now", "2027-06-15T00:00:00Z",
            ]), 0)
            # Within 24h tolerance passes; past 24h fails cleanly with exit 1.
            self.assertEqual(cli.main([
                "update-verify", "--dir", str(site), "--public-key", self.public,
                "--now", "2027-07-02T00:00:00Z", "--clock-tolerance", "24h",
            ]), 0)
            err = io.StringIO()
            with redirect_stderr(err):
                self.assertEqual(cli.main([
                    "update-verify", "--dir", str(site), "--public-key", self.public,
                    "--now", "2027-07-02T00:00:01Z", "--clock-tolerance", "24h",
                ]), 1)
            self.assertIn("expired", err.getvalue())

        # Legacy --no-expiry via CLI.
        site_leg = self.tmp / "cli-legacy"
        with redirect_stdout(io.StringIO()):
            self.assertEqual(cli.main([
                "update-manifest", "--manifest", str(PACKAGE), "--version", "1.1.0",
                "--fragment", str(frag), "--no-expiry",
                "--key-file", str(self.key_path), "--out", str(site_leg),
            ]), 0)
            err = io.StringIO()
            with redirect_stderr(err):
                self.assertEqual(cli.main([
                    "update-verify", "--dir", str(site_leg), "--public-key", self.public,
                ]), 1)
            self.assertIn("no \"expires\"", err.getvalue())
            self.assertEqual(cli.main([
                "update-verify", "--dir", str(site_leg), "--public-key", self.public,
                "--allow-no-expiry",
            ]), 0)

        # Past --expires refused without --allow-past-expiry, accepted with it.
        site_past = self.tmp / "cli-past"
        err = io.StringIO()
        with redirect_stdout(io.StringIO()), redirect_stderr(err):
            self.assertEqual(cli.main([
                "update-manifest", "--manifest", str(PACKAGE), "--version", "1.1.0",
                "--fragment", str(frag), "--expires", "2020-01-01T00:00:00Z",
                "--key-file", str(self.key_path), "--out", str(site_past),
            ]), 1)
        self.assertIn("not in the future", err.getvalue())
        with redirect_stdout(io.StringIO()):
            self.assertEqual(cli.main([
                "update-manifest", "--manifest", str(PACKAGE), "--version", "1.1.0",
                "--fragment", str(frag), "--expires", "2020-01-01T00:00:00Z",
                "--allow-past-expiry", "--key-file", str(self.key_path), "--out", str(site_past),
            ]), 0)

        # --cancel-next-key via CLI writes "next_key": null and verifies.
        site_cancel = self.tmp / "cli-cancel"
        with redirect_stdout(io.StringIO()):
            self.assertEqual(cli.main([
                "update-manifest", "--manifest", str(PACKAGE), "--version", "1.1.0",
                "--fragment", str(frag), "--expires", "2027-07-01T00:00:00Z",
                "--cancel-next-key", "--key-file", str(self.key_path), "--out", str(site_cancel),
            ]), 0)
            self.assertEqual(cli.main([
                "update-verify", "--dir", str(site_cancel), "--public-key", self.public,
                "--now", "2027-06-15T00:00:00Z",
            ]), 0)
        cancel_doc = json.loads((site_cancel / "update.json").read_text())
        self.assertIn("next_key", cancel_doc)
        self.assertIsNone(cancel_doc["next_key"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
