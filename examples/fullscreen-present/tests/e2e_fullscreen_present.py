#!/usr/bin/env python3
"""Drives examples/fullscreen-present across two enter/exit fullscreen cycles.

Starts windowed on slide 3, activates Present to request current-display
borderless desktop fullscreen, observes the actual fullscreen transition via
both the app's on_fullscreen callback and SDL window-info, presses Escape to
exit, and verifies slide 3 remains selected and the prior windowed size (and
placement where the desktop exposes it reliably) returns. Repeats for a second
enter/exit cycle using bounded waits throughout.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/fullscreen-present/tests/e2e_fullscreen_present.py
    SDL_VIDEODRIVER=wayland python3 examples/fullscreen-present/tests/e2e_fullscreen_present.py
    SDL_VIDEODRIVER=x11 python3 examples/fullscreen-present/tests/e2e_fullscreen_present.py
"""

import argparse
import json
import os
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(os.environ["DAGDA_REPO"]).resolve() if os.environ.get("DAGDA_REPO") else Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")


def parse_window_info(line: str) -> dict:
    # CONTROL_OK window-info driver=wayland pos=unavailable win=800x500 output=800x500 density=1.0000 display_scale=1.0000 focused=1 fullscreen=0
    parts = dict(tok.split("=", 1) for tok in line.split()[2:])
    pos_raw = parts["pos"]
    if pos_raw == "unavailable":
        pos = None
    else:
        px, py = pos_raw.split(",")
        pos = (int(px), int(py))
    win_w, win_h = (int(v) for v in parts["win"].split("x"))
    out_w, out_h = (int(v) for v in parts["output"].split("x"))
    return {
        "driver": parts["driver"],
        "cursor": parts["cursor"],
        "pos": pos,
        "win": (win_w, win_h),
        "output": (out_w, out_h),
        "density": float(parts["density"]),
        "display_scale": float(parts["display_scale"]),
        "focused": parts.get("focused") == "1",
        "fullscreen": parts.get("fullscreen") == "1",
    }


