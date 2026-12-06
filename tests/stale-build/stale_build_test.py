#!/usr/bin/env python3
"""Process acceptance for #167: refuse to drive a build older than its sources.

Uses the real `dagda` CLI (tools/dagda) and a real counter app, built as a
development build (tools/devloop build_command defines). The counter is
copied into a temporary directory whose path contains spaces, an apostrophe
and a dollar sign, and given an
app-owned helper package nested under it (helper/helper.odin, imported by
main.odin), so the checkout is never edited.

Every rebuild in this test is the CLI's own printed `rebuild` command, run
as printed through the local shell (/bin/sh, or cmd.exe on Windows), with
the app stopped first; the test never computes a fingerprint itself.

  bootstrap  A dev build stamped with a fingerprint that matches nothing is
             refused; its printed rebuild command, run in the shell, builds
             a fresh one (on Windows, not while the old one is running).
  fresh      The fresh build is driven normally; its about "build" reports
             the source fingerprint, package directory and Dagda checkout.
  stale      Editing main.odin without rebuilding: inspect and invoke fail
             with Stale_Build, may_have_applied false, exit 1, and the exact
             rebuild command; the counter's value is unchanged.
  override   The same invoke with --allow-stale works and reports "stale".
  content    Reverting the edit makes the build fresh again, and touching
             files without changing them does not make it stale.
  helper     Editing the nested helper package makes it stale before any
             mutation.
  rebuild    That refusal's rebuild command, after stopping the app,
             rebuilds; after a restart the app is fresh and shows the edit.
  ordinary   A counter built without the dev defines is driven with no
             check and reports no build, even with its sources edited.

Usage (from the Dagda checkout):
    SDL_VIDEODRIVER=dummy python3 tests/stale-build/stale_build_test.py
    SDL_VIDEODRIVER=offscreen python3 tests/stale-build/stale_build_test.py
"""

import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WINDOWS = sys.platform == "win32"
TIMEOUT = 20
EXE = ".exe" if WINDOWS else ""
UNMATCHED = "fnv1a64:0000000000000000"
CASES = ["bootstrap", "fresh", "stale", "override", "content", "helper", "rebuild", "ordinary"]

HELPER = """package helper

// App-owned helper package nested under the app (#167 acceptance).
increment_label :: proc() -> string {
\treturn "Increment"
}
"""


def toolchain_odin() -> str:
    lock = json.loads((ROOT / "dagda.lock").read_text())
    plat = {"linux": "linux-amd64", "darwin": "macos-arm64", "win32": "windows-amd64"}[sys.platform]
    version = lock.get("platforms", {}).get(plat, {}).get("version") or lock["odin"]["version"]
    return str(ROOT / ".tools" / f"odin-{version}" / ("odin.exe" if WINDOWS else "odin"))


class Env:
    def __init__(self, tmp: Path):
        self.cli = tmp / f"dagda{EXE}"
        runtime = tmp / "runtime"
        runtime.mkdir(mode=0o700)
        self.env = dict(os.environ, DAGDA_RUNTIME_DIR=str(runtime))
        self.env.setdefault("SDL_AUDIODRIVER", "dummy")
        self.env.pop("DAGDA_ROOT", None)
        subprocess.run([toolchain_odin(), "build", str(ROOT / "tools" / "dagda"),
                        f"-collection:dagda={ROOT}", f"-out:{self.cli}"], check=True)

    def dagda(self, *args, check_exit=None):
        p = subprocess.run([str(self.cli), *args, "--json"], capture_output=True, text=True,
                           env=self.env, timeout=TIMEOUT)
        try:
            out = json.loads(p.stdout)
        except json.JSONDecodeError:
            raise AssertionError(f"dagda {args}: not one JSON object: {p.stdout!r} {p.stderr!r}")
        if check_exit is not None:
            assert p.returncode == check_exit, (args, p.returncode, out)
        return p.returncode, out

    def start(self, exe: Path):
        proc = subprocess.Popen([str(exe), "--driver"], env=self.env,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        code, out = self.dagda("wait", "--pid", str(proc.pid), "--wait", "10", "--allow-stale")
        assert code == 0 and out["ok"], out
        return proc

    @staticmethod
    def stop(proc):
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)


