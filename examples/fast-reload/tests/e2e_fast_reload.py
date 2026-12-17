#!/usr/bin/env python3
"""End-to-end test for #185 (fast dev reload, startup timing, and state/focus/caret persistence).

Checks:
  1. `--timing` and `DAGDA_TIMING=1` emit all startup phase fields on stderr
     for both headless (`--snap`) and live (`--control-stdin`) runs.
  2. Under `dagda dev` in an isolated temp directory:
     - App state (counter + note text via on_save_dev_state / on_restore_dev_state),
       focused element, and directional caret/selection survive a source edit
       and reload.
     - Both `DAGDA_DEV_TIMING` and `DAGDA_TIMING` (with `process_start_ms > 0`)
       are emitted on reload.
  3. Headless `--snap` neither reads nor overwrites `DAGDA_DEV_STATE`.

Usage: python3 examples/fast-reload/tests/e2e_fast_reload.py
"""

import json
import os
import runpy
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
H = runpy.run_path(str(ROOT / "tests/devloop/dev_loop_test.py"))
Dev, client, element, wait_text, edit, fail = H["Dev"], H["client"], H["element"], H["wait_text"], H["edit"], H["fail"]

REQUIRED_TIMING_KEYS = {
    "video", "renderer", "headless",
    "process_start_ms", "sdl_init_ms", "font_init_ms", "window_init_ms",
    "dev_restore_ms", "appearance_ms", "first_build_ms", "services_ms",
    "first_present_ms", "total_ms", "spawn_to_present_ms",
}


def parse_kv(line: str) -> dict[str, str]:
    return dict(tok.split("=", 1) for tok in line.split()[1:] if "=" in tok)


def assert_timing_line(line: str, expect_headless: bool, expect_spawn: bool = False) -> dict[str, str]:
    kv = parse_kv(line)
    missing = REQUIRED_TIMING_KEYS - set(kv.keys())
    if missing:
        fail(f"missing timing keys {sorted(missing)} in: {line}")
    if kv["headless"] != ("true" if expect_headless else "false"):
        fail(f"unexpected headless={kv['headless']} in: {line}")
    for k in REQUIRED_TIMING_KEYS - {"video", "renderer", "headless"}:
        val = float(kv[k])
        if val < 0:
            fail(f"negative timing {k}={val} in: {line}")
    if expect_spawn and float(kv["process_start_ms"]) <= 0:
        fail(f"expected positive process_start_ms when DAGDA_SPAWN_NS is set: {line}")
    return kv


def build_binaries(work: Path) -> tuple[Path, Path, Path]:
    odin = ROOT / "scripts/odin.sh"
    cli = work / "dagda"
    dc = work / "dagda-client"
    app = work / "fast-reload"
    subprocess.run([str(odin), "build", "tools/dagda", "-collection:dagda=.", f"-out:{cli}"], cwd=ROOT, check=True)
    subprocess.run([str(odin), "build", "examples/dagda-client", "-collection:dagda=.", f"-out:{dc}"], cwd=ROOT, check=True)
    subprocess.run([str(odin), "build", "examples/fast-reload", "-collection:dagda=.", f"-out:{app}"], cwd=ROOT, check=True)
    return cli, dc, app


def last_edit(trace_path: Path, field: int = 4) -> tuple[int, int]:
    caret, anchor = -1, -1
    if not trace_path.exists():
        return caret, anchor
    for line in trace_path.read_text().splitlines():
        if line.startswith("EDIT ") and f"field={field} " in line:
            kv = parse_kv(line)
            caret, anchor = int(kv["caret"]), int(kv["anchor"])
    return caret, anchor


def fresh_edit(trace_path: Path, field: int = 4) -> tuple[int, int]:
    caret, anchor = -1, -1
    if not trace_path.exists():
        return caret, anchor
    for line in trace_path.read_text().splitlines():
        if line.startswith("EDIT seq=1 ") and f"field={field} " in line:
            kv = parse_kv(line)
            caret, anchor = int(kv["caret"]), int(kv["anchor"])
    return caret, anchor


