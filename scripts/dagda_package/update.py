"""Update manifests for dagda/update (#353, docs/updates.md).

A release publishes one directory over HTTPS:

    update.json        the manifest: app id, version, notes, and one artifact per platform
    update.json.sig    base64 of the Ed25519 signature over update.json's exact bytes
    <artifacts>        the files update.json names, with their sizes and SHA-256

The platform commands (`linux`, `macos`, `windows` with `--update`) write each
platform's artifact and an `update-<platform>.json` fragment beside it.
`update-manifest` merges fragments, signs the result and copies the artifacts
into a directory ready to upload. `update-keygen` makes the signing key;
`update-verify` checks a published directory the way an app does.
"""
from __future__ import annotations

import base64
import binascii
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
from pathlib import Path
from urllib.parse import quote, unquote

from . import ed25519
from .manifest import VERSION_RE, Manifest
from .util import PackagingError, env_value, log, remove_output, run, write_text

MANIFEST_FORMAT = 1
FRAGMENT_FORMAT = 1
MAX_NOTES_BYTES = 4096
DEFAULT_MAX_AGE_DAYS = 30
WARN_MAX_AGE_DAYS = 90
DEFAULT_CLOCK_TOLERANCE = timedelta(hours=24)
KINDS = {"macos": "app-zip", "linux": "appimage", "windows": "installer"}
PLATFORM_RE = re.compile(r"^(macos|linux|windows)-[a-z0-9_]+$", re.ASCII)
HEX64_RE = re.compile(r"^[0-9a-fA-F]{64}$", re.ASCII)
DURATION_RE = re.compile(r"^([0-9]+)([smhd])$", re.ASCII)
RFC3339_RE = re.compile(
    r"^([0-9]{4})-([0-9]{2})-([0-9]{2})[Tt]([0-9]{2}):([0-9]{2}):([0-9]{2})"
    r"(?:\.([0-9]+))?(?:([Zz])|([+-])([0-9]{2}):([0-9]{2}))$",
    re.ASCII,
)
KEY_FILE_NAME = "update-signing-key.txt"


def parse_duration(text: str, *, allow_zero: bool = False, what: str = "duration") -> timedelta:
    """Parse a duration like '30d', '24h', '15m', or '60s'."""
    m = DURATION_RE.match(text.strip())
    if not m:
        raise PackagingError(f"{what} must be a non-negative integer followed by s, m, h or d, got {text!r}")
    amount = int(m.group(1))
    unit = m.group(2)
    if amount == 0 and not allow_zero:
        raise PackagingError(f"{what} must be greater than zero, got {text!r}")
    seconds = amount * {"s": 1, "m": 60, "h": 3600, "d": 86400}[unit]
    try:
        return timedelta(seconds=seconds)
    except OverflowError:
        raise PackagingError(f"{what} is too large: {text!r}")


def parse_rfc3339(text: str, what: str = "timestamp") -> datetime:
    """Strictly parse an RFC 3339 timestamp with explicit timezone into UTC."""
    s = text.strip()
    m = RFC3339_RE.match(s)
    if not m or len(s) != len(text):
        raise PackagingError(f"{what} must be an RFC 3339 timestamp with timezone (e.g. 2027-01-15T00:00:00Z), got {text!r}")
    year, month, day, hour, minute, second = (int(m.group(i)) for i in range(1, 7))
    if minute == 59 and second == 60:
        second = 59
    frac = m.group(7)
    micro = int((frac + "000000")[:6]) if frac else 0
    if m.group(8):
        tz = timezone.utc
    else:
        sign = -1 if m.group(9) == "-" else 1
        oh, om = int(m.group(10)), int(m.group(11))
        if oh > 23 or om > 59:
            raise PackagingError(f"{what} has an out-of-range timezone offset: {text!r}")
        tz = timezone(timedelta(minutes=sign * (oh * 60 + om)))
    if year < 1970 or year > 2260:
        raise PackagingError(f"{what} year must be between 1970 and 2260, got {year}")
    try:
        dt = datetime(year, month, day, hour, minute, second, micro, tzinfo=tz)
    except ValueError as e:
        raise PackagingError(f"{what} is not a valid date/time ({e}): {text!r}")
    utc = dt.astimezone(timezone.utc)
    if utc.year < 1970 or utc.year > 2260:
        raise PackagingError(f"{what} UTC year must be between 1970 and 2260, got {utc.year}")
    return utc


