#!/usr/bin/env python3
"""Acceptance test for Issue #438 (examples/enter-exit-motion).

Verifies:
  1. --snap determinism: two runs with the toast initially visible write
     byte-identical PNGs showing the toast in its settled final state (no enter
     animation captured on frame 1).
  2. Live driver session with --clock driven:
     - Initially toast.card is in `inspect` and hit-testable at its center.
     - Dismissing the toast removes toast.card from `inspect` and `hit-test`
       immediately, while mid-exit (`clock +80`) still paints the fading toast.
     - Advancing past exit (`clock +250`) clears the toast completely.
     - Mid-exit retargeting: dismissing, advancing +80, then showing again
       brings toast.card back into `inspect` and settles cleanly.
     - Swapping the swatch colour transitions through a bright OKLab midpoint
       (not muddy dark sRGB).
"""

from __future__ import annotations

import json
import os
import struct
import subprocess
import tempfile
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"


def build(pkg: str, out: Path) -> None:
    subprocess.run([str(ODIN_SH), "build", pkg, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)


def client(client_bin: Path, sock: Path, *args: str) -> dict:
    p = subprocess.run([str(client_bin), str(sock), *args], capture_output=True, text=True, timeout=10)
    assert p.returncode == 0, (args, p.stdout, p.stderr)
    return json.loads(p.stdout.strip())


def read_png_rgba(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"{path}: not PNG"
    pos = 8
    w = h = bd = ct = 0
    idat = bytearray()
    while pos < len(data):
        ln = struct.unpack(">I", data[pos : pos + 4])[0]
        typ = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + ln]
        pos += 12 + ln
        if typ == b"IHDR":
            w, h, bd, ct = struct.unpack(">IIBB", chunk[:10])
        elif typ == b"IDAT":
            idat.extend(chunk)
        elif typ == b"IEND":
            break
    bpp = 4 if ct == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(w * h * 4)
    prev = bytearray(stride)
    idx = 0
    for y in range(h):
        f = raw[idx]
        idx += 1
        row = bytearray(raw[idx : idx + stride])
        idx += stride
        if f == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif f == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif f == 3:
            for i in range(stride):
                l = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((l + prev[i]) >> 1)) & 0xFF
        elif f == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                row[i] = (row[i] + (a if pa <= pb and pa <= pc else (b if pb <= pc else c))) & 0xFF
        prev = row
        dst = y * w * 4
        if bpp == 4:
            out[dst : dst + w * 4] = row
        else:
            for x in range(w):
                s = x * 3
                d = dst + x * 4
                out[d : d + 3] = row[s : s + 3]
                out[d + 3] = 255
    return w, h, bytes(out)


def px_at(img: tuple[int, int, bytes], x: int, y: int) -> tuple[int, int, int]:
    w, _, buf = img
    o = (y * w + x) * 4
    return (buf[o], buf[o + 1], buf[o + 2])


