#!/usr/bin/env python3
"""End-to-end acceptance test for examples/variable-virtual-list (#340).

Exercises 100,000 rows of random heights through dagda-client and --control-stdin:
1. Initial state: pinned to bottom, only visible+overscan rows built & measured,
   driver reports offset, pinned=True, first_visible_row_id, last_visible_row_id.
2. Append while pinned: stays pinned at bottom and new row becomes last visible.
3. Scroll up via wheel: unpins without visible jump despite unmeasured rows above.
4. Append while scrolled up: stays at same offset & visible rows, shows
   "New messages" marker.
5. Prepend 50 older rows: keeps first visible row at the exact same screen y.
6. Jump to a row by stable ID with top, centre, and bottom alignment; verifies
   materialized bounds match each alignment and driver scroll state agrees.
7. Click "New messages" marker -> re-pins to bottom.
8. Scrollbar colours follow palette/tokens (dark & light themes) in rendered PNG.
9. Frame time stays flat between 1,000 rows and 100,000 rows via driver perf op.
"""

import json
import os
import queue
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"
EXAMPLE_DIR = ROOT / "examples" / "variable-virtual-list"
CLIENT_DIR = ROOT / "examples" / "dagda-client"

ID_APPEND = 2
ID_PREPEND = 3
ID_JUMP = 4
ID_NEW_MSGS = 5
ID_LIST = 100
INITIAL_FIRST_ID = 1_000_000
LIST_VP_Y = 56.0
LIST_VP_H = 388.0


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
        timeout=10.0,
    )
    if proc.returncode != 0:
        raise AssertionError(f"dagda-client failed ({proc.returncode}): {proc.stdout!r} {proc.stderr!r}")
    return json.loads(proc.stdout.strip())