def format_rfc3339(dt: datetime) -> str:
    """Format a UTC datetime as RFC 3339 seconds (YYYY-MM-DDTHH:MM:SSZ)."""
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def resolve_expires(*, expires: str | None = None, max_age: str | None = None,
                    no_expiry: bool = False, allow_past_expiry: bool = False,
                    now: datetime | None = None) -> str | None:
    """Resolve CLI/publish expiry arguments to a normalized RFC 3339 UTC string, or None."""
    chosen = sum(1 for x in (expires is not None, max_age is not None, no_expiry) if x)
    if chosen > 1:
        raise PackagingError("choose at most one of --expires, --max-age and --no-expiry")
    if no_expiry:
        return None
    cur = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    if expires is not None:
        dt = parse_rfc3339(expires, "--expires")
    else:
        delta = parse_duration(max_age, allow_zero=False, what="--max-age") if max_age is not None \
            else timedelta(days=DEFAULT_MAX_AGE_DAYS)
        try:
            dt = cur + delta
        except OverflowError:
            raise PackagingError(f"--max-age produces an expiry past year 2260: {max_age!r}")
    if dt.year < 1970 or dt.year > 2260:
        raise PackagingError(f"resolved expiry year must be between 1970 and 2260, got {dt.year}")
    if dt <= cur:
        if not allow_past_expiry:
            raise PackagingError(
                f"resolved expiry ({format_rfc3339(dt)}) is not in the future (pass --allow-past-expiry to override)"
            )
        log(f"warning: --expires ({format_rfc3339(dt)}) is in the past")
    elif dt - cur > timedelta(days=WARN_MAX_AGE_DAYS):
        log(f"warning: manifest lifetime ({(dt - cur).days} days) exceeds {WARN_MAX_AGE_DAYS} days; "
            "shorter lifetimes bound replay risk")
    return format_rfc3339(dt)


def validate_public_key_hex(text: str, what: str) -> str:
    raw = _hex_key(text, what)
    if not ed25519.is_valid_public_key(raw):
        raise PackagingError(f"{what} is not a valid Ed25519 public key")
    return raw.hex()


def kind_for(platform: str) -> str:
    return KINDS[platform.split("-", 1)[0]]


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# --- Fragments: one platform's artifact, written by the platform commands ----

def write_fragment(m: Manifest, out: Path, platform: str, artifact: Path) -> Path:
    """Describe artifact (inside out) as this release's update for platform."""
    if not PLATFORM_RE.match(platform):
        raise PackagingError(f"invalid update platform {platform!r}")
    artifact = Path(artifact)
    if artifact.parent.resolve() != out.resolve():
        raise PackagingError(f"internal error: update artifact {artifact} is not in {out}")
    frag = {
        "format": FRAGMENT_FORMAT,
        "id": m.id,
        "version": m.version,
        "platform": platform,
        "kind": kind_for(platform),
        "file": artifact.name,
        "size": artifact.stat().st_size,
        "sha256": sha256_file(artifact),
    }
    path = out / f"update-{platform}.json"
    remove_output(path, out)
    write_text(path, json.dumps(frag, indent=2) + "\n")
    log(f"wrote {path} ({frag['kind']}, {frag['size']} bytes, sha256 {frag['sha256']})")
    return path


def make_app_zip(app: Path, m: Manifest, out: Path) -> Path:
    """Zip the .app the way macOS expects (ditto keeps signatures, symlinks and modes)."""
    z = out / f"{m.executable}-{m.version}-macos-{os.uname().machine}.app.zip"
    remove_output(z, out)
    run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, z])
    return z


