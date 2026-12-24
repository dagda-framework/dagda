#!/usr/bin/env python3
"""Keeps the dagda/ test suites out of app builds (#260).

1. Every dagda/**/*_test.odin starts with the `#+test` file directive, which
   makes the compiler include the file only in `odin test` builds.
2. A probe proves the compiler honours it, in a scratch copy of the tree:
   a guarded file with a type error in package dagda and in dagda/sdlhost
   leaves an app check (examples/counter) clean, while `odin test` of the
   package reports the error; the same file without the directive breaks the
   app check, so the probe can tell the difference.

    python3 tests/test-guards/check_test_guards.py
"""

import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PROBES = {"dagda": "dagda", "dagda/sdlhost": "sdlhost"}
APP = "examples/counter"


def odin_path() -> Path:
    lock = json.loads((ROOT / "dagda.lock").read_text())
    key = {"Linux": "linux-amd64", "Darwin": "macos-arm64", "Windows": "windows-amd64"}[platform.system()]
    entry = lock["platforms"][key]
    path = ROOT / ".tools" / f"odin-{entry['version']}" / ("odin.exe" if os.name == "nt" else "odin")
    if not path.exists():
        sys.exit(f"{path} is missing: run scripts/setup-odin.sh first")
    return path


def unguarded() -> list[str]:
    bad = []
    for path in sorted((ROOT / "dagda").rglob("*_test.odin")):
        first = path.read_text(encoding="utf-8").splitlines()[:1]
        if first != ["#+test"]:
            bad.append(str(path.relative_to(ROOT)))
    return bad


def compile_(odin: Path, tree: Path, *args: str) -> tuple[int, str]:
    done = subprocess.run([str(odin), *args, "-collection:dagda=."], cwd=tree, capture_output=True, text=True)
    return done.returncode, done.stdout + done.stderr


def main() -> int:
    files = sorted((ROOT / "dagda").rglob("*_test.odin"))
    bad = unguarded()
    if bad:
        print("These test files do not start with #+test, so every app build compiles them:")
        print("\n".join(f"  {b}" for b in bad))
        return 1
    print(f"ok: all {len(files)} dagda/ test files start with #+test")

    odin = odin_path()
    failures = []
    with tempfile.TemporaryDirectory(prefix="dagda-test-guards-") as tmp:
        tree = Path(tmp) / "tree"
        # assets/fonts: the bundled UI font every app compiles in.
        listed = subprocess.run(["git", "ls-files", "-z", "dagda", "assets/fonts", "examples/counter", "dagda.lock"],
                                cwd=ROOT, check=True, capture_output=True).stdout.split(b"\0")
        for rel in filter(None, listed):
            src = ROOT / rel.decode()
            dst = tree / rel.decode()
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
        imgdec_src = ROOT / ".tools" / "imgdec"
        if imgdec_src.is_dir():
            imgdec_dst = tree / ".tools" / "imgdec"
            imgdec_dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copytree(imgdec_src, imgdec_dst)
        for pkg, name in PROBES.items():
            probe = tree / pkg / "zz_guard_probe_test.odin"
            body = f"package {name}\n\nguard_probe_{name} :: proc() {{ x: int = \"guard probe\"; _ = x }}\n"
            probe.write_text("#+test\n" + body)
            code, out = compile_(odin, tree, "check", APP)
            if code != 0 or "guard probe" in out:
                failures.append(f"{pkg}: a #+test file reached the app check:\n{out}")
            code, out = compile_(odin, tree, "test", pkg)
            if code == 0 or "zz_guard_probe_test.odin" not in out:
                failures.append(f"{pkg}: odin test did not compile the #+test file:\n{out}")
            probe.write_text(body)
            code, out = compile_(odin, tree, "check", APP)
            if code == 0 or "zz_guard_probe_test.odin" not in out:
                failures.append(f"{pkg}: the unguarded control did not break the app check, so the probe proves nothing:\n{out}")
            probe.unlink()
            if not failures:
                print(f"ok: {pkg}: #+test files are left out of {APP} and compiled by odin test")
    for f in failures:
        print("FAIL", f)
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
