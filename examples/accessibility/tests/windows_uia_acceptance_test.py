#!/usr/bin/env python3
"""Windows UI Automation end-to-end acceptance test for Dagda issue #150.

Builds the real Windows SDL host (examples/accessibility) and a separate native
C++ Windows UI Automation client (win_uia_client.cpp), launches the actual
Windows SDL window (SDL_VIDEODRIVER=windows, SDL_RENDER_DRIVER=software),
verifies tree/roles/states/focus/UTF-16 editing & selection/native actions and
focus+selection preservation from the separate UIA client process, then shuts
down the host cleanly and verifies stale UIA element unavailability after
teardown with zero duplicate action callbacks.
"""

import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
EXAMPLE_DIR = REPO_ROOT / "examples" / "accessibility"
CLIENT_SRC = pathlib.Path(__file__).resolve().parent / "win_uia_client.cpp"


def find_odin() -> str:
    if os.environ.get("ODIN"):
        return os.environ["ODIN"]
    found = shutil.which("odin")
    if found:
        return found
    raise RuntimeError("ODIN environment variable not set and 'odin' not in PATH")


def compile_uia_client(out_exe: pathlib.Path) -> None:
    if shutil.which("cl"):
        cmd = [
            "cl",
            "/nologo",
            "/EHsc",
            "/utf-8",
            str(CLIENT_SRC),
            f"/Fe:{out_exe}",
            "ole32.lib",
            "oleaut32.lib",
            "user32.lib",
        ]
        subprocess.run(cmd, check=True, cwd=str(out_exe.parent))
        return

    vswhere = pathlib.Path(
        r"C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe"
    )
    if not vswhere.exists():
        raise RuntimeError("cl.exe not on PATH and vswhere.exe not found")
    vs_install = subprocess.check_output(
        [
            str(vswhere),
            "-latest",
            "-requires",
            "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
            "-property",
            "installationPath",
        ],
        text=True,
    ).strip()
    if not vs_install:
        raise RuntimeError("Visual Studio C++ tools installation not found")
    vcvars = pathlib.Path(vs_install) / "VC" / "Auxiliary" / "Build" / "vcvars64.bat"
    # Write a tiny .bat script to avoid cmd /c argv quote-mangling on Windows.
    build_bat = out_exe.parent / "build_win_uia_client.bat"
    build_bat.write_text(
        "@echo off\r\n"
        f'call "{vcvars}" || exit /b 1\r\n'
        f'cl /nologo /EHsc /utf-8 "{CLIENT_SRC}" "/Fe:{out_exe}" '
        "ole32.lib oleaut32.lib user32.lib || exit /b 1\r\n",
        encoding="utf-8",
    )
    subprocess.run(["cmd", "/c", str(build_bat)], check=True, cwd=str(out_exe.parent))


