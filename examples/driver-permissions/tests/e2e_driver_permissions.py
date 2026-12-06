#!/usr/bin/env python3
"""Cross-platform E2E fixture for GH #175: authenticated driver & scoped permissions.

Uses compiled Odin clients (dagda-client + hold_client) rather than Python
socket.AF_UNIX so the exact same suite runs on Linux, macOS, and Windows.
"""

import json
import os
import pathlib
import stat
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / ("odin.ps1" if os.name == "nt" else "odin.sh"))
EXAMPLE = ROOT / "examples" / "driver-permissions"
CLIENT = ROOT / "examples" / "dagda-client"
HOLDER = ROOT / "examples" / "driver-permissions" / "tests" / "hold_client"


def wait_ready(sock_path: str, token_path: str, proc: subprocess.Popen, timeout: float = 10.0) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"app exited early with {proc.returncode}")
        if os.path.exists(sock_path) and os.path.exists(token_path):
            tok = pathlib.Path(token_path).read_text(encoding="utf-8").strip()
            if len(tok) == 64:
                return
        time.sleep(0.05)
    raise TimeoutError("driver socket or token file never came up")


def run_cli(client_bin: str, args: list[str], env: dict | None = None) -> tuple[int, dict]:
    res = subprocess.run(
        [client_bin] + args,
        capture_output=True,
        text=True,
        env=env,
        check=False,
    )
    out = res.stdout.strip()
    if not out:
        raise AssertionError(f"empty stdout from dagda-client {args}: rc={res.returncode} stderr={res.stderr!r}")
    return res.returncode, json.loads(out)


def text_by_role(resp: dict, role: str) -> str:
    for el in resp.get("elements", []):
        if el.get("role") == role:
            return el.get("text", "")
    raise AssertionError(f"role {role!r} not found in {resp}")


