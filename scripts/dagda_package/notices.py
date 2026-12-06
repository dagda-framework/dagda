"""Notices for code compiled into the app executable.

Bundled shared libraries get their notices from the system that supplied
them (dpkg/pacman/rpm, Homebrew, vcpkg). Code linked statically into the
executable has no such owner, so its notices come from here:

  - Dagda itself (Apache-2.0, LICENSE at the repository root);
  - the Odin core, base and runtime packages, from the pinned compiler's
    LICENSE (.tools/odin-<version>/LICENSE, version from dagda.lock);
  - every file in the repository's LICENSES/ directory: notices for code or
    data Dagda compiles into every app (for example Unicode data tables or
    an Odin vendor library the host links);
  - the manifest's own "notices" list, for what the app adds itself.

A missing notice is an error, not a warning: a package without them is not
fit to distribute.
"""
from __future__ import annotations

import json
from dataclasses import dataclass
from pathlib import Path

from .util import PackagingError

REPO = Path(__file__).resolve().parents[2]


@dataclass(frozen=True)
class Notice:
    component: str
    file: Path


def odin_license(repo: Path = REPO) -> Path:
    try:
        version = json.loads((repo / "dagda.lock").read_text(encoding="utf-8"))["odin"]["version"]
    except (OSError, KeyError, ValueError) as e:
        raise PackagingError(f"cannot read the pinned Odin version from {repo / 'dagda.lock'}: {e}")
    lic = repo / ".tools" / f"odin-{version}" / "LICENSE"
    if not lic.is_file():
        raise PackagingError(f"{lic} not found: install the pinned compiler first (scripts/setup-odin.sh "
                             "or scripts/setup-odin.ps1); its LICENSE covers the Odin packages compiled into the app")
    return lic


def static_notices(app_notices: list[Notice], repo: Path = REPO) -> list[Notice]:
    found = [Notice("Dagda", repo / "LICENSE"),
             Notice("Odin core, base and runtime packages", odin_license(repo))]
    lic_dir = repo / "LICENSES"
    if lic_dir.is_dir():
        for f in sorted(lic_dir.iterdir()):
            if f.is_file() and not f.name.startswith("."):
                found.append(Notice(f.stem, f))
    found += app_notices
    for n in found:
        if not n.file.is_file():
            raise PackagingError(f"notice for {n.component} not found: {n.file}")
    return found


def static_notice_names(found: list[Notice]) -> list[str]:
    """Deterministic, unique file names: an ordinal keeps two notices apart even when
    their components and file names match, or differ only in case (Windows, macOS)."""
    return [f"static-{i:02d}--{_slug(n.component)}--{n.file.name}" for i, n in enumerate(found, 1)]


def add_static_notices(lines: list[str], m, licenses_dir: Path, rel_prefix: str, exe_name: str,
                       repo: Path = REPO) -> None:
    """Copy the static notices into licenses_dir and describe them in THIRD-PARTY lines.

    Every destination is checked before anything is copied: a name that matches,
    ignoring case, another notice or a license file already in licenses_dir is an
    error, never an overwrite.
    """
    from .util import copy_file
    found = static_notices(m.notices, repo)
    names = static_notice_names(found)
    taken = {p.name.lower(): p.name for p in licenses_dir.iterdir()} if licenses_dir.is_dir() else {}
    for n, name in zip(found, names):
        key = name.lower()
        if key in taken:
            raise PackagingError(f"notice file name {name!r} for {n.component} collides with {taken[key]!r} "
                                 f"in {licenses_dir}; nothing was overwritten")
        taken[key] = name
    lines += ["", f"Compiled into {exe_name}:", ""]
    for n, name in zip(found, names):
        copy_file(n.file, licenses_dir / name, 0o644)
        lines.append(n.component)
        lines.append(f"    license: {rel_prefix}{name}")


def _slug(s: str) -> str:
    return "".join(c if c.isalnum() else "-" for c in s).strip("-")
