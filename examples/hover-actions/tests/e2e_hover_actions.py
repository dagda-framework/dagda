#!/usr/bin/env python3
"""End-to-end acceptance test for examples/hover-actions (#400).

Exercises reveal-on-hover row action toolbars (Edit, Delete, Pin, React) in a
variable-height virtual list through both --control-stdin pointer input and
dagda-client driver hover:
1. Initial frame has no action toolbar buttons and hover reports hovered=false.
2. Real pointer motion onto row 0 via --control-stdin reveals all 4 toolbar
   buttons in exactly 1 rebuild, and painted pixels change in the toolbar box.
3. Moving the pointer across 8 positions within row 0 (body label + all 4
   revealed buttons) causes 0 extra rebuilds and keeps the toolbar visible.
4. Clicking Pin updates the row; moving onto row 1 moves the toolbar in 1
   rebuild.
5. Wheel scrolling under a stationary pointer updates the hovered row and
   moves the toolbar to the newly exposed row under the pointer.
6. Clicking Delete removes the hovered row and updates hover to the row that
   slides under the still pointer.
7. Leaving the window (`leave`) clears hover and hides the toolbar.
8. Driver hover (`dagda-client <sock> hover <id>` / `hover` / `hover clear`)
   reaches the exact same callback and rebuild count (1 on change, 0 on
   repeat), and `invoke` activates a revealed toolbar action.
"""

import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"
EXAMPLE_DIR = ROOT / "examples" / "hover-actions"
CLIENT_DIR = ROOT / "examples" / "dagda-client"

ID_ACT_EDIT = 201
ID_ACT_DELETE = 202
ID_ACT_PIN = 203
ID_ACT_REACT = 204
ACTION_ROLES = {
    "message.action.edit",
    "message.action.delete",
    "message.action.pin",
    "message.action.react",
}


def odin_cmd() -> list[str]:
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        return ["odin"]
    return [str(ODIN_SH)]


def build_binaries(tmp: Path) -> tuple[Path, Path]:
    ext = ".exe" if os.name == "nt" else ""
    app_bin = tmp / f"hover-actions{ext}"
    client_bin = tmp / f"dagda-client{ext}"
    for src, out in ((EXAMPLE_DIR, app_bin), (CLIENT_DIR, client_bin)):
        cmd = odin_cmd() + ["build", str(src), f"-collection:dagda={ROOT}", f"-out:{out}"]
        res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
        if res.returncode != 0:
            raise AssertionError(f"build failed for {src}:\n{res.stdout}\n{res.stderr}")
    return app_bin, client_bin


def client_cmd(client_bin: Path, sock: str, *args: str) -> dict:
    proc = subprocess.run(
        [str(client_bin), sock, *args],
        capture_output=True,
        text=True,
        timeout=10.0,
    )
    if proc.returncode != 0:
        raise AssertionError(f"dagda-client {args} failed ({proc.returncode}): {proc.stdout!r} {proc.stderr!r}")
    return json.loads(proc.stdout.strip())


def inspect_all(client_bin: Path, sock: str) -> list[dict]:
    rep = client_cmd(client_bin, sock, "inspect")
    assert rep.get("ok"), rep
    return rep["elements"]


def frame_serial(client_bin: Path, sock: str) -> int:
    rep = client_cmd(client_bin, sock, "raw", '{"op":"about"}')
    assert rep.get("ok"), rep
    return int(rep["frame_serial"])


def action_elements(els: list[dict]) -> dict[str, dict]:
    return {e["role"]: e for e in els if e["role"] in ACTION_ROLES}


def visible_rows(client_bin: Path, sock: str) -> list[dict]:
    rep = client_cmd(client_bin, sock, "tree")
    assert rep.get("ok"), rep
    rows = []
    for e in rep["elements"]:
        if e["role"] == "message.row" and e.get("drawn") is not None:
            d = e["drawn"]
            if d["width"] > 20 and d["height"] > 20:
                rows.append(e)
    rows.sort(key=lambda r: r["drawn"]["y"])
    return rows