def read_png_rgb(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", "invalid PNG"
    pos = 8
    w = h = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bit_depth, color_type = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    assert bit_depth == 8 and color_type in (2, 6), (bit_depth, color_type)
    bpp = 3 if color_type == 2 else 4
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(w * h * 3)
    prev = bytearray(stride)
    idx = 0
    for y in range(h):
        filt = raw[idx]
        idx += 1
        row = bytearray(raw[idx : idx + stride])
        idx += stride
        if filt == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif filt == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif filt == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                row[i] = (row[i] + ((a + b) >> 1)) & 0xFF
        elif filt == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        prev = row
        dst = y * w * 3
        for x in range(w):
            src = x * bpp
            out[dst + x * 3 : dst + x * 3 + 3] = row[src : src + 3]
    return w, h, bytes(out)


def pixel_at(w: int, rgb: bytes, x: int, y: int) -> tuple[int, int, int]:
    off = (y * w + x) * 3
    return (rgb[off], rgb[off + 1], rgb[off + 2])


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
                raise AssertionError(
                    f"Exited early ({proc.returncode}): {proc.stderr.read().decode(errors='replace')}"
                )
            continue
        if line is None:
            raise AssertionError(f"EOF before match; saw {lines}")
        lines.append(line)
        if predicate(line):
            return lines


def find_element(insp: dict, el_id: int) -> dict:
    for e in insp["elements"]:
        if e["id"] == el_id:
            return e
    raise AssertionError(f"Element {el_id} not found in {[e['id'] for e in insp['elements']]}")


def run_100k_scenario(bin_path: Path, client_bin: Path, video_driver: str) -> None:
    with tempfile.TemporaryDirectory(prefix="dagda-vvlist-") as td:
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

            # 1. Starts pinned at bottom of 100,000 rows; only visible rows built & measured.
            sc0 = driver_call(client_bin, sock_path, {"op": "scroll", "id": ID_LIST})
            assert sc0["ok"], sc0
            c0 = sc0["container"]
            assert c0["pinned"] is True, c0
            assert c0["virtual_list"]["row_count"] == 100_000, c0
            assert c0["virtual_list"]["variable_heights"] is True, c0
            assert c0["last_visible_row_id"] == INITIAL_FIRST_ID + 99_999, c0
            assert c0["first_visible_row_id"] < c0["last_visible_row_id"], c0

            insp0 = driver_call(client_bin, sock_path, {"op": "inspect", "role": "timeline.row"})
            assert 3 <= len(insp0["elements"]) <= 24, f"too many rows built: {len(insp0['elements'])}"
            status0 = driver_call(client_bin, sock_path, {"op": "inspect", "role": "timeline.status"})
            assert "Rows: 100000" in status0["elements"][0]["text"], status0

            # 2. Append while pinned -> stays pinned at new bottom!
            inv_app1 = driver_call(client_bin, sock_path, {"op": "invoke", "id": ID_APPEND, "action": "activate"})
            assert inv_app1["ok"], inv_app1
            read_until(proc, q, lambda l: l.startswith("APPENDED "))
            sc1 = driver_call(client_bin, sock_path, {"op": "scroll", "id": ID_LIST})["container"]
            assert sc1["pinned"] is True, sc1
            assert sc1["virtual_list"]["row_count"] == 100_001, sc1
            assert sc1["last_visible_row_id"] == INITIAL_FIRST_ID + 100_000, sc1
            assert sc1["offset"]["y"] > c0["offset"]["y"], (sc1["offset"]["y"], c0["offset"]["y"])

            # 3. Scroll UP via wheel -> unpins AND previously first visible row moves
            #    down smoothly by exact wheel delta (3 * 48 = 144pt) with zero jump!
            anchor_id = sc1["first_visible_row_id"]
            insp_before_w = driver_call(client_bin, sock_path, {"op": "inspect", "role": "timeline.row"})
            anchor_y_before = find_element(insp_before_w, anchor_id)["bounds"]["y"]

            proc.stdin.write(b"wheel 3 200 200\n")
            proc.stdin.flush()
            read_until(proc, q, lambda l: l.startswith("CONTROL_OK wheel"))
            time.sleep(0.05)

            sc2 = driver_call(client_bin, sock_path, {"op": "scroll", "id": ID_LIST})["container"]
            assert sc2["pinned"] is False, sc2
            insp_after_w = driver_call(client_bin, sock_path, {"op": "inspect", "role": "timeline.row"})
            anchor_y_after = find_element(insp_after_w, anchor_id)["bounds"]["y"]
            delta_y = anchor_y_after - anchor_y_before
            assert abs(delta_y - 144.0) < 1.5, f"visible jump on lazy measure: delta={delta_y} (expected 144)"

            # 4. Append while scrolled up -> stays at same offset & visible rows, shows "New messages"!
            inv_app2 = driver_call(client_bin, sock_path, {"op": "invoke", "id": ID_APPEND, "action": "activate"})
            assert inv_app2["ok"], inv_app2
            read_until(proc, q, lambda l: l.startswith("APPENDED "))

            sc3 = driver_call(client_bin, sock_path, {"op": "scroll", "id": ID_LIST})["container"]
            assert sc3["pinned"] is False, sc3
            assert sc3["virtual_list"]["row_count"] == 100_002, sc3
            assert sc3["offset"]["y"] == sc2["offset"]["y"], (sc3["offset"], sc2["offset"])
            assert sc3["first_visible_row_id"] == sc2["first_visible_row_id"], (sc3, sc2)
            assert sc3["last_visible_row_id"] == sc2["last_visible_row_id"], (sc3, sc2)

            badge = driver_call(client_bin, sock_path, {"op": "inspect", "role": "timeline.new_messages"})
            assert len(badge["elements"]) == 1 and "New messages (1)" in badge["elements"][0]["text"], badge

            # 5. Prepend 50 older rows -> first visible row stays at exact same screen y!
            pre_anchor_id = sc3["first_visible_row_id"]
            insp_before_pre = driver_call(client_bin, sock_path, {"op": "inspect", "role": "timeline.row"})
            pre_y_before = find_element(insp_before_pre, pre_anchor_id)["bounds"]["y"]

            inv_pre = driver_call(client_bin, sock_path, {"op": "invoke", "id": ID_PREPEND, "action": "activate"})
            assert inv_pre["ok"], inv_pre
            read_until(proc, q, lambda l: l.startswith("PREPENDED "))

            sc4 = driver_call(client_bin, sock_path, {"op": "scroll", "id": ID_LIST})["container"]
            assert sc4["pinned"] is False, sc4
            assert sc4["virtual_list"]["row_count"] == 100_052, sc4
            assert sc4["first_visible_row_id"] == pre_anchor_id, (sc4["first_visible_row_id"], pre_anchor_id)
            assert sc4["offset"]["y"] > sc3["offset"]["y"], "offset should shift by prepended rows"
            insp_after_pre = driver_call(client_bin, sock_path, {"op": "inspect", "role": "timeline.row"})
            pre_y_after = find_element(insp_after_pre, pre_anchor_id)["bounds"]["y"]
            assert abs(pre_y_after - pre_y_before) < 1.0, f"prepend jumped: {pre_y_before} -> {pre_y_after}"

            # 6. Jump to row by stable ID with top, centre, and bottom alignment!
            target_id = INITIAL_FIRST_ID + 50_000  # row index 50,050 after 50 prepends
            for align_name in ("top", "centre", "bottom"):
                rev = driver_call(
                    client_bin,
                    sock_path,
                    {"op": "scroll-into-view", "id": target_id, "align": align_name},
                )
                assert rev["ok"] and rev["row"] == 50_050, rev
                insp_j = driver_call(client_bin, sock_path, {"op": "inspect", "role": "timeline.row"})
                assert len(insp_j["elements"]) <= 24, f"virtualization violated: {len(insp_j['elements'])}"
                el = find_element(insp_j, target_id)
                el_y = el["bounds"]["y"]
                # Row element height is h - 2 (2pt gap between buttons).
                el_h = el["bounds"]["height"] + 2.0
                if align_name == "top":
                    assert abs(el_y - LIST_VP_Y) < 1.5, (align_name, el_y, LIST_VP_Y)
                elif align_name == "centre":
                    el_mid = el_y + el_h * 0.5
                    vp_mid = LIST_VP_Y + LIST_VP_H * 0.5
                    assert abs(el_mid - vp_mid) < 1.5, (align_name, el_mid, vp_mid)
                elif align_name == "bottom":
                    el_bot = el_y + el_h
                    vp_bot = LIST_VP_Y + LIST_VP_H
                    assert abs(el_bot - vp_bot) < 1.5, (align_name, el_bot, vp_bot)
                sc_j = driver_call(client_bin, sock_path, {"op": "scroll", "id": ID_LIST})["container"]
                assert sc_j["first_visible_row_id"] <= target_id <= sc_j["last_visible_row_id"], sc_j

            # 7. Click "New messages" marker -> re-pins to bottom & marker disappears.
            inv_pin = driver_call(client_bin, sock_path, {"op": "invoke", "id": ID_NEW_MSGS, "action": "activate"})
            assert inv_pin["ok"], inv_pin
            read_until(proc, q, lambda l: l == "PINNED")
            sc_pin = driver_call(client_bin, sock_path, {"op": "scroll", "id": ID_LIST})["container"]
            assert sc_pin["pinned"] is True, sc_pin
            assert sc_pin["last_visible_row_id"] == INITIAL_FIRST_ID + 100_001, sc_pin
            all_after = driver_call(client_bin, sock_path, {"op": "inspect"})
            badge_after = [e for e in all_after["elements"] if e["role"] == "timeline.new_messages"]
            assert len(badge_after) == 0, badge_after

            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            rc = proc.wait(timeout=5)
            assert rc == 0, f"[{video_driver}] exit {rc}: {proc.stderr.read().decode(errors='replace')}"
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)
    print(f"PASS: variable-virtual-list 100,000-row e2e ({video_driver})")


