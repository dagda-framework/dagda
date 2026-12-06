#!/usr/bin/env python3
"""Cross-platform E2E fixture for GH #175: authenticated driver & scoped permissions.

Uses compiled Odin clients (dagda-client + hold_client) rather than Python
socket.AF_UNIX so the exact same suite runs on Linux, macOS, and Windows.
All interprocess waits and pipe reads are bounded; token bytes are never printed.
"""

import json
import os
import pathlib
import queue
import stat
import subprocess
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / ("odin.ps1" if os.name == "nt" else "odin.sh"))
EXAMPLE = ROOT / "examples" / "driver-permissions"
CLIENT = ROOT / "examples" / "dagda-client"
HOLDER = ROOT / "examples" / "driver-permissions" / "tests" / "hold_client"


def start_line_reader(stream) -> tuple[queue.Queue[str | None], threading.Thread]:
    q: queue.Queue[str | None] = queue.Queue()

    def _pump() -> None:
        try:
            for line in stream:
                q.put(line)
        finally:
            q.put(None)

    t = threading.Thread(target=_pump, daemon=True)
    t.start()
    return q, t


def drain_queue(q: queue.Queue[str | None], limit: int = 20) -> list[str]:
    lines: list[str] = []
    while len(lines) < limit:
        try:
            item = q.get_nowait()
        except queue.Empty:
            break
        if item is None:
            break
        lines.append(item.rstrip("\r\n"))
    return lines


def wait_ready(
    sock_path: str,
    token_path: str,
    proc: subprocess.Popen,
    stderr_q: queue.Queue[str | None],
    timeout: float = 10.0,
) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if proc.poll() is not None:
            err_lines = drain_queue(stderr_q)
            raise RuntimeError(f"app exited early with {proc.returncode}; stderr={err_lines!r}")
        if os.path.exists(sock_path) and os.path.exists(token_path):
            try:
                tok = pathlib.Path(token_path).read_text(encoding="utf-8").strip()
                if len(tok) == 64:
                    return
            except OSError:
                pass
        time.sleep(0.05)
    err_lines = drain_queue(stderr_q)
    raise TimeoutError(
        f"driver socket or token file never came up (sock={os.path.exists(sock_path)} tok={os.path.exists(token_path)} stderr={err_lines!r})"
    )


def redact_args(args: list[str]) -> list[str]:
    # Never print file paths or token-like strings beyond command structure.
    out: list[str] = []
    skip_next = False
    for a in args:
        if skip_next:
            out.append("<token-file>")
            skip_next = False
        elif a == "--token-file":
            out.append(a)
            skip_next = True
        else:
            out.append(a)
    return out