def start_holder(holder_bin: str, token_path: str, sock_path: str) -> subprocess.Popen:
    p = subprocess.Popen(
        [holder_bin, "--token-file", token_path, sock_path],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert p.stdout is not None
    line = p.stdout.readline().strip()
    if line != "AUTHENTICATED":
        err = p.stderr.read() if p.stderr else ""
        p.kill()
        raise AssertionError(f"holder failed to authenticate: stdout={line!r} stderr={err!r}")
    return p


def stop_holder(p: subprocess.Popen) -> None:
    if p.stdin:
        p.stdin.close()
    try:
        p.wait(timeout=3)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait(timeout=3)


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="dagda-perm-e2e-") as tmp:
        ext = ".exe" if os.name == "nt" else ""
        binary = os.path.join(tmp, f"driver-permissions{ext}")
        client_bin = os.path.join(tmp, f"dagda-client{ext}")
        holder_bin = os.path.join(tmp, f"hold-client{ext}")
        subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"])
        subprocess.check_call([ODIN, "build", str(CLIENT), f"-collection:dagda={ROOT}", f"-out:{client_bin}"])
        subprocess.check_call([ODIN, "build", str(HOLDER), f"-collection:dagda={ROOT}", f"-out:{holder_bin}"])

        sock_path = os.path.join(tmp, "driver.sock")
        token_path = os.path.join(tmp, "launch.token")
        wrong_tok_path = os.path.join(tmp, "wrong.token")
        preview_tok_path = os.path.join(tmp, "preview.token")
        edit_tok_path = os.path.join(tmp, "edit.token")
        pathlib.Path(wrong_tok_path).write_text("wrong-token\n", encoding="utf-8")
        pathlib.Path(preview_tok_path).write_text("preview-only-secret-token\n", encoding="utf-8")
        pathlib.Path(edit_tok_path).write_text("edit-scoped-secret-token\n", encoding="utf-8")

        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_PREVIEW_TOKEN"] = "preview-only-secret-token"
        env["DAGDA_EDIT_TOKEN"] = "edit-scoped-secret-token"

        proc = subprocess.Popen(
            [binary, "--socket", sock_path, "--auth-token-file", token_path],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        holders: list[subprocess.Popen] = []
        try:
            wait_ready(sock_path, token_path, proc)
            if os.name != "nt":
                mode = stat.S_IMODE(os.lstat(token_path).st_mode)
                assert mode == 0o600, f"expected 0600 token file, got {oct(mode)}"

            # 1. Unauthenticated client and wrong-token client are rejected with Unauthorized.
            rc, resp = run_cli(client_bin, [sock_path, "inspect"])
            assert rc != 0 and resp == {"ok": False, "error": "Unauthorized"}, (rc, resp)
            rc, resp = run_cli(client_bin, ["--token-file", wrong_tok_path, sock_path, "inspect"])
            assert rc != 0 and resp == {"ok": False, "error": "Unauthorized"}, (rc, resp)

            # 2. Per-launch generated token allows inspect and tree via --token-file and DAGDA_TOKEN_FILE,
            #    and refuses preview, commit, invoke, and capture with Permission_Denied.
            rc, insp = run_cli(client_bin, ["--token-file", token_path, sock_path, "inspect"])
            assert rc == 0 and insp.get("ok"), (rc, insp)
            assert text_by_role(insp, "doc.title") == "Initial Title"
            assert text_by_role(insp, "agent.status") == "Agents connected: 1"

            env_tok = os.environ.copy()
            env_tok["DAGDA_TOKEN_FILE"] = token_path
            rc, tree = run_cli(client_bin, [sock_path, "tree"], env=env_tok)
            assert rc == 0 and tree.get("ok") and "elements" in tree, (rc, tree)

            # Explicit --token-file and DAGDA_TOKEN_FILE both work with the raw subcommand:
            # read-scoped tree succeeds while dialog / dialog-answer are refused without Dialog scope.
            rc, raw_tree = run_cli(client_bin, ["--token-file", token_path, sock_path, "raw", '{"op":"tree"}'])
            assert rc == 0 and raw_tree.get("ok") and "elements" in raw_tree, (rc, raw_tree)
            rc, raw_dlg = run_cli(client_bin, ["--token-file", token_path, sock_path, "raw", '{"op":"dialog"}'])
            assert rc != 0 and raw_dlg == {"ok": False, "error": "Permission_Denied"}, (rc, raw_dlg)
            rc, raw_ans = run_cli(client_bin, [sock_path, "raw", '{"op":"dialog-answer","cancel":true}'], env=env_tok)
            assert rc != 0 and raw_ans == {"ok": False, "error": "Permission_Denied"}, (rc, raw_ans)

            for denied_args in (
                [sock_path, "preview", "10", "set_title", "1", "text", "No"],
                [sock_path, "commit", "10", "set_title", "1", "text", "No"],
                [sock_path, "invoke", "30", "activate"],
                [sock_path, "capture"],
            ):
                rc, resp = run_cli(client_bin, denied_args, env=env_tok)
                assert rc != 0 and resp == {"ok": False, "error": "Permission_Denied"}, (denied_args, rc, resp)

            # 3. Read-only preview client can preview without commit permission.
            rc, resp = run_cli(client_bin, ["--token-file", preview_tok_path, sock_path, "preview", "10", "set_title", "1", "text", "Draft"])
            assert rc == 0 and resp.get("ok"), (rc, resp)
            rc, resp = run_cli(client_bin, ["--token-file", preview_tok_path, sock_path, "commit", "10", "set_title", "1", "text", "Draft"])
            assert rc != 0 and resp == {"ok": False, "error": "Permission_Denied"}, (rc, resp)

            # 4. Edit-scoped client can commit edits; inspect reflects updated title.
            rc, resp = run_cli(client_bin, ["--token-file", edit_tok_path, sock_path, "commit", "10", "set_title", "1", "text", "Authorized Edit"])
            assert rc == 0 and resp.get("ok"), (rc, resp)
            rc, insp = run_cli(client_bin, ["--token-file", token_path, sock_path, "inspect"])
            assert rc == 0 and text_by_role(insp, "doc.title") == "Authorized Edit", (rc, insp)

            # 5. Persistent authenticated connections update App.on_driver_clients count (1 -> 2 -> 1).
            h1 = start_holder(holder_bin, token_path, sock_path)
            holders.append(h1)
            rc, insp = run_cli(client_bin, ["--token-file", token_path, sock_path, "inspect"])
            # h1 + this transient dagda-client connection = 2 authenticated clients.
            assert rc == 0 and text_by_role(insp, "agent.status") == "Agents connected: 2", (rc, insp)

            stop_holder(h1)
            holders.clear()
            deadline = time.time() + 2.0
            last = ""
            while time.time() < deadline:
                rc, insp = run_cli(client_bin, ["--token-file", token_path, sock_path, "inspect"])
                last = text_by_role(insp, "agent.status")
                if last == "Agents connected: 1":
                    break
                time.sleep(0.03)
            assert last == "Agents connected: 1", last

            print(f"ALL DRIVER-PERMISSIONS SCENARIOS PASSED ({env['SDL_VIDEODRIVER']})")
        finally:
            for h in holders:
                stop_holder(h)
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
        assert not os.path.exists(token_path), "token file should be cleaned up on exit"


if __name__ == "__main__":
    main()
