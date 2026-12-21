#!/usr/bin/env python3
"""End-to-end driver test for examples/custom-titlebar (#448).

Verifies:
1. Chat mode: inspect reports drag region, window buttons, and search field;
   "title-bar" op reports custom mode, active state, and regions.
2. Typing into the search field inside the drag strip updates the field text
   and status readout.
3. Invoking the maximize button toggles the reported maximized state (and
   restores on second invoke).
4. Invoking the minimize button updates minimized state.
5. Switching to Document mode at runtime (via mode.toggle) exposes the menu_bar
   region inside the strip and places menu.title elements inside its bounds;
   invoking a menu item reaches App.handle.
6. Invoking the close button closes the app cleanly with exit code 0.
"""

import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
IS_WIN = sys.platform == "win32"


def odin_cmd() -> list[str]:
    if IS_WIN:
        env_odin = os.environ.get("ODIN") or os.environ.get("DAGDA_ODIN_EXE")
        if env_odin:
            return [env_odin]
        tools_dir = ROOT / ".tools"
        for p in sorted(tools_dir.glob("odin-*/odin.exe")):
            return [str(p)]
        return ["odin"]
    return [str(ROOT / "scripts" / "odin.sh")]


def build_binaries(build_dir: Path) -> tuple[Path, Path]:
    ext = ".exe" if IS_WIN else ""
    app_bin = build_dir / f"custom-titlebar{ext}"
    cli_bin = build_dir / f"dagda-client{ext}"
    base = odin_cmd()
    subprocess.run(
        base + ["build", str(ROOT / "examples" / "custom-titlebar"), f"-collection:dagda={ROOT}", f"-out:{app_bin}"],
        cwd=ROOT,
        check=True,
    )
    subprocess.run(
        base + ["build", str(ROOT / "examples" / "dagda-client"), f"-collection:dagda={ROOT}", f"-out:{cli_bin}"],
        cwd=ROOT,
        check=True,
    )
    return app_bin, cli_bin


def client_cmd(cli_bin: Path, sock_path: str, *args: str) -> dict:
    res = subprocess.run(
        [str(cli_bin), sock_path, *args],
        capture_output=True,
        text=True,
        check=True,
        timeout=10,
    )
    return json.loads(res.stdout.strip())


def raw_request(cli_bin: Path, sock_path: str, req: dict) -> dict:
    return client_cmd(cli_bin, sock_path, "raw", json.dumps(req, separators=(",", ":")))


def wait_for_socket(cli_bin: Path, sock_path: str, proc: subprocess.Popen, out_path: Path, timeout: float = 20.0) -> None:
    # Connect only once the app has printed "Listening", as the other Windows
    # e2e tests do, then retry inspect until the first frame answers.
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"app exited early ({proc.returncode})")
        if "Listening" in out_path.read_text(encoding="utf-8", errors="replace"):
            break
        time.sleep(0.05)
    else:
        raise TimeoutError("app never printed Listening")
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"app exited early ({proc.returncode})")
        try:
            res = subprocess.run(
                [str(cli_bin), sock_path, "inspect"],
                capture_output=True,
                text=True,
                timeout=5,
            )
        except subprocess.TimeoutExpired:
            continue
        if res.returncode == 0:
            try:
                if json.loads(res.stdout.strip()).get("ok"):
                    return
            except json.JSONDecodeError:
                pass
        time.sleep(0.05)
    raise TimeoutError(f"timed out waiting for driver socket {sock_path}")


def find_by_role(elements: list[dict], role: str) -> dict:
    for el in elements:
        if el.get("role") == role:
            return el
    raise AssertionError(f"element with role {role!r} not found in {[e.get('role') for e in elements]}")


