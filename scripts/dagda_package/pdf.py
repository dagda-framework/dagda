"""Optional PDF renderer bundling (`--with-pdf`) for dagda-package (#521).

When `--with-pdf` is passed, bundles:
  - the `dagda-pdf-render` (.exe on Windows) out-of-process helper next to the
    app executable;
  - the pinned PDFium shared library from `.tools/pdfium-<version>/` (version
    read from `dagda-pdf.lock`) beside the helper;
  - every notice file in `LICENSES/pdfium/` (never included without
    `--with-pdf`).
"""
from __future__ import annotations

import json
import os
from pathlib import Path

from .notices import Notice, REPO, _slug
from .util import PackagingError, copy_file, run

TARGET_LOCK_KEYS = {
    "linux": "linux-amd64",
    "macos": "macos-arm64",
    "windows": "windows-amd64",
}

TARGET_LIB_REL = {
    "linux": Path("lib") / "libpdfium.so",
    "macos": Path("lib") / "libpdfium.dylib",
    "windows": Path("bin") / "pdfium.dll",
}

TARGET_HELPER_NAME = {
    "linux": "dagda-pdf-render",
    "macos": "dagda-pdf-render",
    "windows": "dagda-pdf-render.exe",
}


def helper_name(target: str) -> str:
    return TARGET_HELPER_NAME[target]


def pdfium_version(target: str, repo: Path = REPO) -> str:
    lock_path = repo / "dagda-pdf.lock"
    key = TARGET_LOCK_KEYS.get(target)
    if key is None:
        raise PackagingError(f"unsupported --with-pdf target: {target}")
    try:
        data = json.loads(lock_path.read_text(encoding="utf-8"))
        version = data["platforms"][key]["version"]
    except (OSError, KeyError, ValueError, TypeError) as e:
        raise PackagingError(f"cannot read the pinned PDFium version for {key} from {lock_path}: {e}")
    if not isinstance(version, str) or not version:
        raise PackagingError(f"empty PDFium version for {key} in {lock_path}")
    return version


def pdfium_library_path(target: str, repo: Path = REPO, pdfium_dir: Path | None = None) -> Path:
    rel = TARGET_LIB_REL.get(target)
    if rel is None:
        raise PackagingError(f"unsupported --with-pdf target: {target}")
    base = pdfium_dir if pdfium_dir is not None else (repo / ".tools" / f"pdfium-{pdfium_version(target, repo)}")
    lib = base / rel
    if not lib.is_file():
        setup = "scripts/setup-pdfium.ps1" if target == "windows" else "scripts/setup-pdfium.sh"
        raise PackagingError(
            f"pinned PDFium library not found at {lib}: run {setup} first (or pass --pdfium-dir)"
        )
    return lib


def pdfium_notices(repo: Path = REPO) -> list[Notice]:
    lic_dir = repo / "LICENSES" / "pdfium"
    if not lic_dir.is_dir():
        raise PackagingError(f"PDFium license directory not found: {lic_dir}")
    found = [
        Notice(f"PDFium ({f.stem})", f)
        for f in sorted(lic_dir.iterdir())
        if f.is_file() and not f.name.startswith(".")
    ]
    if not found:
        raise PackagingError(f"no PDFium notice files found in {lic_dir}")
    return found


def add_pdf_notices(lines: list[str], licenses_dir: Path, rel_prefix: str, repo: Path = REPO) -> None:
    """Copy `LICENSES/pdfium/*` into `licenses_dir` and list them in THIRD-PARTY.txt."""
    found = pdfium_notices(repo)
    names = [f"pdfium-{i:02d}--{_slug(n.component)}--{n.file.name}" for i, n in enumerate(found, 1)]
    taken = {p.name.lower(): p.name for p in licenses_dir.iterdir()} if licenses_dir.is_dir() else {}
    for n, name in zip(found, names):
        key = name.lower()
        if key in taken:
            raise PackagingError(
                f"notice file name {name!r} for {n.component} collides with {taken[key]!r} "
                f"in {licenses_dir}; nothing was overwritten"
            )
        taken[key] = name
    lines += ["", "Bundled PDF renderer (dagda-pdf-render, PDFium):", ""]
    for n, name in zip(found, names):
        copy_file(n.file, licenses_dir / name, 0o644)
        lines.append(n.component)
        lines.append(f"    license: {rel_prefix}{name}")


def _odin_build_cmd(repo: Path, src: Path, out: Path, *extra: str) -> list[str]:
    if os.name == "nt":
        try:
            version = json.loads((repo / "dagda.lock").read_text(encoding="utf-8"))["odin"]["version"]
        except (OSError, ValueError, KeyError) as e:
            raise PackagingError(f"cannot read the pinned Odin version from {repo / 'dagda.lock'}: {e}")
        odin = repo / ".tools" / f"odin-{version}" / "odin.exe"
        if not odin.is_file():
            raise PackagingError(f"pinned Odin is missing at {odin}; run scripts/setup-odin.ps1")
    else:
        odin = repo / "scripts" / "odin.sh"
    return [str(odin), "build", str(src), f"-collection:dagda={repo}", *extra, f"-out:{out}"]


def resolve_pdf_helper(
    target: str,
    out_exe: Path,
    *,
    pdf_helper: Path | None = None,
    repo: Path = REPO,
) -> Path:
    """Return a prebuilt `--pdf-helper` or build `tools/dagda-pdf-render`."""
    if pdf_helper is not None:
        if not pdf_helper.is_file():
            raise PackagingError(f"PDF helper not found: {pdf_helper}")
        return pdf_helper

    src = repo / "tools" / "dagda-pdf-render"
    if not src.is_dir():
        raise PackagingError(
            f"PDF helper source not found at {src}; build or supply one with --pdf-helper"
        )
    out_exe.parent.mkdir(parents=True, exist_ok=True)
    extra = ["-o:speed"]
    if target == "linux":
        extra.append("-extra-linker-flags:-Wl,-rpath,$ORIGIN")
    elif target == "macos":
        extra.append("-extra-linker-flags:-Wl,-rpath,@executable_path")
    run(_odin_build_cmd(repo, src, out_exe, *extra))
    if not out_exe.is_file():
        raise PackagingError(f"failed to build PDF helper at {out_exe}")
    return out_exe
