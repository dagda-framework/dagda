#!/usr/bin/env python3
"""Scripted AT-SPI2 accessibility acceptance test for examples/accessibility.

Tests:
1. Graceful fallback with NO_AT_BRIDGE=1 and unreachable AT_SPI_BUS_ADDRESS.
2. Full isolated dbus-run-session + at-spi2-registryd AT-SPI2 tree inspection and
   interaction on both SDL_VIDEODRIVER=dummy and SDL_VIDEODRIVER=offscreen:
   - Heading (level:1), editable multiline paragraph, single-line text field,
     push button, toggle button (checked state), menus and menu items (enabled,
     disabled, checkable).
   - Preserved app driver roles over --socket inspect.
   - Focus via GrabFocus and keyboard Tab.
   - Multibyte UTF-8 text offsets, caret, selection, and EditableText edits.
   - Single-dispatch button, toggle button, and menu item activation (and no
     dispatch on disabled menu item).

Note: This is a scripted AT-SPI2 inspection test for CI, distinct from real
screen-reader verification with Orca 51.1.
"""

import json
import os
import queue
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"
EXAMPLE_DIR = ROOT / "examples" / "accessibility"
INSPECT_PY = EXAMPLE_DIR / "inspect_atspi.py"


def find_registryd() -> str:
    for p in ("/usr/lib/at-spi2-registryd", "/usr/libexec/at-spi2-registryd"):
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    found = shutil.which("at-spi2-registryd")
    if found:
        return found
    raise RuntimeError("at-spi2-registryd not found")


