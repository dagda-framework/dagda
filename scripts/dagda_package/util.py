"""Shared helpers: logging, subprocess with redaction, file copies."""
from __future__ import annotations

import os
import shutil
import stat
import subprocess
import sys
from pathlib import Path
from typing import Iterable, Sequence


class PackagingError(Exception):
    """A packaging step failed with a message meant for the app author."""


def log(msg: str) -> None:
    print(f"dagda-package: {msg}", flush=True)


def _redact(arg: str, secrets: Iterable[str]) -> str:
    for s in secrets:
        if s and s in arg:
            arg = arg.replace(s, "***")
    return arg


def run(
    cmd: Sequence[str | os.PathLike],
    *,
    secrets: Iterable[str] = (),
    cwd: str | os.PathLike | None = None,
    env: dict | None = None,
    capture: bool = False,
    check: bool = True,
    quiet: bool = False,
) -> subprocess.CompletedProcess:
    """Run a command, logging it with every secret value replaced by ***.

    Output is captured when `capture` is set; otherwise it streams. On
    failure the error repeats the redacted command, never a secret.
    """
    secrets = [s for s in secrets if s]
    argv = [str(c) for c in cmd]
    shown = " ".join(_redact(a, secrets) for a in argv)
    if not quiet:
        log(f"$ {shown}")
    proc = subprocess.run(argv, cwd=cwd, env=env, text=True,
                          capture_output=capture)
    if check and proc.returncode != 0:
        detail = ""
        if capture:
            detail = _redact((proc.stdout or "") + (proc.stderr or ""), secrets).strip()
            if detail:
                detail = "\n" + detail
        raise PackagingError(f"command failed ({proc.returncode}): {shown}{detail}")
    return proc


def copy_file(src: Path, dst: Path, mode: int | None = None) -> Path:
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)
    if mode is None:
        mode = 0o755 if os.access(src, os.X_OK) else 0o644
    os.chmod(dst, mode)
    return dst


def make_writable(path: Path) -> None:
    os.chmod(path, os.stat(path).st_mode | stat.S_IWUSR)


def write_text(path: Path, text: str, mode: int = 0o644) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    # open(newline=) rather than Path.write_text(newline=), which needs
    # Python 3.10; macOS ships 3.9 as /usr/bin/python3.
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    os.chmod(path, mode)
    return path


OUT_MARKER = ".dagda-package-out"


def prepare_out(out: Path) -> Path:
    """Claim the output directory. Cleanup is confined to directories we created.

    A new or empty directory gets a marker file; an existing non-empty
    directory without the marker is refused, so a mistaken --out (the
    repository root, $HOME, /) is never cleaned up.
    """
    out = Path(os.path.abspath(out))
    if out.is_symlink():
        raise PackagingError(f"refusing to use {out} as output: it is a symbolic link")
    if out.exists() and not out.is_dir():
        raise PackagingError(f"refusing to use {out} as output: it is not a directory")
    marker = out / OUT_MARKER
    if out.is_dir() and any(out.iterdir()) and not marker.is_file():
        raise PackagingError(f"refusing to write into {out}: it is not empty and was not created by "
                             "dagda-package; choose a new --out directory")
    out.mkdir(parents=True, exist_ok=True)
    marker.write_text("Output directory of dagda-package. Paths inside may be replaced on the next run.\n")
    return out


def _owned(path: Path, out: Path) -> Path:
    path = Path(os.path.abspath(path))
    if not (out / OUT_MARKER).is_file():
        raise PackagingError(f"internal error: {out} was not prepared with prepare_out")
    if path == out or out not in path.parents:
        raise PackagingError(f"refusing to replace {path}: it is outside the output directory {out}")
    for parent in [path, *path.parents]:
        if parent == out:
            break
        if parent.is_symlink():
            raise PackagingError(f"refusing to replace {path}: {parent} is a symbolic link")
    return path


def fresh_dir(path: Path, out: Path) -> Path:
    """Empty (or create) a staging directory inside the claimed output directory."""
    path = _owned(path, out)
    if path.exists():
        shutil.rmtree(path)
    path.mkdir(parents=True)
    return path


def remove_output(path: Path, out: Path) -> None:
    """Remove a previous output file or directory inside the claimed output directory."""
    path = _owned(path, out)
    if path.is_dir():
        shutil.rmtree(path)
    elif path.exists():
        path.unlink()


def env_value(name: str) -> str | None:
    """Return a non-empty environment value, or None. Never logs it."""
    v = os.environ.get(name)
    return v if v else None


def host_os() -> str:
    if sys.platform.startswith("linux"):
        return "linux"
    if sys.platform == "darwin":
        return "macos"
    if os.name == "nt":
        return "windows"
    return sys.platform
