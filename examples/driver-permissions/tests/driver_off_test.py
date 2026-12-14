#!/usr/bin/env python3
"""Acceptance test for #354: -define:DAGDA_DRIVER=false leaves the driver out.

Checks:
  1. A build with -define:DAGDA_DRIVER=false refuses --driver, --socket,
     --control-stdin, and --auth-token-file with a clear error message, exits
     non-zero, and creates no socket or registry entry.
  2. Multi-window (examples/multiwindow) and split-arg (examples/app-args)
     builds with -define:DAGDA_DRIVER=false also refuse those flags (while
     app-args still forwards arguments after `--` and headless --snap works).
  3. The -define:DAGDA_DRIVER=false binary contains none of the driver socket
     server, registry, or control-stdin code strings that appear in the normal
     build.
  4. The normal build (no define) is unchanged: --socket and --driver open a
     working socket and --snap output is byte-identical between normal and
     DAGDA_DRIVER=false builds.
"""

import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(
    ROOT / "scripts" / ("odin.ps1" if os.name == "nt" else "odin.sh")
)
EXE_SUFFIX = ".exe" if os.name == "nt" else ""


def build(pkg: str, out: pathlib.Path, extra_flags: list[str] | None = None) -> None:
    cmd = [ODIN, "build", pkg, "-collection:dagda=.", f"-out:{out}"]
    if extra_flags:
        cmd.extend(extra_flags)
    subprocess.check_call(cmd, cwd=ROOT)


def expect_refused(
    binary: pathlib.Path,
    args: list[str],
    expected_flag: str,
    env: dict[str, str],
) -> None:
    res = subprocess.run(
        [str(binary), *args],
        capture_output=True,
        text=True,
        env=env,
        timeout=10,
        check=False,
    )
    assert res.returncode != 0, f"{binary.name} {args}: expected non-zero exit, got 0"
    err = res.stderr
    assert expected_flag in err, (
        f"{binary.name} {args}: stderr missing {expected_flag!r}: {err!r}"
    )
    assert "DAGDA_DRIVER=false" in err and "disabled" in err.lower(), (
        f"{binary.name} {args}: stderr missing clear disabled message: {err!r}"
    )


def wait_for_socket(sock: pathlib.Path, proc: subprocess.Popen, timeout: float = 10.0) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if proc.poll() is not None:
            stderr = proc.stderr.read() if proc.stderr else ""
            raise RuntimeError(f"process exited early ({proc.returncode}): {stderr!r}")
        if sock.exists():
            return
        time.sleep(0.05)
    raise TimeoutError(f"socket {sock} did not appear within {timeout}s")


