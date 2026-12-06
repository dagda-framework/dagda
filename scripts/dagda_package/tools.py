"""Pinned third-party packaging tools, downloaded on demand and verified.

The checksums equal the SHA-256 digests GitHub publishes for each
release asset. Bumping a tool means updating the URL and checksum
together, in one reviewed change.
"""
from __future__ import annotations

import hashlib
import os
import tempfile
import urllib.request
from pathlib import Path

from .util import PackagingError, log

APPIMAGE_TOOLS = {
    "appimagetool": {
        "version": "1.9.1",
        "url": "https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-x86_64.AppImage",
        "sha256": "ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0",
    },
    "runtime": {
        "version": "20251108",
        "url": "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64",
        "sha256": "2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d",
    },
}

DEFAULT_TOOLS_DIR = Path(__file__).resolve().parents[2] / ".tools" / "appimage"


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def appimage_tools(tools_dir: Path | None = None) -> tuple[Path, Path]:
    """Return (appimagetool, runtime), downloading and verifying them if needed."""
    d = Path(tools_dir or DEFAULT_TOOLS_DIR)
    d.mkdir(parents=True, exist_ok=True)
    paths = {}
    for name, pin in APPIMAGE_TOOLS.items():
        dest = d / f"{name}-{pin['version']}"
        if dest.is_file() and _sha256(dest) == pin["sha256"]:
            paths[name] = dest
            continue
        log(f"downloading {name} {pin['version']} from {pin['url']}")
        fd, tmp = tempfile.mkstemp(dir=d, prefix=f".{name}.")
        os.close(fd)
        try:
            with urllib.request.urlopen(pin["url"], timeout=120) as r, open(tmp, "wb") as f:
                while True:
                    chunk = r.read(1 << 20)
                    if not chunk:
                        break
                    f.write(chunk)
            got = _sha256(Path(tmp))
            if got != pin["sha256"]:
                raise PackagingError(f"{name} checksum mismatch: expected {pin['sha256']}, got {got}")
            os.chmod(tmp, 0o755)
            os.replace(tmp, dest)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
        paths[name] = dest
    return paths["appimagetool"], paths["runtime"]
