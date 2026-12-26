#!/usr/bin/env python3
"""End-to-end test for Dagda's installer window (`tools/installer-ui`, #427).

Checks:
1. Headless `--snap` + `--tree` for every demo state in both light and dark
   appearances, verifying window size (520x360), expected roles/text, and
   byte-identical PNG determinism.
2. Live `--socket` driver walk-through via `dagda-client`:
   - Ready -> inspect roles -> invoke `installer.install` -> wait for
     `installer.open` -> invoke `installer.open` -> clean exit 0.
   - Waiting -> invoke `installer.retry` -> wait for `installer.open` ->
     invoke `installer.close` -> clean exit 0.
3. i18n catalogue check (`scripts/dagda-package.py i18n check`).
"""

import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
EXE = ".exe" if os.name == "nt" else ""

STATES = {
    "ready": {
        "roles": {"installer.icon", "installer.title", "installer.version", "installer.publisher", "installer.install"},
        "text": {
            "installer.title": "Acme Studio",
            "installer.version": "Version 1.3.0",
            "installer.publisher": "Acme Labs Inc.",
            "installer.install": "Install",
        },
    },
    "upgrade": {
        "roles": {"installer.icon", "installer.title", "installer.version", "installer.publisher", "installer.install"},
        "text": {
            "installer.title": "Acme Studio",
            "installer.version": "Update Acme Studio 1.2.0 \u2192 1.3.0",
            "installer.install": "Update",
        },
    },
    "reinstall": {
        "roles": {"installer.icon", "installer.title", "installer.version", "installer.publisher", "installer.install"},
        "text": {
            "installer.version": "Reinstall \u00b7 Version 1.3.0",
            "installer.install": "Reinstall",
        },
    },
    "unverified": {
        "roles": {"installer.icon", "installer.title", "installer.version", "installer.publisher", "installer.install"},
        "text": {
            "installer.publisher": "Unverified publisher",
        },
    },
    "installing": {
        "roles": {"installer.icon", "installer.title", "installer.version", "installer.publisher", "installer.progress", "installer.status"},
        "contains": {
            "installer.status": "58%",
        },
    },
    "waiting": {
        "roles": {"installer.icon", "installer.title", "installer.version", "installer.publisher", "installer.status", "installer.close", "installer.retry"},
        "contains": {
            "installer.status": "Close Acme Studio",
        },
    },
    "done": {
        "roles": {"installer.icon", "installer.title", "installer.version", "installer.publisher", "installer.status", "installer.open", "installer.close"},
        "text": {
            "installer.open": "Open Acme Studio",
            "installer.close": "Close",
        },
    },
    "failed": {
        "roles": {"installer.icon", "installer.title", "installer.version", "installer.publisher", "installer.status", "installer.close", "installer.retry"},
        "contains": {
            "installer.status": "install.log",
        },
    },
    "machine-wide": {
        "roles": {"installer.icon", "installer.title", "installer.version", "installer.publisher", "installer.notice", "installer.install"},
        "contains": {
            "installer.notice": "also installed for all users",
        },
    },
    "already-newer": {
        "roles": {"installer.icon", "installer.title", "installer.version", "installer.publisher", "installer.status", "installer.close"},
        "contains": {
            "installer.status": "1.4.0",
        },
    },
}