def main() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="dagda-tb-e2e-"))
    proc = None
    out_path = tmp / "app-stdout.txt"
    err_path = tmp / "app-stderr.txt"
    out_f = err_f = None
    try:
        app_bin, cli_bin = build_binaries(tmp)
        sock_path = str(tmp / "app.sock")
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_RENDER_DRIVER", "software")

        # 0. Verify headless --snap works for both modes.
        chat_png = tmp / "chat.png"
        doc_png = tmp / "doc.png"
        subprocess.run([str(app_bin), "--mode", "chat", "--snap", str(chat_png)], env=env, check=True, timeout=15)
        subprocess.run([str(app_bin), "--mode", "document", "--snap", str(doc_png)], env=env, check=True, timeout=15)
        assert chat_png.stat().st_size > 100, "chat.png empty"
        assert doc_png.stat().st_size > 100, "doc.png empty"

        # 1. Start live app with socket + control-stdin. Its output goes to
        # files: an undrained pipe can block the app on Windows.
        out_f = open(out_path, "wb")
        err_f = open(err_path, "wb")
        proc = subprocess.Popen(
            [str(app_bin), "--mode", "chat", "--socket", sock_path, "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=out_f,
            stderr=err_f,
            text=True,
            env=env,
        )
        wait_for_socket(cli_bin, sock_path, proc, out_path)

        # Inspect reports drag region, window buttons, and search field.
        insp = client_cmd(cli_bin, sock_path, "inspect")
        assert insp["ok"], insp
        els = insp["elements"]
        drag_el = find_by_role(els, "titlebar.drag")
        assert drag_el.get("title_bar") == "drag", drag_el
        min_el = find_by_role(els, "window.minimize")
        assert min_el.get("title_bar") == "window_minimize", min_el
        max_el = find_by_role(els, "window.maximize")
        assert max_el.get("title_bar") == "window_maximize", max_el
        cls_el = find_by_role(els, "window.close")
        assert cls_el.get("title_bar") == "window_close", cls_el
        search_el = find_by_role(els, "titlebar.search")
        assert "title_bar" not in search_el, search_el

        # "title-bar" op reports custom mode, active state, and regions.
        tb = raw_request(cli_bin, sock_path, {"op": "title-bar"})
        assert tb["ok"] and tb["mode"] == "custom" and tb["active"] is True, tb
        assert tb["maximized"] is False and tb["minimized"] is False, tb
        roles_in_op = {r["role"] for r in tb["regions"]}
        assert {"drag", "window_minimize", "window_maximize", "window_close"} <= roles_in_op, tb

        # 2. Click and type into the search field inside the drag strip.
        sb = search_el["bounds"]
        cx = int(sb["x"] + sb["width"] / 2)
        cy = int(sb["y"] + sb["height"] / 2)
        assert proc.stdin is not None
        proc.stdin.write(f"click {cx} {cy}\n")
        proc.stdin.write("text hello\n")
        proc.stdin.flush()
        deadline = time.monotonic() + 5.0
        typed = False
        while time.monotonic() < deadline:
            cur = find_by_role(client_cmd(cli_bin, sock_path, "inspect")["elements"], "titlebar.search")
            if cur.get("text") == "hello":
                typed = True
                break
            time.sleep(0.05)
        assert typed, "typing into search field inside drag strip did not update text"

        # 3. Invoke maximize -> toggles maximized=true; invoke again -> restored (maximized=false).
        inv = client_cmd(cli_bin, sock_path, "invoke", str(max_el["id"]), "activate")
        assert inv["ok"], inv
        tb = raw_request(cli_bin, sock_path, {"op": "title-bar"})
        assert tb["maximized"] is True, f"expected maximized=True, got {tb}"
        status_el = find_by_role(client_cmd(cli_bin, sock_path, "inspect")["elements"], "status.state")
        assert "maximized=true" in status_el["text"], status_el

        inv = client_cmd(cli_bin, sock_path, "invoke", str(max_el["id"]), "activate")
        assert inv["ok"], inv
        tb = raw_request(cli_bin, sock_path, {"op": "title-bar"})
        assert tb["maximized"] is False, f"expected maximized=False after restore, got {tb}"

        # 4. Invoke minimize -> updates minimized=true.
        inv = client_cmd(cli_bin, sock_path, "invoke", str(min_el["id"]), "activate")
        assert inv["ok"], inv
        tb = raw_request(cli_bin, sock_path, {"op": "title-bar"})
        assert tb["minimized"] is True, f"expected minimized=True, got {tb}"

        # 5. Switch to Document mode at runtime and verify menu bar inside the strip.
        toggle_el = find_by_role(client_cmd(cli_bin, sock_path, "inspect")["elements"], "mode.toggle")
        inv = client_cmd(cli_bin, sock_path, "invoke", str(toggle_el["id"]), "activate")
        assert inv["ok"], inv
        els = client_cmd(cli_bin, sock_path, "inspect")["elements"]
        menu_slot = find_by_role(els, "titlebar.menus")
        assert menu_slot.get("title_bar") == "menu_bar", menu_slot
        menu_titles = [e for e in els if e.get("role") == "menu.title"]
        assert len(menu_titles) >= 3, f"expected 3 menu titles in strip, got {menu_titles}"
        ms = menu_slot["bounds"]
        first_title = menu_titles[0]["bounds"]
        assert abs(first_title["x"] - ms["x"]) <= 1.0, f"menu title not inside strip slot: {first_title} vs {ms}"
        assert first_title["y"] >= ms["y"] - 1.0 and first_title["y"] + first_title["height"] <= ms["y"] + ms["height"] + 1.0, (first_title, ms)

        # Invoke a menu item and confirm it reaches App.handle.
        save_item = find_by_role(els, "menu.file.save")
        inv = client_cmd(cli_bin, sock_path, "invoke", str(save_item["id"]), "activate")
        assert inv["ok"], inv
        status_el = find_by_role(client_cmd(cli_bin, sock_path, "inspect")["elements"], "status.state")
        assert "cmd=file.save" in status_el["text"], status_el

        # 6. Invoke close button -> app exits cleanly with code 0.
        cls_el = find_by_role(client_cmd(cli_bin, sock_path, "inspect")["elements"], "window.close")
        inv = client_cmd(cli_bin, sock_path, "invoke", str(cls_el["id"]), "activate")
        assert inv["ok"], inv
        rc = proc.wait(timeout=5.0)
        assert rc == 0, f"expected clean exit 0 after invoking window.close, got {rc}"
        proc = None

        # 7. Partial repaint keeps the window buttons right: the maximize glyph
        # changes with the window state, so a click on it must repaint it.
        mb = max_el["bounds"]
        mx, my = int(mb["x"] + mb["width"] / 2), int(mb["y"] + mb["height"] / 2)
        dmg_env = dict(env, DAGDA_DAMAGE_CHECK="1")
        dmg = subprocess.run(
            [str(app_bin), "--mode", "chat", "--control-stdin"],
            input=f"click {mx} {my}\nwindow-info\nclick {mx} {my}\nwindow-info\nquit\n",
            capture_output=True,
            text=True,
            env=dmg_env,
            timeout=30,
        )
        assert dmg.returncode == 0 and "DAGDA_DAMAGE_CHECK FAILED" not in dmg.stdout + dmg.stderr, (
            f"damage check after maximize clicks: rc={dmg.returncode}\n{dmg.stdout[-1500:]}\n{dmg.stderr[-1500:]}"
        )

        print("PASS: custom-titlebar e2e")
        return 0
    except BaseException:
        for label, path in (("stdout", out_path), ("stderr", err_path)):
            if path.exists():
                text = path.read_text(encoding="utf-8", errors="replace")
                print(f"--- app {label} (last 3000 chars) ---\n{text[-3000:]}", file=sys.stderr)
        raise
    finally:
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                proc.kill()
        for f in (out_f, err_f):
            if f is not None:
                f.close()
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