def load_fragment(path: Path) -> dict:
    try:
        frag = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise PackagingError(f"update fragment not found: {path}")
    except json.JSONDecodeError as e:
        raise PackagingError(f"{path}: invalid JSON: {e}")
    where = str(path)
    if not isinstance(frag, dict) or frag.get("format") != FRAGMENT_FORMAT:
        raise PackagingError(f"{where}: not a dagda-package update fragment (format 1)")
    for key in ("id", "version", "platform", "kind", "file", "sha256"):
        if not isinstance(frag.get(key), str) or not frag[key]:
            raise PackagingError(f"{where}: \"{key}\" must be a non-empty string")
    if not PLATFORM_RE.match(frag["platform"]) or frag["kind"] != kind_for(frag["platform"]):
        raise PackagingError(f"{where}: platform {frag['platform']!r} and kind {frag['kind']!r} do not match")
    if not isinstance(frag.get("size"), int) or frag["size"] <= 0:
        raise PackagingError(f"{where}: \"size\" must be a positive integer")
    if not HEX64_RE.match(frag["sha256"]):
        raise PackagingError(f"{where}: \"sha256\" must be 64 hex digits")
    if "/" in frag["file"] or "\\" in frag["file"] or frag["file"] in (".", ".."):
        raise PackagingError(f"{where}: \"file\" must be a plain file name")
    artifact = Path(path).parent / frag["file"]
    if not artifact.is_file():
        raise PackagingError(f"{where}: artifact not found beside the fragment: {artifact}")
    if artifact.stat().st_size != frag["size"] or sha256_file(artifact) != frag["sha256"].lower():
        raise PackagingError(f"{where}: {artifact.name} changed after the fragment was written")
    frag["_path"] = artifact
    return frag


# --- The manifest ------------------------------------------------------------

def build_manifest(app_id: str, version: str, fragments: list[dict], notes: str = "",
                   base_url: str | None = None, *, expires: str | None = None,
                   issued: str | None = None, next_key: str | None = None,
                   cancel_next_key: bool = False) -> bytes:
    if not VERSION_RE.match(version):
        raise PackagingError(f"version must be MAJOR.MINOR.PATCH[-PRERELEASE], got {version!r}")
    if len(notes.encode("utf-8")) > MAX_NOTES_BYTES:
        raise PackagingError(f"release notes are {len(notes.encode('utf-8'))} bytes; the limit is {MAX_NOTES_BYTES}")
    if base_url is not None and not base_url.startswith("https://"):
        raise PackagingError(f"--base-url must be https://, got {base_url!r}")
    if not fragments:
        raise PackagingError("give at least one --fragment")
    if next_key is not None and cancel_next_key:
        raise PackagingError("choose at most one of --next-key and --cancel-next-key")
    expires_norm = format_rfc3339(parse_rfc3339(expires, "expires")) if expires is not None else None
    issued_norm = format_rfc3339(parse_rfc3339(issued, "issued")) if issued is not None else None
    next_key_norm = validate_public_key_hex(next_key, "--next-key") if next_key is not None else None
    seen = set()
    artifacts = []
    for f in fragments:
        if f["id"] != app_id:
            raise PackagingError(f"fragment for {f['platform']} is for app {f['id']!r}, not {app_id!r}")
        if f["version"] != version:
            raise PackagingError(f"fragment for {f['platform']} is version {f['version']}, not {version}")
        if f["platform"] in seen:
            raise PackagingError(f"two fragments for {f['platform']}")
        seen.add(f["platform"])
        name = quote(f["file"], safe="")
        url = f"{base_url.rstrip('/')}/{name}" if base_url else name
        artifacts.append({"platform": f["platform"], "kind": f["kind"], "url": url,
                          "size": f["size"], "sha256": f["sha256"].lower()})
    doc: dict = {"format": MANIFEST_FORMAT, "id": app_id, "version": version, "notes": notes}
    if issued_norm is not None:
        doc["issued"] = issued_norm
    if expires_norm is not None:
        doc["expires"] = expires_norm
    if cancel_next_key:
        doc["next_key"] = None
    elif next_key_norm is not None:
        doc["next_key"] = next_key_norm
    doc["artifacts"] = sorted(artifacts, key=lambda a: a["platform"])
    return (json.dumps(doc, indent=2, ensure_ascii=False) + "\n").encode("utf-8")