class FixtureWindow:
    def __init__(self, binary: Path, client: Path, size: str, env: dict):
        self.client = client
        self.sock_dir = Path(tempfile.mkdtemp(prefix="dagda-fs-sock-"))
        self.socket = self.sock_dir / "fs.sock"
        args = [str(binary), "--size", size, "--control-stdin", "--socket", str(self.socket)]
        self.proc = subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        self.fd = self.proc.stdout.fileno()
        self.buf = bytearray()
        self.requests: list[tuple[int, int]] = []
        self.observed: list[tuple[int, int]] = []
        self.errors: list[str] = []

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.write(b"quit\n")
                self.proc.stdin.flush()
                self.proc.wait(timeout=3)
            except (OSError, subprocess.TimeoutExpired):
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait(timeout=3)
        for stream in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            try:
                stream.close()
            except OSError:
                pass
        shutil.rmtree(self.sock_dir, ignore_errors=True)

    def _read_line(self, deadline: float) -> str:
        while True:
            nl = self.buf.find(b"\n")
            if nl >= 0:
                raw = bytes(self.buf[:nl])
                del self.buf[: nl + 1]
                return raw.decode("utf-8")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"timed out waiting for stdout line; partial={bytes(self.buf)!r}")
            ready, _, _ = select.select([self.fd], [], [], remaining)
            if ready:
                chunk = os.read(self.fd, 4096)
                if not chunk:
                    stderr = self.proc.stderr.read().decode("utf-8", errors="replace")
                    raise EOFError(f"window exited unexpectedly (rc={self.proc.poll()}): {stderr.strip()}")
                self.buf.extend(chunk)

    def _note(self, line: str) -> bool:
        if line.startswith("CONTROL_"):
            if line.startswith("CONTROL_ERR"):
                self.errors.append(line)
            return True
        if line.startswith("REQUEST "):
            kv = dict(tok.split("=", 1) for tok in line.split()[1:])
            self.requests.append((int(kv["fullscreen"]), int(kv["slide"])))
        elif line.startswith("FULLSCREEN "):
            kv = dict(tok.split("=", 1) for tok in line.split()[1:])
            self.observed.append((int(kv["active"]), int(kv["slide"])))
        return False

    def wait_ready(self, timeout: float = 5.0):
        deadline = time.monotonic() + timeout
        while True:
            line = self._read_line(deadline)
            self._note(line)
            if line == "READY":
                return

    def send_control(self, cmd: str, timeout: float = 5.0) -> str:
        deadline = time.monotonic() + timeout
        self.proc.stdin.write((cmd + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        while True:
            line = self._read_line(deadline)
            if self._note(line):
                return line

    def window_info(self, timeout: float = 5.0) -> dict:
        resp = self.send_control("window-info", timeout=timeout)
        if not resp.startswith("CONTROL_OK window-info "):
            raise AssertionError(f"window-info failed: {resp}")
        return parse_window_info(resp)

    def wait_for_cursor(self, shape: str, timeout: float):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            info = self.window_info(timeout=max(0.1, deadline - time.monotonic()))
            if info["cursor"] == shape:
                return
            time.sleep(0.04)
        raise AssertionError(f"expected cursor={shape}, last window-info={info}")

    def wait_for_settled_window(self, timeout: float = 2.0) -> dict:
        """Wait briefly for initial WM geometry/placement to settle (bounded)."""
        deadline = time.monotonic() + timeout
        prev = self.window_info(timeout=max(0.2, deadline - time.monotonic()))
        stable_since = time.monotonic()
        while time.monotonic() < deadline:
            time.sleep(0.05)
            cur = self.window_info(timeout=max(0.2, deadline - time.monotonic()))
            if cur["win"] == prev["win"] and cur["pos"] == prev["pos"] and cur["fullscreen"] == prev["fullscreen"]:
                if time.monotonic() - stable_since >= 0.15:
                    return cur
            else:
                prev = cur
                stable_since = time.monotonic()
        return prev

    def call_client(self, *args: str, timeout: float = 5.0) -> dict:
        done = subprocess.run([str(self.client), str(self.socket), *args], capture_output=True, text=True, timeout=timeout)
        try:
            return json.loads(done.stdout)
        except json.JSONDecodeError as exc:
            raise AssertionError(f"unreadable dagda-client reply: stdout={done.stdout!r} stderr={done.stderr!r}") from exc

    def inspect_elements(self) -> list[dict]:
        resp = self.call_client("inspect")
        assert resp.get("ok") is True, resp
        return resp["elements"]

    def role_text(self, role: str) -> str:
        els = [e for e in self.inspect_elements() if e.get("role") == role]
        assert len(els) == 1, f"expected 1 {role}, got {els}"
        return els[0]["text"]

    def has_menu_titles(self) -> bool:
        return any(e.get("role") == "menu.title" for e in self.inspect_elements())

    def wait_for_fullscreen(
        self,
        want_fullscreen: bool,
        want_obs_count: int,
        want_status: str,
        want_win: tuple[int, int] | None = None,
        timeout: float = 5.0,
    ) -> dict:
        deadline = time.monotonic() + timeout
        last_info = None
        last_status = None
        while time.monotonic() < deadline:
            last_info = self.window_info(timeout=max(0.2, deadline - time.monotonic()))
            last_status = self.role_text("deck.status")
            size_ok = want_win is None or last_info["win"] == want_win
            if (
                last_info["fullscreen"] is want_fullscreen
                and len(self.observed) >= want_obs_count
                and self.observed[-1] == (1 if want_fullscreen else 0, 3)
                and last_status == want_status
                and size_ok
            ):
                return last_info
            time.sleep(0.03)
        raise TimeoutError(
            f"timed out waiting for fullscreen={want_fullscreen} obs_count>={want_obs_count} "
            f"status={want_status!r} win={want_win}; got info={last_info} status={last_status!r} "
            f"observed={self.observed} requests={self.requests}"
        )


def format_pos(pos) -> str:
    return f"{pos[0]},{pos[1]}" if pos is not None else "unavailable"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--size", default="800x500", help="initial windowed WxH")
    parser.add_argument("--timeout", type=float, default=5.0, help="per-transition bounded wait in seconds")
    parser.add_argument("--driver", help="explicit SDL_VIDEODRIVER override (e.g. dummy, offscreen, wayland, x11)")
    opts = parser.parse_args()

    env = dict(os.environ)
    if opts.driver:
        env["SDL_VIDEODRIVER"] = opts.driver
    else:
        env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")

    with tempfile.TemporaryDirectory(prefix="dagda-fs-build-") as tmp:
        binary = Path(tmp) / "fullscreen-present"
        client = Path(tmp) / "dagda-client"
        subprocess.check_call([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"], cwd=ROOT)
        subprocess.check_call([ODIN, "build", "examples/dagda-client", f"-collection:dagda={ROOT}", f"-out:{client}"], cwd=ROOT)

        win = FixtureWindow(binary, client, opts.size, env)
        try:
            win.wait_ready(timeout=opts.timeout)
            initial = win.wait_for_settled_window(timeout=min(opts.timeout, 1.5))
            driver = initial["driver"]

            # On backends that expose reliable global window coordinates (X11/Cocoa/Windows),
            # also check that placement restores across fullscreen cycles. On Wayland, global
            # coordinates are intentionally unavailable (pos=unavailable); on dummy/offscreen,
            # placement is synthetic.
            check_placement = initial["pos"] is not None and driver in ("x11", "cocoa", "windows")
            if check_placement:
                # Re-read settled placement after a deliberate move-window if possible.
                mv = win.send_control("move-window 120 90", timeout=opts.timeout)
                if mv.startswith("CONTROL_OK"):
                    initial = win.wait_for_settled_window(timeout=min(opts.timeout, 1.0))

            assert not initial["fullscreen"], f"expected initial windowed state, got {initial}"
            assert win.role_text("deck.slide") == "Slide 3"
            assert win.role_text("deck.status") == "slide=3 mode=edit fullscreen=0"
            assert win.has_menu_titles(), "expected menu bar visible in edit mode"

            cycle_reports = []
            for cycle in (1, 2):
                # Trigger Present via separate dagda-client on cycle 1 and via button click on cycle 2.
                if cycle == 1:
                    present_els = [e for e in win.inspect_elements() if e.get("role") == "deck.present"]
                    assert len(present_els) == 1, present_els
                    inv = win.call_client("invoke", str(present_els[0]["id"]), "activate")
                    assert inv.get("ok") is True, inv
                else:
                    present_els = [e for e in win.inspect_elements() if e.get("role") == "deck.present"]
                    assert len(present_els) == 1, present_els
                    box = present_els[0]["bounds"]
                    win.send_control(f"click {box['x'] + box['width'] / 2:g} {box['y'] + box['height'] / 2:g}", timeout=opts.timeout)

                fs_info = win.wait_for_fullscreen(
                    want_fullscreen=True,
                    want_obs_count=cycle * 2 - 1,
                    want_status="slide=3 mode=present fullscreen=1",
                    timeout=opts.timeout,
                )
                assert not win.has_menu_titles(), "expected menu bar hidden in present mode"
                assert win.role_text("deck.slide") == "Slide 3"

                if cycle == 1:
                    # The driver opened Present without moving the mouse. Polling
                    # window-info does not send motion or request a frame rebuild.
                    win.wait_for_cursor("Hidden", opts.timeout)
                    moved_at = time.monotonic()
                    assert win.send_control("move 320 150").startswith("CONTROL_OK")
                    win.wait_for_cursor("Default", opts.timeout)
                    win.wait_for_cursor("Hidden", opts.timeout)
                    assert time.monotonic() - moved_at >= 1.9, "move did not restart the two-second idle timer"
                    cycle_reports.append("idle -> Hidden, move -> Default, idle -> Hidden")

                # Exit Present mode with Escape; app owns Escape and requests leaving fullscreen.
                win.send_control("key escape", timeout=opts.timeout)
                restored = win.wait_for_fullscreen(
                    want_fullscreen=False,
                    want_obs_count=cycle * 2,
                    want_status="slide=3 mode=edit fullscreen=0",
                    want_win=initial["win"],
                    timeout=opts.timeout,
                )
                win.wait_for_cursor("Default", opts.timeout)
                assert win.has_menu_titles(), "expected menu bar restored in edit mode"
                assert win.role_text("deck.slide") == "Slide 3"

                placement_note = "not exposed"
                if check_placement:
                    assert restored["pos"] == initial["pos"], (
                        f"cycle {cycle}: placement changed from {initial['pos']} to {restored['pos']} on {driver}"
                    )
                    placement_note = f"restored {format_pos(restored['pos'])}"
                elif restored["pos"] is not None:
                    placement_note = f"reported {format_pos(restored['pos'])} (synthetic/unchecked on {driver})"

                cycle_reports.append(
                    f"cycle {cycle}: fs={fs_info['win'][0]}x{fs_info['win'][1]} (fullscreen=1) -> "
                    f"restored={restored['win'][0]}x{restored['win'][1]} (fullscreen=0, placement={placement_note})"
                )

            assert len(win.observed) == 4, f"expected 4 observed transitions, got {win.observed}"
            assert win.observed == [(1, 3), (0, 3), (1, 3), (0, 3)], win.observed
            assert not win.errors, f"control errors: {win.errors}"

            quit_resp = win.send_control("quit", timeout=opts.timeout)
            assert quit_resp == "CONTROL_OK quit", quit_resp
            rc = win.proc.wait(timeout=opts.timeout)
            assert rc == 0, f"expected clean exit 0, got {rc}"

            print(
                f"PASS  fullscreen-present backend={driver} "
                f"initial={initial['win'][0]}x{initial['win'][1]} pos={format_pos(initial['pos'])}"
            )
            for line in cycle_reports:
                print(f"      {line}")
            return 0
        finally:
            win.close()


if __name__ == "__main__":
    sys.exit(main())