def shell(command: str, cwd: Path) -> int:
    """Runs a printed command line exactly as a person pastes it into the
    local shell: /bin/sh on POSIX, cmd.exe on Windows."""
    return subprocess.run(command, shell=True, cwd=cwd).returncode


def rebuild_stopped(command: str, cwd: Path):
    """Runs the printed rebuild command once the app has exited. Windows can
    keep a terminated process's image locked for a moment, so it gets a few
    tries there; anywhere else the first must succeed."""
    for attempt in range(10 if WINDOWS else 1):
        if shell(command, cwd) == 0:
            return
        time.sleep(1)
    raise AssertionError(f"rebuild failed: {command}")


def expect_stale(env, pid, args, pkg, exe):
    code, out = env.dagda(*args, check_exit=1)
    err = out["error"]
    assert out["ok"] is False and err["code"] == "Stale_Build", out
    assert err["phase"] == "connect" and err["may_have_applied"] is False, err
    assert err["source_dir"] == str(pkg), err
    assert err["source_fingerprint"] not in ("", err["build_fingerprint"]), err
    argv = err["rebuild_argv"]
    # The app reports its executable as the OS resolves it (/private/var on
    # macOS, long names for 8.3 temp paths on Windows): compare files.
    outs = [a[len("-out:"):] for a in argv if a.startswith("-out:")]
    assert len(outs) == 1 and os.path.samefile(outs[0], exe), argv
    assert f"-define:DAGDA_SOURCE_DIR={pkg}" in argv, argv
    assert f"-define:DAGDA_SOURCE_FINGERPRINT={err['source_fingerprint']}" in argv, argv
    if not WINDOWS:
        assert shlex.split(err["rebuild"]) == argv, (err["rebuild"], argv)
    assert "stop the app" in err["hint"] and "--allow-stale" in err["hint"], err
    return err


def value(env, pid):
    code, out = env.dagda("inspect", "--pid", str(pid), "--role", "counter.value", "--allow-stale")
    assert code == 0, out
    return out["result"]["elements"][0]["text"]