def run_cli(
    step: str,
    client_bin: str,
    args: list[str],
    env: dict | None = None,
    timeout: float = 10.0,
) -> tuple[int, dict]:
    try:
        res = subprocess.run(
            [client_bin] + args,
            capture_output=True,
            text=True,
            env=env,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise TimeoutError(
            f"[{step}] dagda-client timed out after {timeout}s on {redact_args(args)}; stderr={exc.stderr!r}"
        ) from exc
    out = res.stdout.strip()
    if not out:
        raise AssertionError(
            f"[{step}] empty stdout from dagda-client {redact_args(args)}: rc={res.returncode} stderr={res.stderr!r}"
        )
    return res.returncode, json.loads(out)


def text_by_role(resp: dict, role: str) -> str:
    for el in resp.get("elements", []):
        if el.get("role") == role:
            return el.get("text", "")
    raise AssertionError(f"role {role!r} not found in {resp}")


def start_holder(holder_bin: str, token_path: str, sock_path: str, timeout: float = 10.0) -> subprocess.Popen:
    p = subprocess.Popen(
        [holder_bin, "--token-file", token_path, sock_path],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert p.stdout is not None and p.stderr is not None
    out_q, _ = start_line_reader(p.stdout)
    err_q, _ = start_line_reader(p.stderr)
    try:
        line = out_q.get(timeout=timeout)
    except queue.Empty:
        p.kill()
        try:
            p.wait(timeout=3)
        except subprocess.TimeoutExpired:
            pass
        err_lines = drain_queue(err_q)
        raise TimeoutError(f"hold_client timed out waiting for AUTHENTICATED; stderr={err_lines!r}")
    if line is None or line.strip() != "AUTHENTICATED":
        p.kill()
        try:
            p.wait(timeout=3)
        except subprocess.TimeoutExpired:
            pass
        err_lines = drain_queue(err_q)
        raise AssertionError(f"hold_client failed to authenticate: stdout={line!r} stderr={err_lines!r}")
    return p


def stop_holder(p: subprocess.Popen) -> None:
    if p.stdin:
        try:
            p.stdin.close()
        except OSError:
            pass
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
        subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"], timeout=60)
        subprocess.check_call([ODIN, "build", str(CLIENT), f"-collection:dagda={ROOT}", f"-out:{client_bin}"], timeout=60)
        subprocess.check_call([ODIN, "build", str(HOLDER), f"-collection:dagda={ROOT}", f"-out:{holder_bin}"], timeout=60)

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
        assert proc.stdout is not None and proc.stderr is not None
        out_q, _ = start_line_reader(proc.stdout)
        err_q, _ = start_line_reader(proc.stderr)
        holders: list[subprocess.Popen] = []
        try:
            print("step 0: waiting for driver socket and launch token", flush=True)
            wait_ready(sock_path, token_path, proc, err_q)
            if os.name != "nt":
                mode = stat.S_IMODE(os.lstat(token_path).st_mode)
                assert mode == 0o600, f"expected 0600 token file, got {oct(mode)}"

            print("step 1: unauthenticated and wrong-token rejection", flush=True)
            rc, resp = run_cli("unauth-inspect", client_bin, [sock_path, "inspect"])
            assert rc != 0 and resp == {"ok": False, "error": "Unauthorized"}, (rc, resp)
            rc, resp = run_cli("wrong-token", client_bin, ["--token-file", wrong_tok_path, sock_path, "inspect"])
            assert rc != 0 and resp == {"ok": False, "error": "Unauthorized"}, (rc, resp)

            print("step 2: generated token inspect, tree, raw, and denied ops", flush=True)
            rc, insp = run_cli("launch-inspect", client_bin, ["--token-file", token_path, sock_path, "inspect"])
            assert rc == 0 and insp.get("ok"), (rc, insp)
            assert text_by_role(insp, "doc.title") == "Initial Title"
            assert text_by_role(insp, "agent.status") == "Agents connected: 1"

            env_tok = os.environ.copy()
            env_tok["DAGDA_TOKEN_FILE"] = token_path
            rc, tree = run_cli("env-tree", client_bin, [sock_path, "tree"], env=env_tok)
            assert rc == 0 and tree.get("ok") and "elements" in tree, (rc, tree)

            rc, raw_tree = run_cli("raw-tree", client_bin, ["--token-file", token_path, sock_path, "raw", '{"op":"tree"}'])
            assert rc == 0 and raw_tree.get("ok") and "elements" in raw_tree, (rc, raw_tree)
            rc, raw_dlg = run_cli("raw-dialog", client_bin, ["--token-file", token_path, sock_path, "raw", '{"op":"dialog"}'])
            assert rc != 0 and raw_dlg == {"ok": False, "error": "Permission_Denied"}, (rc, raw_dlg)
            rc, raw_ans = run_cli("raw-dialog-answer", client_bin, [sock_path, "raw", '{"op":"dialog-answer","cancel":true}'], env=env_tok)
            assert rc != 0 and raw_ans == {"ok": False, "error": "Permission_Denied"}, (rc, raw_ans)

            for denied_args in (
                [sock_path, "preview", "10", "set_title", "1", "text", "No"],
                [sock_path, "commit", "10", "set_title", "1", "text", "No"],
                [sock_path, "invoke", "30", "activate"],
                [sock_path, "capture"],
            ):
                rc, resp = run_cli(f"deny-{denied_args[1]}", client_bin, denied_args, env=env_tok)
                assert rc != 0 and resp == {"ok": False, "error": "Permission_Denied"}, (denied_args, rc, resp)

            print("step 3: read-only preview token", flush=True)
            rc, resp = run_cli("preview-ok", client_bin, ["--token-file", preview_tok_path, sock_path, "preview", "10", "set_title", "1", "text", "Draft"])
            assert rc == 0 and resp.get("ok"), (rc, resp)
            rc, resp = run_cli("preview-deny-commit", client_bin, ["--token-file", preview_tok_path, sock_path, "commit", "10", "set_title", "1", "text", "Draft"])
            assert rc != 0 and resp == {"ok": False, "error": "Permission_Denied"}, (rc, resp)

            print("step 4: edit-scoped commit and inspect update", flush=True)
            rc, resp = run_cli("edit-commit", client_bin, ["--token-file", edit_tok_path, sock_path, "commit", "10", "set_title", "1", "text", "Authorized Edit"])
            assert rc == 0 and resp.get("ok"), (rc, resp)
            rc, insp = run_cli("post-edit-inspect", client_bin, ["--token-file", token_path, sock_path, "inspect"])
            assert rc == 0 and text_by_role(insp, "doc.title") == "Authorized Edit", (rc, insp)

            print("step 5: persistent holder connection count (1 -> 2 -> 1)", flush=True)
            h1 = start_holder(holder_bin, token_path, sock_path)
            holders.append(h1)
            rc, insp = run_cli("count-2-inspect", client_bin, ["--token-file", token_path, sock_path, "inspect"])
            assert rc == 0 and text_by_role(insp, "agent.status") == "Agents connected: 2", (rc, insp)

            stop_holder(h1)
            holders.clear()
            deadline = time.time() + 3.0
            last = ""
            while time.time() < deadline:
                rc, insp = run_cli("count-1-inspect", client_bin, ["--token-file", token_path, sock_path, "inspect"])
                last = text_by_role(insp, "agent.status")
                if last == "Agents connected: 1":
                    break
                time.sleep(0.05)
            assert last == "Agents connected: 1", last

            print(f"ALL DRIVER-PERMISSIONS SCENARIOS PASSED ({env['SDL_VIDEODRIVER']})", flush=True)
        except Exception:
            if proc.poll() is None:
                proc.kill()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    pass
            print(f"app stdout={drain_queue(out_q)!r} stderr={drain_queue(err_q)!r}", flush=True)
            raise
        finally:
            for h in holders:
                stop_holder(h)
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3)
        if os.name != "nt":
            assert not os.path.exists(token_path), "token file should be cleaned up on exit"


if __name__ == "__main__":
    main()