def main() -> int:
    work = Path(tempfile.mkdtemp(prefix="dagda-fast-reload-e2e-"))
    try:
        cli, dc, app = build_binaries(work)
        base_env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy", SDL_RENDER_DRIVER="software")

        # 1. Verify --timing on headless --snap and that --snap does not touch DAGDA_DEV_STATE.
        snap_png = work / "snap.png"
        snap_json = work / "snap.json"
        bogus_state = work / "untouched-state.json"
        bogus_state.write_text('{"sentinel":true}\n')
        env_snap = dict(base_env, DAGDA_SPAWN_NS=str(time.time_ns()), DAGDA_DEV_STATE=str(bogus_state))
        r = subprocess.run(
            [str(app), "--timing", "--snap", str(snap_png), "--tree", str(snap_json)],
            env=env_snap, capture_output=True, text=True, check=True,
        )
        tlines = [l for l in r.stderr.splitlines() if l.startswith("DAGDA_TIMING ")]
        if len(tlines) != 1:
            fail(f"expected 1 DAGDA_TIMING line on --snap, got {tlines}")
        assert_timing_line(tlines[0], expect_headless=True, expect_spawn=True)
        if not snap_png.is_file() or snap_png.stat().st_size == 0:
            fail("missing snap PNG")
        if bogus_state.read_text() != '{"sentinel":true}\n':
            fail("headless --snap modified DAGDA_DEV_STATE")

        # 2. Verify DAGDA_TIMING=1 on live --control-stdin run.
        env_live = dict(base_env, DAGDA_TIMING="1", DAGDA_SPAWN_NS=str(time.time_ns()))
        r2 = subprocess.run(
            [str(app), "--control-stdin"],
            input="quit\n", env=env_live, capture_output=True, text=True, check=True,
        )
        tlines2 = [l for l in r2.stderr.splitlines() if l.startswith("DAGDA_TIMING ")]
        if len(tlines2) != 1:
            fail(f"expected 1 DAGDA_TIMING line on live run, got {tlines2}")
        assert_timing_line(tlines2[0], expect_headless=False, expect_spawn=True)
        print("timing: --timing (headless) and DAGDA_TIMING=1 (live) verified", flush=True)

        # 3. Full dagda dev reload: app state + focus + caret/selection + timing.
        proj = work / "fast-reload-proj"
        src = proj / "src"
        src.mkdir(parents=True)
        (proj / "dagda.json").write_text(
            json.dumps({"format": 1, "name": "fast-reload", "package": "src", "dagda": str(ROOT)})
        )
        main_odin = src / "main.odin"
        shutil.copy(ROOT / "examples/fast-reload/main.odin", main_odin)

        sock = str(work / "fast-reload.sock")
        trace = work / "edit-trace.txt"
        dev = Dev(str(cli), str(proj), sock, {"DAGDA_EDIT_TRACE": str(trace), "DAGDA_TIMING": "1"})
        try:
            dev.expect(lambda l: l == f"Listening {sock}", "initial socket", 300)
            # Increment twice through the driver.
            client(str(dc), sock, "invoke", "3", "activate")
            client(str(dc), sock, "invoke", "3", "activate")
            wait_text(str(dc), sock, "fast_reload.count", "Count: 2")

            # Click note field, replace its text, and set directional selection anchor=5, caret=8.
            note = element(str(dc), sock, "fast_reload.note")
            b = note["bounds"]
            dev.send(f"click {b['x'] + 20} {b['y'] + 15}", "click")
            dev.send("key home", "key")
            dev.send("key shift+end", "key")
            dev.send("text Hello reload", "text")
            wait_text(str(dc), sock, "fast_reload.note", "Hello reload")
            for cmd in ("key home", "key right", "key right", "key right", "key right", "key right",
                        "key shift+right", "key shift+right", "key shift+right"):
                dev.send(cmd, "key")

            deadline = time.monotonic() + 15
            while True:
                caret, anchor = last_edit(trace, field=4)
                if (caret, anchor) == (8, 5):
                    break
                if time.monotonic() > deadline:
                    fail(f"pre-reload caret/anchor=({caret},{anchor}), want (8,5)")
                time.sleep(0.05)

            # Trigger reload by editing the heading.
            edit(str(main_odin), '"Fast Reload"', '"Fast Reload v2"')
            dev_timing_line = dev.expect(lambda l: l.startswith("DAGDA_DEV_TIMING restart=true "), "dev timing line", 180)
            dev.expect(lambda l: l == f"Listening {sock}", "reloaded socket", 60)
            startup_timing_line = dev.expect(lambda l: l.startswith("DAGDA_TIMING "), "reloaded startup timing", 60)

            assert_timing_line(startup_timing_line, expect_headless=False, expect_spawn=True)
            dkv = parse_kv(dev_timing_line)
            if float(dkv["build_ms"]) <= 0:
                fail(f"expected positive build_ms in {dev_timing_line}")

            # Verify code edit, app state, focus, and caret/selection all survived reload.
            wait_text(str(dc), sock, "fast_reload.heading", "Fast Reload v2")
            wait_text(str(dc), sock, "fast_reload.count", "Count: 2")
            wait_text(str(dc), sock, "fast_reload.note", "Hello reload")

            deadline = time.monotonic() + 20
            while True:
                focus_reply = client(str(dc), sock, "raw", '{"op":"focus"}')
                roles = [e["role"] for e in focus_reply["path"]]
                if roles == ["fast_reload.note"]:
                    break
                if time.monotonic() > deadline:
                    fail(f"focus after reload: {roles}, want ['fast_reload.note']")
                time.sleep(0.05)

            deadline = time.monotonic() + 15
            while True:
                caret, anchor = fresh_edit(trace, field=4)
                if (caret, anchor) == (8, 5):
                    break
                if time.monotonic() > deadline:
                    fail(f"post-reload seq=1 caret/anchor=({caret},{anchor}), want (8,5)")
                time.sleep(0.05)

            print("reload: heading, count=2, note='Hello reload', focus, anchor=5/caret=8, and timings restored", flush=True)
        finally:
            os.killpg(dev.proc.pid, signal.SIGINT)
            if dev.proc.wait(timeout=60) != 0:
                fail("dagda dev did not exit 0 on SIGINT")

        print("FAST RELOAD E2E: PASS", flush=True)
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