def main() -> int:
    if sys.platform != "win32":
        print("Skipping Windows UIA acceptance test on non-Windows platform")
        return 0
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if hasattr(sys.stderr, "reconfigure"):
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")

    odin = find_odin()
    with tempfile.TemporaryDirectory(prefix="dagda-win-uia-") as tmp:
        tmp_dir = pathlib.Path(tmp)
        host_exe = tmp_dir / "accessibility.exe"
        client_exe = tmp_dir / "win_uia_client.exe"

        # 1. Build the actual Windows SDL host example.
        subprocess.run(
            [
                odin,
                "build",
                str(EXAMPLE_DIR),
                f"-collection:dagda={REPO_ROOT}",
                f"-out:{host_exe}",
            ],
            check=True,
            cwd=str(REPO_ROOT),
        )

        # 2. Build the separate native Windows UIA client.
        compile_uia_client(client_exe)

        # 3. Launch the real Windows SDL host (NOT dummy video driver!).
        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = "windows"
        env["SDL_RENDER_DRIVER"] = "software"
        env["SDL_AUDIODRIVER"] = "dummy"

        host = subprocess.Popen(
            [str(host_exe), "--control-stdin", "--trace", str(tmp_dir / "trace.jsonl")],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            env=env,
        )

        client = None
        client_lines = []
        try:
            # 4. Run the separate Windows UIA client against the live HWND and hold
            #    a stale UIA element across host teardown.
            client = subprocess.Popen(
                [
                    str(client_exe),
                    "--pid",
                    str(host.pid),
                    "--timeout-ms",
                    "15000",
                    "--verify-stale-on-stdin",
                ],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
            )
            assert client.stdout is not None
            assert client.stdin is not None
            ready_for_teardown = False
            while True:
                line = client.stdout.readline()
                if not line:
                    break
                client_lines.append(line.rstrip("\r\n"))
                if line.strip() == "READY_FOR_TEARDOWN":
                    ready_for_teardown = True
                    break

            if not ready_for_teardown:
                _, client_err = client.communicate(timeout=5)
                print("--- UIA client stdout ---")
                print("\n".join(client_lines))
                if client_err:
                    print("--- UIA client stderr ---", file=sys.stderr)
                    print(client_err, file=sys.stderr)
                raise RuntimeError(
                    f"Windows UIA client failed before teardown (exit={client.returncode})"
                )

            # 5. Request clean host shutdown and verify clean COM/provider teardown.
            assert host.stdin is not None
            host.stdin.write("quit\n")
            host.stdin.flush()
            host_out, host_err = host.communicate(timeout=10)

            # 6. Tell client to probe its held stale UIA object after host exit.
            client.stdin.write("CHECK_STALE\n")
            client.stdin.flush()
            rest_out, client_err = client.communicate(timeout=15)
            if rest_out:
                client_lines.extend(rest_out.splitlines())

            print("--- UIA client stdout ---")
            print("\n".join(client_lines))
            if client_err:
                print("--- UIA client stderr ---", file=sys.stderr)
                print(client_err, file=sys.stderr)
            if client.returncode != 0:
                raise RuntimeError(
                    f"Windows UIA client failed with exit code {client.returncode}"
                )
        finally:
            if client is not None and client.poll() is None:
                client.kill()
                client.wait(timeout=5)
            if host.poll() is None:
                host.kill()
                host.wait(timeout=5)

        print("--- Dagda host stdout ---")
        print(host_out)
        if host_err:
            print("--- Dagda host stderr ---", file=sys.stderr)
            print(host_err, file=sys.stderr)

        if host.returncode != 0:
            raise RuntimeError(
                f"Dagda SDL host exited with non-zero code {host.returncode}"
            )

        # 7. Verify host-thread action & commit logs (single delivery, no duplicates).
        lines = [line.strip() for line in host_out.splitlines() if line.strip()]
        submit_lines = [l for l in lines if l.startswith("ACTION id=4 ")]
        bold_lines = [l for l in lines if l.startswith("ACTION id=5 ")]
        commit_lines = [l for l in lines if l.startswith("COMMIT id=2 ")]

        if submit_lines != ["ACTION id=4 origin=Local count=1"]:
            raise RuntimeError(
                f"Expected single Submit action callback, got: {submit_lines}"
            )
        if bold_lines != ["ACTION id=5 origin=Local bold=true"]:
            raise RuntimeError(
                f"Expected single Bold toggle callback, got: {bold_lines}"
            )
        if not any("Hello café 😀!" in l for l in commit_lines):
            raise RuntimeError(
                f"Expected UTF-16 multibyte/emoji commit in host log, got: {commit_lines}"
            )
        if any("disabled_unexpected=true" in l for l in lines):
            raise RuntimeError("Disabled menu item unexpectedly dispatched an action")

        # 8. The run trace (#147) attributes UIA requests: local input with
        #    source "accessibility", causing the commit and the actions.
        records = [json.loads(l) for l in (tmp_dir / "trace.jsonl").read_text(encoding="utf-8").splitlines()]
        by_line = {r["line"]: r for r in records}

        def cause_of(callback, **want):
            for r in records:
                if r["event"] == "callback" and r["callback"] == callback and all(r.get(k) == v for k, v in want.items()):
                    return by_line.get(r["cause"]) if r["cause"] else None
            return None

        for what, cause, kind in (
            ("commit id=2", cause_of("commit", id=2), "a11y_text_replace"),
            ("handle id=4", cause_of("handle", id=4), "a11y_activate"),
            ("handle id=5", cause_of("handle", id=5), "a11y_activate"),
        ):
            if not cause or cause.get("source") != "accessibility" or cause.get("kind") != kind:
                raise RuntimeError(f"Trace: {what} should be caused by a UIA {kind} input, got {cause}")
        if records[-1]["event"] != "exit" or records[-1]["exit_code"] != 0:
            raise RuntimeError(f"Trace did not end with a clean exit: {records[-1]}")

        print("PASS: Windows UI Automation acceptance test succeeded")
        return 0


if __name__ == "__main__":
    sys.exit(main())
