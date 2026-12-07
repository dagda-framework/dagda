#!/usr/bin/env python3
"""AT-SPI2 check that an open command palette (#246) is modal on Linux.

The Linux adapter does not expose the palette's own nodes yet, so while it
is open every AT-SPI request that would activate, focus, select or edit an
app node must be refused (and nothing dispatched); once it closes, the same
requests reach the app. Runs in an isolated dbus-run-session with its own
at-spi2-registryd, on SDL_VIDEODRIVER=dummy and offscreen.
"""

import json
import os
import runpy
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
EXAMPLE = ROOT / "examples" / "command-palette"
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
A11Y = runpy.run_path(str(ROOT / "examples/accessibility/tests/acceptance_test.py"))

SLIDE_PLAN = "12"
NOTES = "30"


def worker(bin_path: Path, video_driver: str) -> None:
    import gi

    gi.require_version("Atspi", "2.0")
    from gi.repository import Atspi

    reg_proc = subprocess.Popen([A11Y["find_registryd"](), "--dbus-name=org.a11y.atspi.Registry"],
                                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    reg_err = A11Y["start_stderr_collector"](reg_proc.stderr)
    try:
        A11Y["wait_for_registry"](reg_proc, reg_err, timeout=8.0)
        with tempfile.TemporaryDirectory(prefix="dagda-palette-atspi-") as td:
            sock = os.path.join(td, "x.sock")
            env = os.environ.copy()
            env["SDL_VIDEODRIVER"] = video_driver
            env["SDL_AUDIODRIVER"] = "dummy"
            env.pop("NO_AT_BRIDGE", None)
            proc = subprocess.Popen([str(bin_path), "--socket", sock, "--control-stdin"],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
            q = A11Y["start_reader"](proc.stdout)
            err = A11Y["start_stderr_collector"](proc.stderr)
            read_until = A11Y["read_until"]
            try:
                read_until(proc, q, lambda l: l == "READY", timeout=15.0, err_lines=err)

                def control(line):
                    proc.stdin.write((line + "\n").encode("utf-8"))
                    proc.stdin.flush()
                    read_until(proc, q, lambda l: l.startswith("CONTROL_OK"), timeout=5.0, err_lines=err)

                def call(req):
                    return A11Y["driver_call"](sock, req)

                def status():
                    els = {e["role"]: e for e in call({"op": "inspect"})["elements"]}
                    return els["deck.status"]["text"]

                # The app registers with the bus shortly after READY.
                app, names = None, []
                deadline = time.monotonic() + 10.0
                while app is None and time.monotonic() < deadline:
                    desktop = Atspi.get_desktop(0)
                    names = []
                    for i in range(desktop.get_child_count()):
                        c = desktop.get_child_at_index(i)
                        names.append(c.get_name() if c is not None else None)
                        if c is not None and "Command Palette" in (c.get_name() or "") and c.get_child_count() > 0:
                            app = c
                    if app is None:
                        time.sleep(0.1)
                assert app is not None, f"app not on the AT-SPI bus: {names!r} stderr={err!r}"
                win = app.get_child_at_index(0)
                nodes = {}
                for i in range(win.get_child_count()):
                    ch = win.get_child_at_index(i)
                    if ch.get_accessible_id():
                        nodes[ch.get_accessible_id()] = ch
                plan, notes = nodes[SLIDE_PLAN], nodes[NOTES]
                assert status().startswith("slide=1 "), status()

                # Open: every request on an app node is refused.
                control("key ctrl+shift+p")
                assert call({"op": "palette"})["surface"] == "commands"
                assert not Atspi.Action.do_action(plan, 0)
                assert not Atspi.Component.grab_focus(plan)
                assert not Atspi.Component.grab_focus(notes)
                assert not Atspi.EditableText.set_text_contents(notes, "Changed")
                assert not Atspi.Text.set_caret_offset(notes, 2)
                assert call({"op": "palette"})["surface"] == "commands"
                assert status().startswith("slide=1 "), status()
                focus = call({"op": "focus"})
                assert not any(p["id"] in (12, 30) for p in focus.get("path") or []), focus
                els = {e["role"]: e for e in call({"op": "inspect"})["elements"]}
                assert els["editor.notes"]["text"] == "Speaker notes", els["editor.notes"]

                # Closed: the same press reaches the app.
                control("key escape")
                assert call({"op": "palette"})["surface"] == "closed"
                assert Atspi.Action.do_action(plan, 0)
                assert status().startswith("slide=2 "), status()
                proc.stdin.write(b"quit\n")
                proc.stdin.flush()
                proc.wait(timeout=5.0)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=3.0)
    finally:
        reg_proc.terminate()
        try:
            reg_proc.wait(timeout=3.0)
        except subprocess.TimeoutExpired:
            reg_proc.kill()


def main() -> int:
    if len(sys.argv) == 4 and sys.argv[1] == "--worker":
        worker(Path(sys.argv[2]), sys.argv[3])
        return 0
    with tempfile.TemporaryDirectory(prefix="dagda-palette-atspi-bin-") as td:
        bin_path = Path(td) / "command-palette"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{bin_path}"], check=True, cwd=ROOT)
        for drv in ("dummy", "offscreen"):
            subprocess.run(["dbus-run-session", "--", "bash", "-c",
                            'export AT_SPI_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"; exec "$@"', "runner",
                            sys.executable, str(Path(__file__).resolve()), "--worker", str(bin_path), drv],
                           check=True, cwd=ROOT, timeout=120)
            print(f"PASS [{drv}]: AT-SPI requests on app nodes are refused while the palette is open")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
