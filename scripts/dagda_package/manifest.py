"""The app manifest: one JSON file an app author keeps beside their app.

See docs/packaging.md for every field. Paths in the manifest are
relative to the manifest file.
"""
from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from pathlib import Path

from .icons import png_size
from .util import PackagingError

ID_RE = re.compile(r"^[A-Za-z][A-Za-z0-9-]*(\.[A-Za-z0-9-]+)+$")
EXE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
VERSION_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$")
GUID_RE = re.compile(r"^\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}$")
MIME_RE = re.compile(r"^[a-z]+/[A-Za-z0-9.+-]+$")
EXT_RE = re.compile(r"^[A-Za-z0-9]+$")
SCHEME_RE = re.compile(r"^[a-z][a-z0-9+.-]+$")


@dataclass
class DocumentType:
    name: str
    mime: str
    extensions: list[str]
    uti: str
    # True: offer the app in "Open with" for this type without making it the
    # default (another app usually owns it). See docs/packaging.md.
    open_with_only: bool = False


@dataclass
class URLScheme:
    scheme: str
    name: str


@dataclass
class Manifest:
    path: Path
    id: str
    name: str
    executable: str
    version: str
    publisher: str
    summary: str
    icons: dict[int, Path]
    categories: list[str] = field(default_factory=list)
    document_types: list[DocumentType] = field(default_factory=list)
    url_schemes: list[URLScheme] = field(default_factory=list)
    windows_app_id: str = ""
    macos_minimum_system_version: str = "13.0"
    macos_category: str = "public.app-category.productivity"
    opens_files: bool = False
    linux_fonts: list[str] = field(default_factory=lambda: ["auto"])
    notices: list = field(default_factory=list)

    @property
    def numeric_version(self) -> tuple[int, int, int]:
        m = VERSION_RE.match(self.version)
        assert m
        return int(m.group(1)), int(m.group(2)), int(m.group(3))

    @property
    def dotted_numeric_version(self) -> str:
        return ".".join(str(n) for n in self.numeric_version)

    def largest_icon(self) -> Path:
        return self.icons[max(self.icons)]


def _req(data: dict, key: str, where: str) -> str:
    v = data.get(key)
    if not isinstance(v, str) or not v.strip():
        raise PackagingError(f"{where}: \"{key}\" must be a non-empty string")
    return v


