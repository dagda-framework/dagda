#!/usr/bin/env python3
"""AT-SPI2 check that inline images reach screen readers by their alt text.

Each inline image with alt text is an AT-SPI image (ATSPI_ROLE_IMAGE) child of
its paragraph, named by its alt, with the Image interface reporting the same
description and the image's extents. The fixture's "build chart" image does
not resolve and is still exposed, so a missing image is announced. Runs in an
isolated dbus-run-session with its own at-spi2-registryd, on
SDL_VIDEODRIVER=dummy and offscreen.
"""

import os
import runpy
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
EXAMPLE = ROOT / "examples" / "markdown-view"
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
A11Y = runpy.run_path(str(ROOT / "examples/accessibility/tests/acceptance_test.py"))

ALTS = {"ok", "star", "build chart"}


def worker(bin_path: Path, video_driver: str) -> None:
    import gi

    gi.require_version("Atspi", "2.0")
    from gi.repository import Atspi

    reg_proc = subprocess.Popen([A11Y["find_registryd"](), "--dbus-name=org.a11y.atspi.Registry"],
                                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    reg_err = A11Y["start_stderr_collector"](reg_proc.stderr)
    try:
        A11Y["wait_for_registry"](reg_proc, reg_err, timeout=8.0)
        with tempfile.TemporaryDirectory(prefix="dagda-md-atspi-") as td:
            sock = os.path.join(td, "x.sock")
            env = os.environ.copy()
            env["SDL_VIDEODRIVER"] = video_driver
            env["SDL_AUDIODRIVER"] = "dummy"
            env.pop("NO_AT_BRIDGE", None)
            proc = subprocess.Popen([str(bin_path), "--socket", sock, "--control-stdin"],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
            q = A11Y["start_reader"](proc.stdout)
            err = A11Y["start_stderr_collector"](proc.stderr)
            try:
                A11Y["read_until"](proc, q, lambda l: l == "READY", timeout=15.0, err_lines=err)

                # The app registers with the bus shortly after READY.
                app, names = None, []
                deadline = time.monotonic() + 10.0
                while app is None and time.monotonic() < deadline:
                    desktop = Atspi.get_desktop(0)
                    names = []
                    for i in range(desktop.get_child_count()):
                        c = desktop.get_child_at_index(i)
                        names.append(c.get_name() if c is not None else None)
                        if c is not None and "Markdown View" in (c.get_name() or "") and c.get_child_count() > 0:
                            app = c
                    if app is None:
                        time.sleep(0.1)
                assert app is not None, f"app not on the AT-SPI bus: {names!r} stderr={err!r}"

                images = {}

                def walk(node, depth=0):
                    if node is None or depth > 12:
                        return
                    for i in range(node.get_child_count()):
                        ch = node.get_child_at_index(i)
                        if ch is None:
                            continue
                        if ch.get_role() == Atspi.Role.IMAGE:
                            images[ch.get_name()] = (ch, node, i)
                        walk(ch, depth + 1)

                walk(app)
                assert ALTS <= set(images), f"image nodes {sorted(images)!r}, want {sorted(ALTS)!r}"
                for alt in ALTS:
                    img, parent, index = images[alt]
                    assert img.get_role_name() == "image", img.get_role_name()
                    assert img.get_index_in_parent() == index, (alt, img.get_index_in_parent(), index)
                    assert img.get_parent() == parent, alt
                    assert img.get_child_count() == 0, alt
                    assert "\ufffc" in Atspi.Text.get_text(parent, 0, -1), alt
                    assert Atspi.Image.get_image_description(img) == alt, Atspi.Image.get_image_description(img)
                    ext = Atspi.Image.get_image_extents(img, Atspi.CoordType.WINDOW)
                    assert ext.width > 0 and ext.height > 0, (alt, ext.width, ext.height)
                    states = img.get_state_set()
                    assert not states.contains(Atspi.StateType.FOCUSABLE), alt
                    assert img.get_action_iface() is None, alt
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
    with tempfile.TemporaryDirectory(prefix="dagda-md-atspi-bin-") as td:
        bin_path = Path(td) / "markdown-view"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{bin_path}"], check=True, cwd=ROOT)
        for drv in ("dummy", "offscreen"):
            subprocess.run(["dbus-run-session", "--", "bash", "-c",
                            'export AT_SPI_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"; exec "$@"', "runner",
                            sys.executable, str(Path(__file__).resolve()), "--worker", str(bin_path), drv],
                           check=True, cwd=ROOT, timeout=120)
            print(f"PASS [{drv}]: inline images are AT-SPI images named by their alt text")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