def check_scrollbar_theme_pixels(bin_path: Path) -> None:
    """Verify scrollbar track and thumb follow dark and light control tokens."""
    with tempfile.TemporaryDirectory(prefix="dagda-vvlist-sb-") as td:
        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = "dummy"
        env["SDL_AUDIODRIVER"] = "dummy"
        # controls.palette_of: the track is clear (the sheet shows through) and
        # the thumb is the text colour at alpha 140 over it.
        # Dark: sheet #16181C, text #E3E6ED. Light: sheet #FFFFFF, text #282D37.
        def over(fg, bg, a=140):
            return tuple(round(f * a / 255 + b * (255 - a) / 255) for f, b in zip(fg, bg))
        expected = {
            "dark": ((22, 24, 28), over((0xE3, 0xE6, 0xED), (22, 24, 28))),
            "light": ((255, 255, 255), over((0x28, 0x2D, 0x37), (255, 255, 255))),
        }
        # Vertical scrollbar track sits at x = 16 + 688 - 10 - 2 = 692..702, y = 58..442.
        # Because the list starts pinned at the bottom, the thumb sits at the bottom of the
        # track (y ~ 420..442) and the open track is at the top (y ~ 70).
        track_x, track_y = 697, 70
        thumb_x, thumb_y = 697, 432
        for theme, (exp_track, exp_thumb) in expected.items():
            png_path = Path(td) / f"{theme}.png"
            subprocess.run(
                [str(bin_path), "--theme", theme, "--snap", str(png_path)],
                env=env,
                check=True,
                stdout=subprocess.DEVNULL,
            )
            w, h, rgb = read_png_rgb(png_path)
            assert (w, h) == (720, 460), (w, h)
            got_track = pixel_at(w, rgb, track_x, track_y)
            got_thumb = pixel_at(w, rgb, thumb_x, thumb_y)
            assert got_track == exp_track, f"{theme} track: got {got_track}, expected {exp_track}"
            assert all(abs(g - e) <= 2 for g, e in zip(got_thumb, exp_thumb)), f"{theme} thumb: got {got_thumb}, expected {exp_thumb}"
    print("PASS: scrollbar palette/token colours verified for dark and light themes")