def load(path: str | Path, version_override: str | None = None) -> Manifest:
    path = Path(path).resolve()
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise PackagingError(f"manifest not found: {path}")
    except json.JSONDecodeError as e:
        raise PackagingError(f"{path}: invalid JSON: {e}")
    if not isinstance(data, dict):
        raise PackagingError(f"{path}: the manifest must be a JSON object")
    where = str(path)
    known = {"id", "name", "executable", "version", "publisher", "summary", "icons",
             "categories", "document_types", "url_schemes", "opens_files", "windows", "macos", "linux", "notices", "$comment"}
    unknown = sorted(set(data) - known)
    if unknown:
        raise PackagingError(f"{where}: unknown field(s): {', '.join(unknown)}")

    app_id = _req(data, "id", where)
    if not ID_RE.match(app_id):
        raise PackagingError(f"{where}: \"id\" must be reverse-DNS like dev.example.MyApp, got {app_id!r}")
    exe = _req(data, "executable", where)
    if not EXE_RE.match(exe):
        raise PackagingError(f"{where}: \"executable\" must be a plain file name without extension, got {exe!r}")
    version = version_override or _req(data, "version", where)
    if not VERSION_RE.match(version):
        raise PackagingError(f"{where}: version must be MAJOR.MINOR.PATCH[-PRERELEASE], got {version!r}")

    icons: dict[int, Path] = {}
    raw_icons = data.get("icons")
    if not isinstance(raw_icons, list) or not raw_icons:
        raise PackagingError(f"{where}: \"icons\" must list at least one square PNG")
    for rel in raw_icons:
        p = (path.parent / rel).resolve()
        if not p.is_file():
            raise PackagingError(f"{where}: icon not found: {p}")
        w, h = png_size(p)
        if w != h:
            raise PackagingError(f"{where}: icon {p} is {w}x{h}; icons must be square")
        if w not in (16, 32, 48, 64, 128, 256, 512, 1024):
            raise PackagingError(f"{where}: icon {p} is {w}px; use 16, 32, 48, 64, 128, 256, 512 or 1024")
        icons[w] = p
    if max(icons) < 256:
        raise PackagingError(f"{where}: include at least one icon of 256px or larger")

    docs = []
    for i, d in enumerate(data.get("document_types", [])):
        dw = f"{where}: document_types[{i}]"
        if not isinstance(d, dict):
            raise PackagingError(f"{dw}: must be an object with \"name\", \"mime\", \"extensions\" and \"uti\"")
        extra_keys = sorted(set(d) - {"name", "mime", "extensions", "uti", "open_with_only", "$comment"})
        if extra_keys:
            raise PackagingError(f"{dw}: unknown field(s): {', '.join(extra_keys)}")
        open_with_only = d.get("open_with_only", False)
        if not isinstance(open_with_only, bool):
            raise PackagingError(f"{dw}: \"open_with_only\" must be true or false")
        mime = _req(d, "mime", dw)
        if not MIME_RE.match(mime):
            raise PackagingError(f"{dw}: invalid MIME type {mime!r}")
        exts = d.get("extensions")
        if not isinstance(exts, list) or not exts or not all(isinstance(e, str) and EXT_RE.match(e) for e in exts):
            raise PackagingError(f"{dw}: \"extensions\" must list extensions without dots")
        uti = _req(d, "uti", dw)
        if not ID_RE.match(uti):
            raise PackagingError(f"{dw}: \"uti\" must be reverse-DNS, got {uti!r}")
        docs.append(DocumentType(name=_req(d, "name", dw), mime=mime, extensions=exts, uti=uti,
                                 open_with_only=open_with_only))

    app_name = _req(data, "name", where)
    schemes: list[URLScheme] = []
    seen_schemes: set[str] = set()
    raw_schemes = data.get("url_schemes", [])
    if not isinstance(raw_schemes, list):
        raise PackagingError(f"{where}: \"url_schemes\" must be a list of scheme names or {{\"scheme\", \"name\"}} objects")
    for i, raw_u in enumerate(raw_schemes):
        uw = f"{where}: url_schemes[{i}]"
        if isinstance(raw_u, str):
            scheme = raw_u
            uname = f"{app_name} URL"
        elif isinstance(raw_u, dict):
            extra_keys = sorted(set(raw_u) - {"scheme", "name"})
            if extra_keys:
                raise PackagingError(f"{uw}: unknown field(s): {', '.join(extra_keys)}")
            scheme = _req(raw_u, "scheme", uw)
            uname = _req(raw_u, "name", uw) if "name" in raw_u else f"{app_name} URL"
        else:
            raise PackagingError(f"{uw}: must be a scheme string or an object with \"scheme\" (and optional \"name\")")
        if not SCHEME_RE.match(scheme):
            raise PackagingError(
                f"{uw}: invalid URL scheme {scheme!r}; use at least 2 lowercase RFC 3986 characters "
                "(e.g. 'myapp' or 'my-app')")
        if scheme in seen_schemes:
            raise PackagingError(f"{uw}: duplicate URL scheme {scheme!r}")
        seen_schemes.add(scheme)
        schemes.append(URLScheme(scheme=scheme, name=uname))

    win = data.get("windows", {})
    mac = data.get("macos", {})
    lin = data.get("linux", {})
    app_guid = win.get("app_id", "")
    if not GUID_RE.match(app_guid):
        raise PackagingError(
            f"{where}: windows.app_id must be a GUID in braces, generated once and never changed "
            "(it is how Windows recognises an upgrade): python3 -c \"import uuid; print('{%s}' % str(uuid.uuid4()).upper())\"")
    fonts = lin.get("fonts", ["auto"])
    if not isinstance(fonts, list) or not all(isinstance(f, str) for f in fonts):
        raise PackagingError(f"{where}: linux.fonts must be a list of paths, \"auto\" or empty")

    from .notices import Notice
    notices = []
    raw_notices = data.get("notices", [])
    if not isinstance(raw_notices, list):
        raise PackagingError(f"{where}: \"notices\" must be a list of {{\"component\", \"file\"}} objects")
    for i, n in enumerate(raw_notices):
        nw = f"{where}: notices[{i}]"
        if not isinstance(n, dict) or set(n) - {"component", "file"}:
            raise PackagingError(f"{nw}: must be an object with \"component\" and \"file\"")
        nf = (path.parent / _req(n, "file", nw)).resolve()
        if not nf.is_file():
            raise PackagingError(f"{nw}: license file not found: {nf}")
        notices.append(Notice(_req(n, "component", nw), nf))

    return Manifest(
        path=path,
        id=app_id,
        name=app_name,
        executable=exe,
        version=version,
        publisher=_req(data, "publisher", where),
        summary=_req(data, "summary", where),
        icons=dict(sorted(icons.items())),
        categories=list(data.get("categories", [])),
        document_types=docs,
        url_schemes=schemes,
        windows_app_id=app_guid.upper(),
        macos_minimum_system_version=mac.get("minimum_system_version", "13.0"),
        macos_category=mac.get("category", "public.app-category.productivity"),
        opens_files=bool(data.get("opens_files", False)),
        linux_fonts=[str((path.parent / f).resolve()) if f != "auto" else f for f in fonts],
        notices=notices,
    )