# --- Keys and signatures -----------------------------------------------------

def _hex_key(text: str, what: str) -> bytes:
    text = text.strip()
    if not HEX64_RE.match(text):
        raise PackagingError(f"{what} must be 64 hex digits")
    return binascii.unhexlify(text)


def read_secret_key(path: Path) -> bytes:
    path = Path(path)
    if not path.is_file():
        raise PackagingError(f"signing key not found: {path}")
    if os.name == "posix" and path.stat().st_mode & (stat.S_IRWXG | stat.S_IRWXO):
        raise PackagingError(f"{path} is readable by other users; chmod 600 it")
    return _hex_key(path.read_text(encoding="ascii"), f"the key in {path}")


def keygen(out_dir: Path) -> tuple[Path, str]:
    """Write a new secret key (hex, mode 600) into out_dir; return it and the public key hex."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    path = out_dir / KEY_FILE_NAME
    if path.exists():
        raise PackagingError(f"{path} exists; refusing to replace a signing key")
    secret = os.urandom(32)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="ascii") as f:
        f.write(secret.hex() + "\n")
    return path, ed25519.public_key(secret).hex()


def _run_sign_command(command_json: str, manifest: Path) -> bytes:
    try:
        argv = json.loads(command_json)
    except json.JSONDecodeError as e:
        raise PackagingError(f"DAGDA_UPDATE_SIGN_COMMAND is not a JSON array: {e}")
    if not isinstance(argv, list) or not argv or not all(isinstance(a, str) for a in argv) \
            or not any("{file}" in a for a in argv):
        raise PackagingError("DAGDA_UPDATE_SIGN_COMMAND must be a JSON array of strings with {file} in one")
    argv = [a.replace("{file}", str(manifest)) for a in argv]
    log("signing the manifest with DAGDA_UPDATE_SIGN_COMMAND")
    proc = subprocess.run(argv, capture_output=True)
    if proc.returncode != 0:
        raise PackagingError(f"DAGDA_UPDATE_SIGN_COMMAND failed ({proc.returncode})")
    out = proc.stdout.strip()
    try:
        sig = base64.b64decode(out, validate=True)
    except binascii.Error:
        sig = b""
    if len(sig) != 64:
        raise PackagingError("DAGDA_UPDATE_SIGN_COMMAND must print the base64 of a 64-byte Ed25519 signature")
    return sig


def sign_manifest(manifest_path: Path, *, key_file: Path | None, public_key_hex: str | None,
                  forbid_public_key_hex: str | None = None) -> bytes:
    """Sign manifest_path and verify the signature; return the .sig file's bytes.

    The key comes from key_file, else DAGDA_UPDATE_KEY (hex), else
    DAGDA_UPDATE_SIGN_COMMAND. A sign command needs public_key_hex, and
    every signature is checked against the public key the app ships.
    """
    data = Path(manifest_path).read_bytes()
    command = env_value("DAGDA_UPDATE_SIGN_COMMAND")
    secret = None
    if key_file:
        secret = read_secret_key(key_file)
    elif env_value("DAGDA_UPDATE_KEY"):
        secret = _hex_key(env_value("DAGDA_UPDATE_KEY") or "", "DAGDA_UPDATE_KEY")
    elif not command:
        raise PackagingError("no signing key: pass --key-file, or set DAGDA_UPDATE_KEY or DAGDA_UPDATE_SIGN_COMMAND")
    if secret is not None:
        derived = ed25519.public_key(secret)
        if public_key_hex and _hex_key(public_key_hex, "--public-key") != derived:
            raise PackagingError("the signing key does not match --public-key")
        if forbid_public_key_hex and derived.hex() == forbid_public_key_hex.lower():
            raise PackagingError("--next-key must differ from the signing public key")
        sig = ed25519.sign(secret, data)
        public = derived
    else:
        if not public_key_hex:
            raise PackagingError("DAGDA_UPDATE_SIGN_COMMAND needs --public-key to check the signature")
        public = _hex_key(public_key_hex, "--public-key")
        if forbid_public_key_hex and public.hex() == forbid_public_key_hex.lower():
            raise PackagingError("--next-key must differ from the signing public key")
        sig = _run_sign_command(command, Path(manifest_path))
    if not ed25519.verify(public, data, sig):
        raise PackagingError("the manifest signature does not verify with the public key")
    log(f"signed with public key {public.hex()}")
    return base64.b64encode(sig) + b"\n"


def publish(app_id: str, version: str, fragment_paths: list[Path], out: Path, *, notes: str = "",
            base_url: str | None = None, key_file: Path | None = None,
            public_key_hex: str | None = None, expires: str | None = None,
            max_age: str | None = None, no_expiry: bool = False,
            allow_past_expiry: bool = False, issued: str | None = None,
            next_key: str | None = None, cancel_next_key: bool = False,
            clock_tolerance: timedelta | None = None,
            now: datetime | None = None) -> dict[str, Path]:
    """Write update.json, update.json.sig and the artifacts into out (claimed with prepare_out)."""
    if next_key is not None and cancel_next_key:
        raise PackagingError("choose at most one of --next-key and --cancel-next-key")
    cur = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    tol = DEFAULT_CLOCK_TOLERANCE if clock_tolerance is None else clock_tolerance
    fragments = [load_fragment(Path(p)) for p in fragment_paths]
    expires_str = resolve_expires(expires=expires, max_age=max_age, no_expiry=no_expiry,
                                  allow_past_expiry=allow_past_expiry, now=cur)
    if issued is not None:
        issued_dt = parse_rfc3339(issued, "--issued")
        if issued_dt > cur + tol:
            raise PackagingError(
                f"--issued ({format_rfc3339(issued_dt)}) is in the future beyond clock tolerance"
            )
        issued_str: str | None = format_rfc3339(issued_dt)
    elif not no_expiry:
        issued_str = format_rfc3339(cur)
    else:
        issued_str = None
    next_key_norm = validate_public_key_hex(next_key, "--next-key") if next_key is not None else None
    data = build_manifest(app_id, version, fragments, notes, base_url,
                          expires=expires_str, issued=issued_str,
                          next_key=next_key_norm, cancel_next_key=cancel_next_key)
    result: dict[str, Path] = {}
    for f in fragments:
        dst = out / f["file"]
        if f["_path"].resolve() != dst.resolve():
            remove_output(dst, out)
            shutil.copyfile(f["_path"], dst)
        result[f["platform"]] = dst
    manifest = out / "update.json"
    remove_output(manifest, out)
    manifest.write_bytes(data)
    sig = sign_manifest(manifest, key_file=key_file, public_key_hex=public_key_hex,
                        forbid_public_key_hex=next_key_norm)
    sig_path = out / "update.json.sig"
    remove_output(sig_path, out)
    sig_path.write_bytes(sig)
    result["manifest"] = manifest
    result["signature"] = sig_path
    extras = []
    if expires_str is not None:
        extras.append(f"expires {expires_str}")
    if cancel_next_key:
        extras.append("next_key null (cancel)")
    elif next_key_norm is not None:
        extras.append(f"next_key {next_key_norm}")
    suffix = f" ({', '.join(extras)})" if extras else ""
    log(f"wrote {manifest} and {sig_path}: {app_id} {version} for "
        f"{', '.join(sorted(f['platform'] for f in fragments))}{suffix}")
    return result


def verify_dir(directory: Path, public_key_hex: str, app_id: str | None = None, *,
               next_key_hex: str | None = None, allow_no_expiry: bool = False,
               clock_tolerance: timedelta | None = None, now: datetime | None = None) -> dict:
    """Check a published directory as an app would: signature, expiry, next_key, and each artifact."""
    directory = Path(directory)
    data = (directory / "update.json").read_bytes()
    try:
        sig = base64.b64decode((directory / "update.json.sig").read_bytes().strip(), validate=True)
    except (FileNotFoundError, binascii.Error):
        raise PackagingError("update.json.sig is missing or not base64")
    primary_key = _hex_key(public_key_hex, "--public-key")
    signing_key = None
    if ed25519.verify(primary_key, data, sig):
        signing_key = primary_key
    elif next_key_hex is not None:
        secondary_key = _hex_key(next_key_hex, "--next-key")
        if ed25519.verify(secondary_key, data, sig):
            signing_key = secondary_key
    if signing_key is None:
        raise PackagingError("update.json's signature does not verify with the public key")
    doc = json.loads(data)
    if doc.get("format") != MANIFEST_FORMAT:
        raise PackagingError("update.json is not format 1")
    if app_id and doc.get("id") != app_id:
        raise PackagingError(f"update.json is for {doc.get('id')!r}, not {app_id!r}")
    tol = DEFAULT_CLOCK_TOLERANCE if clock_tolerance is None else clock_tolerance
    cur = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    if "issued" in doc:
        if not isinstance(doc["issued"], str):
            raise PackagingError('update.json "issued" must be an RFC 3339 timestamp string')
        issued_dt = parse_rfc3339(doc["issued"], 'update.json "issued"')
        if issued_dt > cur + tol:
            raise PackagingError(f'update.json "issued" ({doc["issued"]}) is in the future beyond clock tolerance')
    if "expires" in doc:
        if not isinstance(doc["expires"], str):
            raise PackagingError('update.json "expires" must be an RFC 3339 timestamp string')
        exp_dt = parse_rfc3339(doc["expires"], 'update.json "expires"')
        if cur > exp_dt + tol:
            raise PackagingError(f"update.json expired at {doc['expires']}")
    elif not allow_no_expiry:
        raise PackagingError('update.json has no "expires" timestamp (pass --allow-no-expiry for legacy manifests)')
    if "next_key" in doc:
        if doc["next_key"] is None:
            log("next_key: null (cancel staged key)")
        else:
            if not isinstance(doc["next_key"], str):
                raise PackagingError('update.json "next_key" must be a 64-hex-digit Ed25519 public key or null')
            nk_hex = validate_public_key_hex(doc["next_key"], 'update.json "next_key"')
            if nk_hex == signing_key.hex():
                raise PackagingError('update.json "next_key" must differ from the signing key')
            log(f"next_key: {nk_hex}")
    for a in doc.get("artifacts", []):
        url = a["url"]
        if "://" in url:
            log(f"{a['platform']}: {url} is absolute; not checked locally")
            continue
        path = directory / unquote(url)
        if not path.is_file():
            raise PackagingError(f"{a['platform']}: {path.name} is missing")
        if path.stat().st_size != a["size"] or sha256_file(path) != a["sha256"]:
            raise PackagingError(f"{a['platform']}: {path.name} does not match its size and SHA-256")
        log(f"{a['platform']}: {path.name} verified")
    return doc


def fragment_for_file(m: Manifest, out: Path, platform: str, file: Path) -> Path:
    """update-fragment: copy an artifact built some other way into out and describe it."""
    file = Path(file)
    if not file.is_file():
        raise PackagingError(f"artifact not found: {file}")
    dst = out / file.name
    remove_output(dst, out)
    shutil.copyfile(file, dst)
    if os.name == "posix":
        os.chmod(dst, file.stat().st_mode & 0o777)
    return write_fragment(m, out, platform, dst)