class AppRunner:
    def __init__(self, app_bin: Path, sock: Path):
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        self.proc = subprocess.Popen(
            [str(app_bin), "--socket", str(sock), "--control-stdin", "--rows", "120"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env=env,
        )
        self.lines: queue.Queue[str] = queue.Queue()
        self.stderr_lines: list[str] = []
        self._t_out = threading.Thread(target=self._pump_stdout, daemon=True)
        self._t_err = threading.Thread(target=self._pump_stderr, daemon=True)
        self._t_out.start()
        self._t_err.start()

    def _pump_stdout(self):
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            self.lines.put(line.rstrip("\r\n"))

    def _pump_stderr(self):
        assert self.proc.stderr is not None
        for line in self.proc.stderr:
            self.stderr_lines.append(line.rstrip("\r\n"))

    def wait_line(self, prefix: str, timeout: float = 10.0) -> str:
        deadline = time.monotonic() + timeout
        seen = []
        while time.monotonic() < deadline:
            rem = max(0.05, deadline - time.monotonic())
            try:
                line = self.lines.get(timeout=rem)
            except queue.Empty:
                if self.proc.poll() is not None:
                    raise AssertionError(
                        f"app exited ({self.proc.returncode}) waiting for {prefix!r}; seen={seen}, stderr={self.stderr_lines}"
                    )
                continue
            seen.append(line)
            if line.startswith(prefix):
                return line
        raise AssertionError(f"timeout waiting for {prefix!r}; seen={seen}, stderr={self.stderr_lines}")

    def send(self, cmd: str, expect_ok_prefix: str = "CONTROL_OK") -> str:
        assert self.proc.stdin is not None
        self.proc.stdin.write(cmd + "\n")
        self.proc.stdin.flush()
        return self.wait_line(expect_ok_prefix)

    def close(self):
        if self.proc.poll() is None:
            try:
                assert self.proc.stdin is not None
                self.proc.stdin.write("quit\n")
                self.proc.stdin.flush()
            except Exception:
                pass
            try:
                self.proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5.0)
        rc = self.proc.returncode
        if rc != 0:
            raise AssertionError(f"app exited with code {rc}; stderr={self.stderr_lines}")