def run(tmp: Path, passed: list):
    env = Env(tmp)
    pkg = tmp / "my counter"
    shutil.copytree(ROOT / "examples" / "counter", pkg, ignore=shutil.ignore_patterns("tests", "*.md", "*.json"))
    (pkg / "helper").mkdir()
    helper = pkg / "helper" / "helper.odin"
    helper.write_text(HELPER)
    main = pkg / "main.odin"
    source = main.read_text()
    assert source.count('text = "Increment"') == 1
    source = source.replace('import "dagda:dagda"', 'import "dagda:dagda"\nimport "helper"', 1)
    source = source.replace('text = "Increment"', "text = helper.increment_label()", 1)
    main.write_text(source)
    exe = tmp / "build dir" / f"my counter{EXE}"
    exe.parent.mkdir()

    # bootstrap: a dev build whose fingerprint matches nothing.
    subprocess.run([toolchain_odin(), "build", str(pkg), f"-collection:dagda={ROOT}", f"-out:{exe}",
                    f"-define:DAGDA_SOURCE_FINGERPRINT={UNMATCHED}", f"-define:DAGDA_SOURCE_DIR={pkg}",
                    f"-define:DAGDA_BUILD_ROOT={ROOT}"], check=True)
    proc = env.start(exe)
    try:
        err = expect_stale(env, proc.pid, ("inspect", "--pid", str(proc.pid)), pkg, exe)
        assert err["build_fingerprint"] == UNMATCHED, err
        if WINDOWS:
            assert shell(err["rebuild"], tmp) != 0, "Windows replaced a running executable"
    finally:
        env.stop(proc)
    rebuild_stopped(err["rebuild"], tmp)
    fp = err["source_fingerprint"]
    passed.append("bootstrap")

    proc = env.start(exe)
    try:
        pid = str(proc.pid)
        # fresh
        code, out = env.dagda("inspect", "--pid", pid, check_exit=0)
        assert "stale" not in out, out
        assert out["app"].get("build") == {"fingerprint": fp, "source_dir": str(pkg), "dagda_root": str(ROOT)}, out["app"]
        env.dagda("invoke", "--pid", pid, "--role", "counter.increment", check_exit=0)
        assert value(env, pid) == "1"
        passed.append("fresh")

        # stale: edit without rebuilding.
        main.write_text(source + "\n// edited without rebuilding\n")
        expect_stale(env, pid, ("inspect", "--pid", pid), pkg, exe)
        err = expect_stale(env, pid, ("invoke", "--pid", pid, "--role", "counter.increment"), pkg, exe)
        assert err["build_fingerprint"] == fp, err
        assert value(env, pid) == "1", "a refused invoke must not apply"
        passed.append("stale")

        # override
        code, out = env.dagda("invoke", "--pid", pid, "--role", "counter.increment", "--allow-stale", check_exit=0)
        assert out["stale"] == {"build_fingerprint": fp, "source_fingerprint": err["source_fingerprint"],
                                "source_dir": str(pkg)}, out
        assert value(env, pid) == "2"
        passed.append("override")

        # content, not mtime
        main.write_text(source)
        env.dagda("inspect", "--pid", pid, check_exit=0)
        later = time.time() + 120
        os.utime(main, (later, later))
        os.utime(helper, (later, later))
        env.dagda("inspect", "--pid", pid, check_exit=0)
        passed.append("content")

        # helper: the nested app-owned package counts, before any mutation.
        helper.write_text(HELPER.replace('"Increment"', '"Add one"'))
        err = expect_stale(env, pid, ("invoke", "--pid", pid, "--role", "counter.increment"), pkg, exe)
        assert value(env, pid) == "2", "a refused invoke must not apply"
        passed.append("helper")
    finally:
        env.stop(proc)

    # rebuild: as printed, after stopping the app; fresh after restart.
    rebuild_stopped(err["rebuild"], tmp)
    proc = env.start(exe)
    try:
        pid = str(proc.pid)
        code, out = env.dagda("inspect", "--pid", pid, check_exit=0)
        assert "stale" not in out, out
        assert out["app"]["build"]["fingerprint"] == err["source_fingerprint"], out["app"]
        assert value(env, pid) == "0"
        env.dagda("inspect", "--pid", pid, "--text", "Add one", check_exit=0)
        passed.append("rebuild")
    finally:
        env.stop(proc)

    # ordinary: no dev defines, never checked.
    plain = tmp / "build dir" / f"plain{EXE}"
    subprocess.run([toolchain_odin(), "build", str(pkg), f"-collection:dagda={ROOT}", f"-out:{plain}"], check=True)
    main.write_text(source + "\n// another edit\n")
    proc = env.start(plain)
    try:
        pid = str(proc.pid)
        code, out = env.dagda("inspect", "--pid", pid, check_exit=0)
        assert "build" not in out["app"] and "stale" not in out, out
        env.dagda("invoke", "--pid", pid, "--role", "counter.increment", check_exit=0)
        assert value(env, pid) == "1"
        passed.append("ordinary")
    finally:
        env.stop(proc)


def main():
    driver = os.environ.get("SDL_VIDEODRIVER", "default")
    # Spaces, an apostrophe and a dollar sign: the printed command must quote
    # them for the local shell, or running it as printed fails.
    tmp = Path(tempfile.mkdtemp(prefix="stale build 167 it's $HOME "))
    passed = []
    try:
        run(tmp, passed)
    finally:
        missing = [c for c in CASES if c not in passed]
        print(f"{driver}: {len(passed)}/{len(CASES)} passed: {' '.join(passed)}"
              + (f"; failed at {missing[0]}" if missing else ""))
        shutil.rmtree(tmp, ignore_errors=True)
    return 0 if passed == CASES else 1


if __name__ == "__main__":
    sys.exit(main())