def measure_build_us(bin_path: Path, client_bin: Path, rows: int, video_driver: str) -> float:
    with tempfile.TemporaryDirectory(prefix=f"dagda-vvlist-perf-{rows}-") as td:
        sock_path = os.path.join(td, "x.sock")
        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = video_driver
        env["SDL_AUDIODRIVER"] = "dummy"
        env["NO_AT_BRIDGE"] = "1"
        proc = subprocess.Popen(
            [str(bin_path), "--rows", str(rows), "--socket", sock_path, "--control-stdin"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        q = start_reader(proc.stdout)
        try:
            read_until(proc, q, lambda l: l == "READY")
            # Drive 12 distinct scroll-set frames (each rebuilds and presents) to
            # record steady-state build+resolve timings in perf telemetry.
            sc0 = driver_call(client_bin, sock_path, {"op": "scroll", "id": ID_LIST})["container"]
            cur_y = float(sc0["offset"]["y"])
            for _ in range(12):
                cur_y = max(cur_y - 120.0, 0.0)
                r = driver_call(client_bin, sock_path, {"op": "scroll-set", "id": ID_LIST, "y": cur_y})
                assert r["ok"], r
            perf = driver_call(client_bin, sock_path, {"op": "perf", "limit": 16})
            assert perf["ok"], perf
            frames = [f for f in perf.get("frames", []) if not f.get("paint_only")]
            assert len(frames) >= 5, f"expected >=5 rebuilt frames, got {len(frames)}"
            # Take median build+resolve time (us) across the last frames.
            samples = sorted(f["build_us"] + f["resolve_us"] for f in frames[-10:])
            median_us = float(samples[len(samples) // 2])
            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            proc.wait(timeout=5)
            return median_us
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="dagda-vvlist-bin-") as td:
        exe_ext = ".exe" if os.name == "nt" else ""
        bin_path = Path(td) / f"variable-virtual-list{exe_ext}"
        client_bin = Path(td) / f"dagda-client{exe_ext}"
        subprocess.run(
            odin_cmd() + ["build", str(EXAMPLE_DIR), f"-collection:dagda={ROOT}", "-o:speed", f"-out:{bin_path}"],
            check=True,
            cwd=ROOT,
        )
        subprocess.run(
            odin_cmd() + ["build", str(CLIENT_DIR), f"-collection:dagda={ROOT}", f"-out:{client_bin}"],
            check=True,
            cwd=ROOT,
        )
        drivers = (
            [os.environ["SDL_VIDEODRIVER"]]
            if os.environ.get("SDL_VIDEODRIVER")
            else (["dummy", "offscreen"] if sys.platform.startswith("linux") else ["dummy"])
        )
        for drv in drivers:
            run_100k_scenario(bin_path, client_bin, drv)

        check_scrollbar_theme_pixels(bin_path)

        # Verify flat frame time between 1,000 and 100,000 rows (100x growth).
        us_1k = measure_build_us(bin_path, client_bin, 1_000, drivers[0])
        us_100k = measure_build_us(bin_path, client_bin, 100_000, drivers[0])
        print(f"PERF: median build+resolve: 1,000 rows = {us_1k:.1f}us, 100,000 rows = {us_100k:.1f}us")
        # Relative only: an absolute bound flakes on shared CI runners (#333).
        assert us_100k < max(us_1k * 6.0, 500.0), f"frame time scaled with rows: 1k={us_1k:.1f}us 100k={us_100k:.1f}us"
        print("PASS: frame time stays flat from 1,000 to 100,000 rows")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