def wait_hover(client_bin: Path, sock: str, want_hovered: bool, want_id: int | None = None, timeout: float = 5.0) -> dict:
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        last = client_cmd(client_bin, sock, "hover")
        if last.get("hovered") == want_hovered and (want_id is None or last.get("id") == want_id):
            return last
        time.sleep(0.02)
    raise AssertionError(f"hover did not reach hovered={want_hovered} id={want_id}; last={last}")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="dagda-hover-actions-") as td:
        tmp = Path(td)
        app_bin, client_bin = build_binaries(tmp)
        sock = tmp / "app.sock"
        runner = AppRunner(app_bin, sock)
        try:
            runner.wait_line("READY")
            deadline = time.monotonic() + 10.0
            while not sock.exists():
                if time.monotonic() > deadline:
                    raise AssertionError("driver socket did not appear")
                time.sleep(0.02)

            # 1. Initial state: no toolbar, nothing hovered.
            els0 = inspect_all(client_bin, str(sock))
            assert action_elements(els0) == {}, f"expected no toolbar initially, got {action_elements(els0)}"
            hv0 = client_cmd(client_bin, str(sock), "hover")
            assert hv0["hovered"] is False and hv0["id"] is None and hv0["stack"] == [], hv0

            rows = visible_rows(client_bin, str(sock))
            assert len(rows) >= 4, f"expected >= 4 visible rows, got {len(rows)}"
            row0, row1 = rows[0], rows[1]
            r0_id, r1_id = row0["id"], row1["id"]
            r0_d = row0["drawn"]
            r1_d = row1["drawn"]

            # Capture baseline window before hover.
            png_idle = tmp / "idle.png"
            cap0 = client_cmd(client_bin, str(sock), "capture", "--out", str(png_idle))
            assert cap0["ok"] and png_idle.exists()

            # 2. Hover row 0 via --control-stdin -> toolbar appears in exactly 1 rebuild.
            serial_before = frame_serial(client_bin, str(sock))
            rx0 = r0_d["x"] + 40.0
            ry0 = r0_d["y"] + r0_d["height"] * 0.5
            runner.send(f"hover {rx0:.2f} {ry0:.2f}")
            hv1 = wait_hover(client_bin, str(sock), True, r0_id)
            assert hv1["stack"] == [r0_id], hv1

            serial_after_r0 = frame_serial(client_bin, str(sock))
            assert serial_after_r0 == serial_before + 1, (
                f"expected exactly 1 rebuild on hover enter, got {serial_after_r0 - serial_before}"
            )

            els_r0 = inspect_all(client_bin, str(sock))
            acts_r0 = action_elements(els_r0)
            assert set(acts_r0.keys()) == ACTION_ROLES, acts_r0

            # Capture while hovered: pixels must differ from idle.
            png_hov = tmp / "hovered.png"
            cap1 = client_cmd(client_bin, str(sock), "capture", "--out", str(png_hov))
            assert cap1["ok"] and png_hov.exists()
            assert png_idle.read_bytes() != png_hov.read_bytes(), "hovered frame should differ visually from idle"

            # 3. Move pointer across 8 points inside row 0 (body + all 4 toolbar buttons):
            # ZERO extra rebuilds and toolbar stays visible!
            edit_b = acts_r0["message.action.edit"]["bounds"]
            del_b = acts_r0["message.action.delete"]["bounds"]
            pin_b = acts_r0["message.action.pin"]["bounds"]
            react_b = acts_r0["message.action.react"]["bounds"]
            intra_row_points = [
                (r0_d["x"] + 20.0, ry0),
                (r0_d["x"] + 120.0, ry0),
                (r0_d["x"] + 220.0, ry0),
                (r0_d["x"] + 340.0, ry0),
                (edit_b["x"] + edit_b["width"] * 0.5, edit_b["y"] + edit_b["height"] * 0.5),
                (del_b["x"] + del_b["width"] * 0.5, del_b["y"] + del_b["height"] * 0.5),
                (pin_b["x"] + pin_b["width"] * 0.5, pin_b["y"] + pin_b["height"] * 0.5),
                (react_b["x"] + react_b["width"] * 0.5, react_b["y"] + react_b["height"] * 0.5),
            ]
            for px, py in intra_row_points:
                runner.send(f"move {px:.2f} {py:.2f}")
            # Round-trip a sync check via hover + about.
            time.sleep(0.05)
            hv_still = client_cmd(client_bin, str(sock), "hover")
            assert hv_still["hovered"] is True and hv_still["id"] == r0_id, hv_still
            serial_after_intra = frame_serial(client_bin, str(sock))
            assert serial_after_intra == serial_after_r0, (
                f"intra-row motion caused {serial_after_intra - serial_after_r0} unexpected rebuild(s)"
            )
            assert set(action_elements(inspect_all(client_bin, str(sock))).keys()) == ACTION_ROLES

            # 4. Click Pin button on row 0, then move to row 1 (1 rebuild).
            runner.send(
                f"click {pin_b['x'] + pin_b['width'] * 0.5:.2f} {pin_b['y'] + pin_b['height'] * 0.5:.2f}"
            )
            runner.wait_line(f"ACTION pin id={r0_id} pinned=true")
            els_pinned = inspect_all(client_bin, str(sock))
            assert any(e["role"] == "message.action.pin" and e["text"] == "Unpin" for e in els_pinned)

            serial_before_r1 = frame_serial(client_bin, str(sock))
            rx1 = r1_d["x"] + 40.0
            ry1 = r1_d["y"] + r1_d["height"] * 0.5
            runner.send(f"hover {rx1:.2f} {ry1:.2f}")
            wait_hover(client_bin, str(sock), True, r1_id)
            serial_after_r1 = frame_serial(client_bin, str(sock))
            assert serial_after_r1 == serial_before_r1 + 1, (
                f"expected 1 rebuild moving to row 1, got {serial_after_r1 - serial_before_r1}"
            )
            acts_r1 = action_elements(inspect_all(client_bin, str(sock)))
            assert acts_r1["message.action.edit"]["bounds"]["y"] > acts_r0["message.action.edit"]["bounds"]["y"]

            # 5. Wheel scroll under stationary pointer -> hovered row changes automatically!
            runner.send(f"wheel -5 {rx1:.2f} {ry1:.2f}")
            deadline = time.monotonic() + 5.0
            hv_scrolled = None
            while time.monotonic() < deadline:
                hv_scrolled = client_cmd(client_bin, str(sock), "hover")
                if hv_scrolled["hovered"] and hv_scrolled["id"] != r1_id:
                    break
                time.sleep(0.02)
            assert hv_scrolled is not None and hv_scrolled["hovered"] and hv_scrolled["id"] > r1_id, (
                f"scroll under still pointer did not advance hovered row: {hv_scrolled}"
            )
            scrolled_row_id = hv_scrolled["id"]
            acts_scrolled = action_elements(inspect_all(client_bin, str(sock)))
            assert set(acts_scrolled.keys()) == ACTION_ROLES

            # 6. Click Delete on the hovered row -> row disappears and hover updates cleanly.
            del_s = acts_scrolled["message.action.delete"]["bounds"]
            runner.send(
                f"click {del_s['x'] + del_s['width'] * 0.5:.2f} {del_s['y'] + del_s['height'] * 0.5:.2f}"
            )
            runner.wait_line(f"ACTION delete id={scrolled_row_id}")
            deadline = time.monotonic() + 5.0
            hv_after_del = None
            while time.monotonic() < deadline:
                hv_after_del = client_cmd(client_bin, str(sock), "hover")
                if hv_after_del["id"] != scrolled_row_id:
                    break
                time.sleep(0.02)
            assert hv_after_del is not None and hv_after_del["id"] != scrolled_row_id, hv_after_del

            # 7. Leave window via --control-stdin -> toolbar disappears.
            runner.send("leave")
            wait_hover(client_bin, str(sock), False)
            assert action_elements(inspect_all(client_bin, str(sock))) == {}

            # 8. Driver-initiated hover (`dagda-client <sock> hover <id>` / `hover clear`):
            # reaches the exact same on_hover_change handler with 1 rebuild on change, 0 on repeat.
            rows_now = visible_rows(client_bin, str(sock))
            target_row = rows_now[1]["id"]
            serial_before_drv = frame_serial(client_bin, str(sock))
            drv_hv = client_cmd(client_bin, str(sock), "hover", str(target_row))
            assert drv_hv["ok"] and drv_hv["hovered"] is True and drv_hv["id"] == target_row, drv_hv
            assert drv_hv["stack"] == [target_row], drv_hv
            serial_after_drv = frame_serial(client_bin, str(sock))
            assert serial_after_drv == serial_before_drv + 1, (
                f"driver hover caused {serial_after_drv - serial_before_drv} rebuilds (expected 1)"
            )
            assert set(action_elements(inspect_all(client_bin, str(sock))).keys()) == ACTION_ROLES

            # Repeating driver hover on same row causes 0 extra rebuilds.
            drv_hv_rep = client_cmd(client_bin, str(sock), "hover", str(target_row))
            assert drv_hv_rep["hovered"] is True and drv_hv_rep["id"] == target_row
            assert frame_serial(client_bin, str(sock)) == serial_after_drv

            # Invoke React button revealed by driver hover!
            inv = client_cmd(client_bin, str(sock), "invoke", str(ID_ACT_REACT), "activate")
            assert inv["ok"], inv
            runner.wait_line(f"ACTION react id={target_row} count=1")
            els_react = inspect_all(client_bin, str(sock))
            assert any(e["role"] == "message.body" and "+1" in e["text"] for e in els_react)

            # Driver hover clear hides toolbar in 1 rebuild.
            serial_before_clr = frame_serial(client_bin, str(sock))
            drv_clr = client_cmd(client_bin, str(sock), "hover", "clear")
            assert drv_clr["ok"] and drv_clr["hovered"] is False and drv_clr["id"] is None, drv_clr
            assert frame_serial(client_bin, str(sock)) == serial_before_clr + 1
            assert action_elements(inspect_all(client_bin, str(sock))) == {}

            print("OK: hover-actions e2e passed (control-stdin, scroll, delete, leave, driver hover, rebuild counts)")
        finally:
            runner.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