def main() -> int:
    build_dir = ROOT / "build"
    build_dir.mkdir(exist_ok=True)
    app_bin = build_dir / "enter-exit-motion"
    client_bin = build_dir / "dagda-client"
    build("examples/enter-exit-motion", app_bin)
    build("examples/dagda-client", client_bin)

    base_env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy", SDL_RENDER_DRIVER="software")
    base_env.pop("DAGDA_REDUCED_MOTION", None)

    with tempfile.TemporaryDirectory(prefix="dagda-enter-exit-") as td:
        tmp = Path(td)

        # 1. --snap determinism: first frame shows final settled state (no enter animation).
        snap1 = tmp / "snap1.png"
        snap2 = tmp / "snap2.png"
        subprocess.run([str(app_bin), "--snap", str(snap1)], env=base_env, check=True, timeout=30)
        subprocess.run([str(app_bin), "--snap", str(snap2)], env=base_env, check=True, timeout=30)
        assert snap1.read_bytes() == snap2.read_bytes(), "--snap is not byte-identical"
        img_snap = read_png_rgba(snap1)
        # Toast card at {320, 152, 296, 110} is settled dark navy (28, 36, 52), not transparent.
        assert px_at(img_snap, 340, 170) == (28, 36, 52), f"first-frame snap toast not settled: {px_at(img_snap, 340, 170)}"

        # 2. Live driver session with --clock driven.
        sock = tmp / "motion.sock"
        proc = subprocess.Popen(
            [str(app_bin), "--clock", "driven", "--socket", str(sock)],
            env=base_env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        try:
            for _ in range(100):
                if sock.exists():
                    break
                time.sleep(0.05)
            assert sock.exists(), "socket did not appear"

            # Initially toast.card is in inspect and hit-testable at (468, 207).
            ins0 = client(client_bin, sock, "inspect", "toast.card")
            assert len(ins0["elements"]) == 1 and ins0["elements"][0]["id"] == 10, ins0
            hit0 = client(client_bin, sock, "hit-test", "468", "207")
            assert hit0.get("id") in (10, 11), hit0

            # Dismiss toast: immediately gone from inspect and hit-test!
            client(client_bin, sock, "invoke", "3", "activate")
            ins_all = client(client_bin, sock, "inspect")
            roles_now = [e["role"] for e in ins_all["elements"]]
            assert "toast.card" not in roles_now and "toast.text" not in roles_now, f"exiting toast still in inspect: {roles_now}"
            hit1 = client(client_bin, sock, "hit-test", "468", "207")
            assert hit1.get("id") not in (10, 11), f"exiting toast still hit-testable: {hit1}"

            # Mid-exit (+80ms): still painted on screen while fading out, still absent from inspect/hit-test.
            client(client_bin, sock, "clock", "+80")
            mid_exit = tmp / "mid_exit.png"
            client(client_bin, sock, "capture", "--out", str(mid_exit))
            img_mid = read_png_rgba(mid_exit)
            bg_col = (238, 242, 248)
            mid_px = px_at(img_mid, 350, 168)
            assert mid_px != bg_col and mid_px != (28, 36, 52), f"expected faded exiting toast pixel, got {mid_px}"

            # After exit settles (+250ms): toast pixels vanish back to canvas background.
            client(client_bin, sock, "clock", "+250")
            after_exit = tmp / "after_exit.png"
            client(client_bin, sock, "capture", "--out", str(after_exit))
            img_after = read_png_rgba(after_exit)
            assert px_at(img_after, 350, 168) == bg_col, f"toast did not vanish after exit: {px_at(img_after, 350, 168)}"

            # Re-add toast -> enter animation plays -> dismiss & immediately bring back mid-exit (retarget).
            client(client_bin, sock, "invoke", "3", "activate")
            client(client_bin, sock, "clock", "+250")
            client(client_bin, sock, "invoke", "3", "activate")  # start exit
            client(client_bin, sock, "clock", "+80")             # mid-exit
            client(client_bin, sock, "invoke", "3", "activate")  # retarget back in
            ins2 = client(client_bin, sock, "inspect", "toast.card")
            assert len(ins2["elements"]) == 1, f"retargeted toast missing from inspect: {ins2}"
            client(client_bin, sock, "clock", "+250")
            settled_in = tmp / "settled_in.png"
            client(client_bin, sock, "capture", "--out", str(settled_in))
            assert px_at(read_png_rgba(settled_in), 340, 170) == (28, 36, 52)

            # OKLab colour swap: crimson -> emerald at midpoint stays bright (not dark muddy sRGB).
            client(client_bin, sock, "invoke", "4", "activate")
            client(client_bin, sock, "clock", "+80")
            mid_col_png = tmp / "mid_col.png"
            client(client_bin, sock, "capture", "--out", str(mid_col_png))
            sw_px = px_at(read_png_rgba(mid_col_png), 44, 170)
            assert sw_px[0] > 100 and sw_px[1] > 140, f"OKLab colour transition midpoint looked muddy: {sw_px}"
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

        # 3. Default overlay fades: under --driven-clock, popovers open immediately
        #    opaque (never frozen at alpha 0); with DAGDA_OVERLAY_MOTION=1, the
        #    default fade runs, reports active_transitions in clock, and settles.
        pop_bin = build_dir / "popovers"
        build("examples/popovers", pop_bin)

        def run_popover_check(overlay_on: bool) -> None:
            psock = tmp / ("pop_on.sock" if overlay_on else "pop_off.sock")
            penv = dict(base_env)
            if overlay_on:
                penv["DAGDA_OVERLAY_MOTION"] = "1"
            else:
                penv.pop("DAGDA_OVERLAY_MOTION", None)
            p = subprocess.Popen(
                [str(pop_bin), "--driven-clock", "--socket", str(psock)],
                env=penv,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            try:
                for _ in range(100):
                    if psock.exists():
                        break
                    time.sleep(0.05)
                assert psock.exists(), "popovers socket did not appear"
                before = tmp / ("pop_before_on.png" if overlay_on else "pop_before_off.png")
                client(client_bin, psock, "capture", "--out", str(before))
                client(client_bin, psock, "invoke", "3", "activate")  # open profile popover
                clk0 = client(client_bin, psock, "clock", "now")
                after0 = tmp / ("pop_after0_on.png" if overlay_on else "pop_after0_off.png")
                client(client_bin, psock, "capture", "--out", str(after0))
                if not overlay_on:
                    assert clk0["active_transitions"] == 0, clk0
                    assert before.read_bytes() != after0.read_bytes(), "driven-clock popover must paint immediately"
                else:
                    assert clk0["active_transitions"] >= 1, f"overlay fade should be counted in clock: {clk0}"
                    client(client_bin, psock, "clock", "+55")
                    mid = tmp / "pop_mid_on.png"
                    client(client_bin, psock, "capture", "--out", str(mid))
                    settle = client(client_bin, psock, "clock", "settle")
                    assert settle["active_transitions"] == 0 and settle["settled"], settle
                    final = tmp / "pop_final_on.png"
                    client(client_bin, psock, "capture", "--out", str(final))
                    assert mid.read_bytes() != final.read_bytes(), "mid-fade popover should differ from settled"
                    assert before.read_bytes() != final.read_bytes(), "settled popover should be visible"
            finally:
                p.terminate()
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()

        run_popover_check(False)
        run_popover_check(True)

        print("e2e_enter_exit_motion: OK (--snap settled, exiting excluded from inspect/hit-test, mid-exit retarget, OKLab midpoint, overlay fades)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