def main() -> int:
    base_env = dict(os.environ)
    base_env["SDL_VIDEODRIVER"] = os.environ.get("SDL_VIDEODRIVER", "dummy")
    base_env["SDL_AUDIODRIVER"] = "dummy"

    with tempfile.TemporaryDirectory(prefix="dagda-354-") as td_str:
        td = pathlib.Path(td_str)

        counter_normal = td / f"counter-normal{EXE_SUFFIX}"
        counter_nodriver = td / f"counter-nodriver{EXE_SUFFIX}"
        app_args_nodriver = td / f"app-args-nodriver{EXE_SUFFIX}"
        mw_nodriver = td / f"multiwindow-nodriver{EXE_SUFFIX}"
        dp_nodriver = td / f"driver-permissions-nodriver{EXE_SUFFIX}"
        client_bin = td / f"dagda-client{EXE_SUFFIX}"

        build("examples/counter", counter_normal)
        build("examples/counter", counter_nodriver, ["-define:DAGDA_DRIVER=false"])
        build("examples/app-args", app_args_nodriver, ["-define:DAGDA_DRIVER=false"])
        build("examples/multiwindow", mw_nodriver, ["-define:DAGDA_DRIVER=false"])
        # An app that sets App.driver_policy must also compile cleanly with DAGDA_DRIVER=false.
        build("examples/driver-permissions", dp_nodriver, ["-define:DAGDA_DRIVER=false"])
        build("examples/dagda-client", client_bin)

        # 1. Refused flags and zero filesystem side effects on DAGDA_DRIVER=false builds.
        rt_dir = td / "runtime-off"
        rt_dir.mkdir(mode=0o700)
        sock_off = td / "should-not-exist.sock"
        tok_off = td / "should-not-exist.token"
        off_env = dict(base_env, DAGDA_RUNTIME_DIR=str(rt_dir))

        for binary in (counter_nodriver, app_args_nodriver, mw_nodriver, dp_nodriver):
            expect_refused(binary, ["--driver"], "--driver", off_env)
            expect_refused(binary, ["--socket", str(sock_off)], "--socket", off_env)
            expect_refused(binary, ["--socket"], "--socket", off_env)
            expect_refused(binary, ["--control-stdin"], "--control-stdin", off_env)
            expect_refused(binary, ["--auth-token-file", str(tok_off)], "--auth-token-file", off_env)
            assert not sock_off.exists(), f"socket created by {binary.name}"
            assert not tok_off.exists(), f"token file created by {binary.name}"
            assert list(rt_dir.iterdir()) == [], f"runtime dir polluted by {binary.name}: {list(rt_dir.iterdir())}"

        # app-args still forwards `--driver` verbatim after `--`.
        aa_snap = td / "app-args.png"
        subprocess.check_call(
            [str(app_args_nodriver), "--snap", str(aa_snap), "--", "--driver"],
            env=off_env,
            timeout=15,
        )
        assert aa_snap.exists() and aa_snap.stat().st_size > 0

        # 2. Binary check: driver socket/registry/control-stdin code is compiled out.
        normal_bytes = counter_normal.read_bytes()
        nodriver_bytes = counter_nodriver.read_bytes()
        mw_nodriver_bytes = mw_nodriver.read_bytes()
        markers = [
            b"socket path already exists:",
            b"could not listen on ",
            b"could not generate driver auth token",
            # The single-instance lock (#350) also reads DAGDA_RUNTIME_DIR, so
            # check the driver's own message about it, not the variable name.
            b"no private runtime directory for the driver socket",
            b"clipboard-file ",
        ]
        for marker in markers:
            assert marker in normal_bytes, f"expected marker {marker!r} in normal build"
            assert marker not in nodriver_bytes, f"marker {marker!r} leaked into counter -define:DAGDA_DRIVER=false"
            assert marker not in mw_nodriver_bytes, f"marker {marker!r} leaked into multiwindow -define:DAGDA_DRIVER=false"

        # 3. Headless --snap is unchanged and byte-identical between builds.
        snap_normal = td / "normal.png"
        snap_nodriver = td / "nodriver.png"
        subprocess.check_call([str(counter_normal), "--snap", str(snap_normal)], env=base_env, timeout=15)
        subprocess.check_call([str(counter_nodriver), "--snap", str(snap_nodriver)], env=base_env, timeout=15)
        assert snap_normal.read_bytes() == snap_nodriver.read_bytes(), "--snap PNG differs between normal and DAGDA_DRIVER=false builds"

        # 4. Normal build still opens --socket and --driver normally.
        sock_on = td / "counter.sock"
        proc = subprocess.Popen(
            [str(counter_normal), "--socket", str(sock_on)],
            env=base_env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            wait_for_socket(sock_on, proc)
            inv = subprocess.run(
                [str(client_bin), str(sock_on), "invoke", "2", "activate"],
                capture_output=True,
                text=True,
                timeout=10,
                check=True,
            )
            assert json.loads(inv.stdout)["ok"] is True
            insp = subprocess.run(
                [str(client_bin), str(sock_on), "inspect", "counter.value"],
                capture_output=True,
                text=True,
                timeout=10,
                check=True,
            )
            data = json.loads(insp.stdout)
            assert data["elements"][0]["text"] == "1", data
        finally:
            proc.terminate()
            proc.wait(timeout=5)

        rt_on = td / "runtime-on"
        rt_on.mkdir(mode=0o700)
        on_env = dict(base_env, DAGDA_RUNTIME_DIR=str(rt_on))
        proc2 = subprocess.Popen(
            [str(counter_normal), "--driver"],
            env=on_env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            expected_sock = rt_on / f"{proc2.pid}.sock"
            wait_for_socket(expected_sock, proc2)
            insp2 = subprocess.run(
                [str(client_bin), str(expected_sock), "inspect", "counter.value"],
                capture_output=True,
                text=True,
                timeout=10,
                check=True,
            )
            assert json.loads(insp2.stdout)["elements"][0]["text"] == "0"
        finally:
            proc2.terminate()
            proc2.wait(timeout=5)

    print("driver_off_test PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
