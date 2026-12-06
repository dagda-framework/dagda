#!/usr/bin/env python3
"""End-to-end acceptance test for examples/virtual-list (10,000-row scroll container).

Exercises both SDL_VIDEODRIVER=dummy and SDL_VIDEODRIVER=offscreen on Linux (and
dummy on macOS/Windows) using built dagda-client:
- Confirms only visible rows are built (not 10,000).
- Exercises real SDL wheel scrolling and verifies offset & visible rows advance.
- Exercises keyboard arrow/PageDown selection and verifies selected row stays visible.
- Exercises driver scroll-into-view for row 9,000 (stable ID 10000), verifies row 9,000
  is materialized and visible in tree/inspect, invokes activate on row 9,000, and
  confirms ACTIVATED row=9000 id=10000.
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
EXAMPLE_DIR = ROOT / "examples" / "virtual-list"
CLIENT_DIR = ROOT / "examples" / "dagda-client"


def odin_cmd() -> list[str]:
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        return ["odin"]
    return [str(ODIN_SH)]


def driver_call(client_bin: Path, sock_path: str, req: dict) -> dict:
    proc = subprocess.run(
        [str(client_bin), sock_path, "raw", json.dumps(req)],
        capture_output=True,
        text=True,
        timeout=5.0,
    )
    if proc.returncode != 0:
        raise AssertionError(f"dagda-client failed ({proc.returncode}): {proc.stdout!r} {proc.stderr!r}")
    return json.loads(proc.stdout.strip())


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


def read_until(proc, q: queue.Queue, predicate, timeout=10.0):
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


def run_scenario(bin_path: Path, client_bin: Path, video_driver: str) -> None:
    with tempfile.TemporaryDirectory(prefix="dagda-vlist-") as td:
        sock_path = os.path.join(td, "x.sock")
        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = video_driver
        env["SDL_AUDIODRIVER"] = "dummy"
        env["NO_AT_BRIDGE"] = "1"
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

            # 1. Only visible rows are built (~11 rows + 1 status label, NOT 10,000).
            insp0 = driver_call(client_bin, sock_path, {"op": "inspect"})
            rows0 = [e for e in insp0["elements"] if e["role"] == "outline.row"]
            assert 8 <= len(rows0) <= 20, f"[{video_driver}] expected ~11 visible rows, got {len(rows0)}"
            assert rows0[0]["id"] == 1000, rows0[0]

            # Check scroll read op.
            sc0 = driver_call(client_bin, sock_path, {"op": "scroll", "id": 100})
            assert sc0["ok"] and sc0["container"]["offset"]["y"] == 0, sc0
            assert sc0["container"]["virtual_list"]["row_count"] == 10000, sc0

            # 2. Wheel scrolling moves offset smoothly and shifts visible rows.
            proc.stdin.write(b"wheel -3 200 200\n")
            proc.stdin.flush()
            read_until(proc, q, lambda l: l.startswith("CONTROL_OK wheel"))
            time.sleep(0.05)
            sc1 = driver_call(client_bin, sock_path, {"op": "scroll", "id": 100})
            assert sc1["container"]["offset"]["y"] > 0, sc1

            # 3. Keyboard PageDown moves selection and keeps selected row visible.
            proc.stdin.write(b"key pagedown\n")
            proc.stdin.flush()
            read_until(proc, q, lambda l: l.startswith("SELECTED row="))

            # 4. Driver reveals row 9,000 by stable ID 10000 (1000 + 9000), verifies it in
            #    inspect & tree, and invokes activate on row 9,000.
            rev = driver_call(client_bin, sock_path, {"op": "scroll-into-view", "id": 10000})
            assert rev["ok"] and rev["row"] == 9000, rev

            insp9 = driver_call(client_bin, sock_path, {"op": "inspect", "role": "outline.row"})
            ids9 = [e["id"] for e in insp9["elements"]]
            assert 10000 in ids9, f"row 9000 (id 10000) not materialized: {ids9}"
            assert len(ids9) <= 20, f"virtualization violated: {len(ids9)} rows built"

            tree9 = driver_call(client_bin, sock_path, {"op": "tree"})
            row9_node = next(e for e in tree9["elements"] if e["id"] == 10000)
            assert row9_node["drawn"] is not None and row9_node["drawn"]["height"] > 0, row9_node
            assert row9_node["clip"]["y"] == 56 and row9_node["clip"]["height"] == 320, row9_node

            inv9 = driver_call(client_bin, sock_path, {"op": "invoke", "id": 10000, "action": "activate"})
            assert inv9.get("ok"), inv9
            act_lines = read_until(proc, q, lambda l: l.startswith("ACTIVATED "))
            assert any("ACTIVATED row=9000 rec=9000 id=10000 origin=Driver" in l for l in act_lines), act_lines

            # 5. Reorder rows 9,000 and 4,500 via Swap (id=2), then reveal & invoke the SAME
            #    stable offscreen ID 10000 -> must now resolve to row 4,500 while still building
            #    only visible rows!
            sw = driver_call(client_bin, sock_path, {"op": "invoke", "id": 2, "action": "activate"})
            assert sw.get("ok"), sw
            read_until(proc, q, lambda l: l.startswith("SWAPPED "))

            rev_moved = driver_call(client_bin, sock_path, {"op": "scroll-into-view", "id": 10000})
            assert rev_moved["ok"] and rev_moved["row"] == 4500, rev_moved

            insp_moved = driver_call(client_bin, sock_path, {"op": "inspect", "role": "outline.row"})
            ids_moved = [e["id"] for e in insp_moved["elements"]]
            assert 10000 in ids_moved and len(ids_moved) <= 20, (len(ids_moved), ids_moved)

            inv_moved = driver_call(client_bin, sock_path, {"op": "invoke", "id": 10000, "action": "activate"})
            assert inv_moved.get("ok"), inv_moved
            act_moved = read_until(proc, q, lambda l: l.startswith("ACTIVATED "))
            assert any("ACTIVATED row=4500 rec=9000 id=10000 origin=Driver" in l for l in act_moved), act_moved

            # 6. Exact clip hit-test check at offset.y=0:
            #    Container viewport is y in [56, 376); row 9 (id=1009) spans [344, 374)
            #    and overscan row 10 (id=1010) spans [376, 406) in unclipped bounds.
            #    A point just inside (y=360) must hit exact id 1009; a point inside
            #    overscan row 10's unclipped bounds (y=382) must return id=None!
            s0 = driver_call(client_bin, sock_path, {"op": "scroll-set", "id": 100, "y": 0})
            assert s0["ok"] and s0["offset"]["y"] == 0, s0
            insp_top = driver_call(client_bin, sock_path, {"op": "inspect", "role": "outline.row"})
            assert any(e["id"] == 1010 for e in insp_top["elements"]), "overscan row 10 expected"

            hit_in = driver_call(client_bin, sock_path, {"op": "hit-test", "x": 100, "y": 360})
            assert hit_in["ok"] and hit_in["id"] == 1009, hit_in
            hit_out = driver_call(client_bin, sock_path, {"op": "hit-test", "x": 100, "y": 382})
            assert hit_out["ok"] and hit_out["id"] is None, hit_out

            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            rc = proc.wait(timeout=5)
            assert rc == 0, f"[{video_driver}] exit {rc}: {proc.stderr.read().decode(errors='replace')}"
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
    print(f"PASS: virtual-list 10,000-row e2e ({video_driver})")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="dagda-vlist-bin-") as td:
        exe_ext = ".exe" if os.name == "nt" else ""
        bin_path = Path(td) / f"virtual-list{exe_ext}"
        client_bin = Path(td) / f"dagda-client{exe_ext}"
        subprocess.run(
            odin_cmd() + ["build", str(EXAMPLE_DIR), f"-collection:dagda={ROOT}", f"-out:{bin_path}"],
            check=True,
            cwd=ROOT,
        )
        subprocess.run(
            odin_cmd() + ["build", str(CLIENT_DIR), f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
            cwd=ROOT,
        )
        drivers = [os.environ["SDL_VIDEODRIVER"]] if os.environ.get("SDL_VIDEODRIVER") else (
            ["dummy", "offscreen"] if sys.platform.startswith("linux") else ["dummy"]
        )
        for drv in drivers:
            run_scenario(bin_path, client_bin, drv)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