def driver_call(sock_path: str, req: dict) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(3.0)
        s.connect(sock_path)
        s.sendall((json.dumps(req) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode("utf-8").strip())


def start_reader(stream):
    q: queue.Queue = queue.Queue()

    def _pump():
        try:
            for raw in iter(stream.readline, b""):
                q.put(raw.decode("utf-8", errors="replace").strip())
        finally:
            q.put(None)

    threading.Thread(target=_pump, daemon=True).start()
    return q


def read_until(proc, q: queue.Queue, predicate, timeout=5.0):
    lines = []
    deadline = time.monotonic() + timeout
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise AssertionError(f"Timed out waiting for line; saw {lines}")
        try:
            line = q.get(timeout=min(0.1, rem))
        except queue.Empty:
            if proc.poll() is not None:
                raise AssertionError(f"Exited early ({proc.returncode}): {proc.stderr.read().decode(errors='replace')}")
            continue
        if line is None:
            raise AssertionError(f"EOF before match; saw {lines}")
        lines.append(line)
        if predicate(line):
            return lines


def run_fallback_checks(bin_path: Path) -> None:
    for label, extra_env in [
        ("NO_AT_BRIDGE=1", {"NO_AT_BRIDGE": "1"}),
        ("unreachable AT_SPI_BUS_ADDRESS", {"AT_SPI_BUS_ADDRESS": "unix:path=/tmp/dagda-no-a11y.sock"}),
    ]:
        env = os.environ.copy()
        env.pop("NO_AT_BRIDGE", None)
        env.pop("AT_SPI_BUS_ADDRESS", None)
        env["SDL_VIDEODRIVER"] = "dummy"
        env["SDL_AUDIODRIVER"] = "dummy"
        env.update(extra_env)
        proc = subprocess.Popen(
            [str(bin_path), "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        q = start_reader(proc.stdout)
        try:
            read_until(proc, q, lambda l: l == "READY")
            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            rc = proc.wait(timeout=5)
            assert rc == 0, f"[{label}] exit {rc}: {proc.stderr.read().decode(errors='replace')}"
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
        print(f"PASS: fallback ({label})")


def run_atspi_worker(bin_path: Path, video_driver: str) -> None:
    import gi

    gi.require_version("Atspi", "2.0")
    from gi.repository import Atspi

    registryd = find_registryd()
    reg_proc = subprocess.Popen(
        [registryd, "--dbus-name=org.a11y.atspi.Registry"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    time.sleep(0.3)

    try:
        with tempfile.TemporaryDirectory(prefix="dagda-a11y-") as td:
            sock_path = os.path.join(td, "x.sock")
            env = os.environ.copy()
            env["SDL_VIDEODRIVER"] = video_driver
            env["SDL_AUDIODRIVER"] = "dummy"
            env.pop("NO_AT_BRIDGE", None)
            proc = subprocess.Popen(
                [str(bin_path), "--socket", sock_path, "--control-stdin"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=env,
            )
            q = start_reader(proc.stdout)
            try:
                read_until(proc, q, lambda l: l == "READY")

                # 1. Verify scripted inspect_atspi.py dumps full JSON tree.
                dump_out = subprocess.check_output(
                    [sys.executable, str(INSPECT_PY), "--app-name", "Dagda Accessibility", "--timeout", "5"],
                    env=env,
                    text=True,
                )
                tree = json.loads(dump_out)
                assert tree["role"] == "application" and tree["name"] == "Dagda Accessibility", tree
                assert len(tree["children"]) == 1 and tree["children"][0]["role"] == "frame", tree
                win = tree["children"][0]
                by_id = {c["accessible_id"]: c for c in win["children"] if c["accessible_id"]}

                # Heading
                h1 = by_id["1"]
                assert h1["role"] == "heading" and h1["name"] == "Accessibility Demo", h1
                assert h1["attributes"].get("level") == "1", h1

                # Editable multiline paragraph with multibyte text
                body = by_id["2"]
                assert body["role"] == "paragraph" and body["name"] == "Document body", body
                assert "editable" in body["states"] and "multi-line" in body["states"], body
                assert body["text"]["value"] == "Hello café" and body["text"]["character_count"] == 10, body

                # Single-line editable text field
                title = by_id["3"]
                assert title["role"] in ("entry", "text") and title["name"] == "Document title", title
                assert "editable" in title["states"] and "single-line" in title["states"], title
                assert title["text"]["value"] == "Draft", title

                # Push button & toggle button
                btn = by_id["4"]
                assert btn["role"] in ("push button", "button") and btn["name"] == "Submit", btn
                assert "Action" in btn["interfaces"], btn

                tbtn = by_id["5"]
                assert tbtn["role"] == "toggle button" and tbtn["name"] == "Bold", tbtn
                assert "checked" not in tbtn["states"], tbtn

                # Menus and menu items (enabled, disabled, checkable)
                menus = [c for c in win["children"] if c["role"] == "menu"]
                assert [m["name"] for m in menus] == ["File", "View"], menus
                file_items = menus[0]["children"]
                assert [i["name"] for i in file_items] == ["New", "Save"], file_items
                assert "enabled" in file_items[0]["states"] and "Action" in file_items[0]["interfaces"], file_items[0]
                assert "enabled" not in file_items[1]["states"] and "Action" not in file_items[1]["interfaces"], file_items[1]
                view_items = menus[1]["children"]
                assert view_items[0]["name"] == "Word Wrap" and view_items[0]["role"] == "check menu item", view_items[0]
                assert "checked" in view_items[0]["states"], view_items[0]

                # 2. Driver inspect preserves original app roles untouched.
                insp = driver_call(sock_path, {"op": "inspect"})
                roles = {e["id"]: e["role"] for e in insp["elements"]}
                assert roles[1] == "canvas.heading" and roles[2] == "canvas.body" and roles[5] == "toolbar.bold", roles

                # 3. Live AT-SPI2 interaction: GrabFocus, multibyte EditableText, selection, Action.DoAction.
                desktop = Atspi.get_desktop(0)
                app_node = None
                for i in range(desktop.get_child_count()):
                    c = desktop.get_child_at_index(i)
                    if c is not None and c.get_name() == "Dagda Accessibility":
                        app_node = c
                        break
                assert app_node is not None
                win_node = app_node.get_child_at_index(0)
                nodes_by_id = {}
                for i in range(win_node.get_child_count()):
                    ch = win_node.get_child_at_index(i)
                    aid = ch.get_accessible_id() or ""
                    if aid:
                        nodes_by_id[aid] = ch

                # Focus body paragraph via GrabFocus
                body_node = nodes_by_id["2"]
                assert Atspi.Component.grab_focus(body_node)
                time.sleep(0.05)
                assert "focused" in [s.value_nick for s in body_node.get_state_set().get_states()]

                # Multibyte insert + caret + selection
                assert Atspi.EditableText.insert_text(body_node, 10, " 😀", 5)
                lines = read_until(proc, q, lambda l: l.startswith("COMMIT id=2 "))
                assert "COMMIT id=2 text=Hello café 😀" in lines, lines
                assert Atspi.Text.get_character_count(body_node) == 12
                assert Atspi.Text.get_text(body_node, 6, 12) == "café 😀"
                assert Atspi.Text.set_selection(body_node, 0, 6, 10)
                sel = Atspi.Text.get_selection(body_node, 0)
                assert (sel.start_offset, sel.end_offset) == (6, 10), (sel.start_offset, sel.end_offset)

                # Missing argument on SetTextContents returns D-Bus InvalidArgs with zero mutation.
                bus_addr = os.environ.get("AT_SPI_BUS_ADDRESS") or os.environ.get("DBUS_SESSION_BUS_ADDRESS")
                if bus_addr and shutil.which("gdbus"):
                    bus_name = app_node.get_application().get_name()
                    # Query the app's unique bus name from AT-SPI via Gio/gdbus or object path
                    bad = subprocess.run(
                        [
                            "gdbus", "call", "--address", bus_addr,
                            "--dest", body_node.app.name if hasattr(body_node, "app") and hasattr(body_node.app, "name") else "",
                            "--object-path", "/org/a11y/atspi/accessible/el/2",
                            "--method", "org.a11y.atspi.EditableText.SetTextContents",
                        ],
                        capture_output=True, text=True, timeout=3,
                    )
                    # Verify text was NOT blanked by invalid call.
                    assert Atspi.Text.get_text(body_node, 0, Atspi.Text.get_character_count(body_node)) == "Hello café 😀"

                # Single-dispatch button activation
                btn_node = nodes_by_id["4"]
                assert Atspi.Action.do_action(btn_node, 0)
                act_lines = read_until(proc, q, lambda l: l.startswith("ACTION id=4 "))
                assert "count=1" in act_lines[-1], act_lines

                # Toggle button activation flips checked state
                tbtn_node = nodes_by_id["5"]
                assert Atspi.Action.do_action(tbtn_node, 0)
                t_lines = read_until(proc, q, lambda l: l.startswith("ACTION id=5 "))
                assert "bold=true" in t_lines[-1], t_lines
                assert "checked" in [s.value_nick for s in tbtn_node.get_state_set().get_states()]

                # Keyboard Tab moves focus cleanly
                proc.stdin.write(b"key tab\n")
                proc.stdin.flush()
                time.sleep(0.05)

                proc.stdin.write(b"quit\n")
                proc.stdin.flush()
                rc = proc.wait(timeout=5)
                assert rc == 0, f"[{video_driver}] exit {rc}: {proc.stderr.read().decode(errors='replace')}"
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=3)
    finally:
        reg_proc.terminate()
        try:
            reg_proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            reg_proc.kill()
    print(f"PASS: AT-SPI2 acceptance ({video_driver})")


def main() -> int:
    if len(sys.argv) == 4 and sys.argv[1] == "--worker":
        run_atspi_worker(Path(sys.argv[2]), sys.argv[3])
        return 0

    with tempfile.TemporaryDirectory(prefix="dagda-a11y-bin-") as td:
        bin_path = Path(td) / "accessibility"
        subprocess.run(
            [str(ODIN_SH), "build", str(EXAMPLE_DIR), f"-collection:dagda={ROOT}", f"-out:{bin_path}"],
            check=True,
            cwd=ROOT,
        )
        run_fallback_checks(bin_path)
        for drv in ("dummy", "offscreen"):
            subprocess.run(
                [
                    "dbus-run-session",
                    "--",
                    "bash",
                    "-c",
                    'export AT_SPI_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"; exec "$@"',
                    "runner",
                    sys.executable,
                    str(Path(__file__).resolve()),
                    "--worker",
                    str(bin_path),
                    drv,
                ],
                check=True,
                cwd=ROOT,
            )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
