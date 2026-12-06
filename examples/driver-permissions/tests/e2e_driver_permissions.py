#!/usr/bin/env python3
"""End-to-end process fixture for GH #175: authenticated driver & scoped permissions."""

import json
import os
import pathlib
import socket
import stat
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / ("odin.ps1" if os.name == "nt" else "odin.sh"))
EXAMPLE = ROOT / "examples" / "driver-permissions"
CLIENT = ROOT / "examples" / "dagda-client"


class DriverClient:
    def __init__(self, sock_path: str) -> None:
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(5.0)
        self.sock.connect(sock_path)
        self.buf = b""

    def call(self, req: dict) -> dict:
        self.sock.sendall((json.dumps(req) + "\n").encode("utf-8"))
        while b"\n" not in self.buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise EOFError("driver socket closed")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line.decode("utf-8"))

    def close(self) -> None:
        self.sock.close()


def wait_ready(sock_path: str, token_path: str, proc: subprocess.Popen, timeout: float = 10.0) -> str:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"app exited early with {proc.returncode}")
        if os.path.exists(sock_path) and os.path.exists(token_path):
            tok = pathlib.Path(token_path).read_text(encoding="utf-8").strip()
            if len(tok) == 64:
                return tok
        time.sleep(0.05)
    raise TimeoutError("driver socket or token file never came up")


def text_by_role(resp: dict, role: str) -> str:
    for el in resp.get("elements", []):
        if el.get("role") == role:
            return el.get("text", "")
    raise AssertionError(f"role {role!r} not found in {resp}")


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="dagda-perm-e2e-") as tmp:
        ext = ".exe" if os.name == "nt" else ""
        binary = os.path.join(tmp, f"driver-permissions{ext}")
        client_bin = os.path.join(tmp, f"dagda-client{ext}")
        subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"])
        subprocess.check_call([ODIN, "build", str(CLIENT), f"-collection:dagda={ROOT}", f"-out:{client_bin}"])

        sock_path = os.path.join(tmp, "driver.sock")
        token_path = os.path.join(tmp, "launch.token")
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
        try:
            launch_token = wait_ready(sock_path, token_path, proc)
            if os.name != "nt":
                mode = stat.S_IMODE(os.lstat(token_path).st_mode)
                assert mode == 0o600, f"expected 0600 token file, got {oct(mode)}"

            # 1. Unauthenticated client is rejected with Unauthorized.
            unauth = DriverClient(sock_path)
            resp = unauth.call({"op": "inspect"})
            assert resp == {"ok": False, "error": "Unauthorized"}, resp
            resp = unauth.call({"op": "auth", "token": "wrong-token"})
            assert resp == {"ok": False, "error": "Unauthorized"}, resp
            unauth.close()

            # 2. Per-launch inspect-only client authenticates, sees Agents connected: 1,
            #    and is refused preview, commit, invoke, capture, trace, and dialog-open.
            inspector = DriverClient(sock_path)
            resp = inspector.call({"op": "auth", "token": launch_token})
            assert resp.get("ok") and resp.get("scopes") == ["inspect"], resp

            insp = inspector.call({"op": "inspect"})
            assert insp.get("ok"), insp
            assert text_by_role(insp, "doc.title") == "Initial Title"
            assert text_by_role(insp, "agent.status") == "Agents connected: 1"

            # Registered view op "tree" is permitted under inspect scope, while "capture" is denied.
            tree = inspector.call({"op": "tree"})
            assert tree.get("ok") and "elements" in tree, tree

            for denied in (
                {"op": "preview", "id": 10, "edit": "set_title", "base_revision": 1, "argument": {"kind": "text", "text": "No"}},
                {"op": "commit", "id": 10, "edit": "set_title", "base_revision": 1, "argument": {"kind": "text", "text": "No"}},
                {"op": "invoke", "id": 30, "action": "activate"},
                {"op": "capture"},
                {"op": "trace"},
                {"op": "dialog-open"},
            ):
                r = inspector.call(denied)
                assert r == {"ok": False, "error": "Permission_Denied"}, (denied, r)

            # 3. Read-only preview client can preview without commit permission.
            previewer = DriverClient(sock_path)
            resp = previewer.call({"op": "auth", "token": "preview-only-secret-token"})
            assert resp.get("ok") and set(resp.get("scopes", [])) == {"inspect", "preview"}, resp
            r = previewer.call({"op": "preview", "id": 10, "edit": "set_title", "base_revision": 1, "argument": {"kind": "text", "text": "Draft"}})
            assert r.get("ok"), r
            r = previewer.call({"op": "commit", "id": 10, "edit": "set_title", "base_revision": 1, "argument": {"kind": "text", "text": "Draft"}})
            assert r == {"ok": False, "error": "Permission_Denied"}, r
            previewer.close()

            # 4. Edit-scoped client can commit edits and inspect updates.
            editor = DriverClient(sock_path)
            resp = editor.call({"op": "auth", "token": "edit-scoped-secret-token"})
            assert resp.get("ok") and set(resp.get("scopes", [])) == {"inspect", "edit"}, resp

            insp = inspector.call({"op": "inspect"})
            assert text_by_role(insp, "agent.status") == "Agents connected: 2"

            r = editor.call({"op": "commit", "id": 10, "edit": "set_title", "base_revision": 1, "argument": {"kind": "text", "text": "Authorized Edit"}})
            assert r.get("ok"), r

            insp = inspector.call({"op": "inspect"})
            assert text_by_role(insp, "doc.title") == "Authorized Edit"

            editor.close()
            # Give host loop a tick to observe disconnect and update agent count back to 1.
            deadline = time.time() + 2.0
            while time.time() < deadline:
                insp = inspector.call({"op": "inspect"})
                if text_by_role(insp, "agent.status") == "Agents connected: 1":
                    break
                time.sleep(0.03)
            assert text_by_role(insp, "agent.status") == "Agents connected: 1"
            inspector.close()

            # 5. Compiled dagda-client authenticates via --token-file and DAGDA_TOKEN_FILE
            #    on the same connection: permitted inspect succeeds, refused invoke fails with Permission_Denied.
            cli_ok = subprocess.run(
                [client_bin, "--token-file", token_path, sock_path, "inspect"],
                capture_output=True,
                text=True,
                check=False,
            )
            assert cli_ok.returncode == 0, (cli_ok.returncode, cli_ok.stdout, cli_ok.stderr)
            cli_insp = json.loads(cli_ok.stdout.strip())
            assert cli_insp.get("ok") and text_by_role(cli_insp, "doc.title") == "Authorized Edit", cli_insp

            cli_env = os.environ.copy()
            cli_env["DAGDA_TOKEN_FILE"] = token_path
            cli_deny = subprocess.run(
                [client_bin, sock_path, "invoke", "30", "activate"],
                capture_output=True,
                text=True,
                env=cli_env,
                check=False,
            )
            assert cli_deny.returncode != 0, (cli_deny.returncode, cli_deny.stdout, cli_deny.stderr)
            assert json.loads(cli_deny.stdout.strip()) == {"ok": False, "error": "Permission_Denied"}, cli_deny.stdout

            print(f"ALL DRIVER-PERMISSIONS SCENARIOS PASSED ({env['SDL_VIDEODRIVER']})")
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
        assert not os.path.exists(token_path), "token file should be cleaned up on exit"


if __name__ == "__main__":
    main()