def run_checked(cmd: list[str], env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    res = subprocess.run(cmd, cwd=ROOT, env=env, text=True, capture_output=True)
    if res.returncode != 0:
        raise AssertionError(
            f"command failed ({res.returncode}): {' '.join(cmd)}\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )
    return res


def build_binaries(ui_bin: Path, client_bin: Path) -> None:
    ui_bin.parent.mkdir(parents=True, exist_ok=True)
    run_checked([ODIN, "build", "tools/installer-ui", "-collection:dagda=.", f"-out:{ui_bin}"])
    run_checked([ODIN, "build", "examples/dagda-client", "-collection:dagda=.", f"-out:{client_bin}"])


def driver_cmd(client_bin: Path, sock: Path, *args: str) -> dict:
    res = run_checked([str(client_bin), str(sock), *args])
    data = json.loads(res.stdout)
    if not data.get("ok"):
        raise AssertionError(f"driver command failed: {args} -> {data}")
    return data


def wait_for_socket(sock: Path, proc: subprocess.Popen, timeout: float = 10.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            out, err = proc.communicate()
            raise AssertionError(f"installer UI exited early ({proc.returncode}):\nstdout:\n{out}\nstderr:\n{err}")
        if sock.exists():
            return
        time.sleep(0.05)
    raise AssertionError(f"timed out waiting for socket {sock}")


def wait_for_role(client_bin: Path, sock: Path, role: str, timeout: float = 10.0) -> dict:
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        data = driver_cmd(client_bin, sock, "inspect")
        for el in data.get("elements", []):
            if el.get("role") == role:
                return el
        last = data
        time.sleep(0.05)
    raise AssertionError(f"timed out waiting for role {role!r}; last reply: {last}")


def check_snaps(ui_bin: Path, workdir: Path) -> None:
    png_sig = b"\x89PNG\r\n\x1a\n"
    for state, spec in STATES.items():
        for scheme in ("light", "dark"):
            png_path = workdir / f"{state}-{scheme}.png"
            tree_path = workdir / f"{state}-{scheme}.json"
            env = os.environ.copy()
            env["SDL_VIDEODRIVER"] = "dummy"
            env["SDL_AUDIODRIVER"] = "dummy"
            env["DAGDA_APPEARANCE_SCHEME"] = scheme
            run_checked(
                [str(ui_bin), "--demo-state", state, "--snap", str(png_path), "--tree", str(tree_path)],
                env=env,
            )
            png_bytes = png_path.read_bytes()
            assert png_bytes.startswith(png_sig), f"{png_path} is not a PNG"
            tree = json.loads(tree_path.read_text(encoding="utf-8"))
            assert tree["window"] == {"width": 520, "height": 360}, f"unexpected window size: {tree['window']}"
            by_role = {el["role"]: el for el in tree["elements"]}
            missing = spec["roles"] - set(by_role.keys())
            assert not missing, f"{state}/{scheme} missing roles: {missing}"
            for role, want in spec.get("text", {}).items():
                got = by_role[role].get("text", "")
                assert got == want, f"{state}/{scheme} {role}: got {got!r}, want {want!r}"
            for role, needle in spec.get("contains", {}).items():
                got = by_role[role].get("text", "")
                assert needle in got, f"{state}/{scheme} {role}: {needle!r} not in {got!r}"

    # Determinism check: two --snap runs write byte-identical PNGs.
    env = os.environ.copy()
    env["SDL_VIDEODRIVER"] = "dummy"
    env["SDL_AUDIODRIVER"] = "dummy"
    env["DAGDA_APPEARANCE_SCHEME"] = "light"
    snap_a = workdir / "det-a.png"
    snap_b = workdir / "det-b.png"
    run_checked([str(ui_bin), "--demo-state", "ready", "--snap", str(snap_a)], env=env)
    run_checked([str(ui_bin), "--demo-state", "ready", "--snap", str(snap_b)], env=env)
    assert snap_a.read_bytes() == snap_b.read_bytes(), "--snap output was not deterministic"


def check_driver_flow(ui_bin: Path, client_bin: Path, workdir: Path, start_state: str, trigger_role: str, finish_role: str) -> None:
    sock = workdir / f"{start_state}.sock"
    env = os.environ.copy()
    env["SDL_VIDEODRIVER"] = "dummy"
    env["SDL_AUDIODRIVER"] = "dummy"
    proc = subprocess.Popen(
        [str(ui_bin), "--demo-state", start_state, "--demo-step-ms", "20", "--socket", str(sock)],
        cwd=ROOT,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        wait_for_socket(sock, proc)
        title = wait_for_role(client_bin, sock, "installer.title")
        assert title["text"] == "Acme Studio", f"unexpected title: {title}"
        trigger = wait_for_role(client_bin, sock, trigger_role)
        driver_cmd(client_bin, sock, "invoke", str(trigger["id"]), "activate")

        # Wait for fake engine timer to complete and show Done.
        open_btn = wait_for_role(client_bin, sock, "installer.open", timeout=10.0)
        assert open_btn["text"] == "Open Acme Studio", f"unexpected open button: {open_btn}"
        finish_btn = wait_for_role(client_bin, sock, finish_role)
        driver_cmd(client_bin, sock, "invoke", str(finish_btn["id"]), "activate")

        code = proc.wait(timeout=10.0)
        assert code == 0, f"expected clean exit 0 after {finish_role}, got {code}"
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=5.0)


def main() -> int:
    if len(sys.argv) == 3:
        ui_bin = Path(sys.argv[1]).resolve()
        client_bin = Path(sys.argv[2]).resolve()
    else:
        ui_bin = ROOT / "build" / f"dagda-setup-ui{EXE}"
        client_bin = ROOT / "build" / f"dagda-client{EXE}"
        build_binaries(ui_bin, client_bin)

    run_checked([sys.executable, str(ROOT / "scripts" / "dagda-package.py"), "i18n", "check", "tools/installer-ui"])

    with tempfile.TemporaryDirectory(prefix="dagda-installer-ui-") as td:
        workdir = Path(td)
        check_snaps(ui_bin, workdir)
        check_driver_flow(ui_bin, client_bin, workdir, "ready", "installer.install", "installer.open")
        check_driver_flow(ui_bin, client_bin, workdir, "waiting", "installer.retry", "installer.close")

    print("installer-ui e2e passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
