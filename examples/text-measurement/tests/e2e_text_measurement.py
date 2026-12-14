#!/usr/bin/env python3
"""Acceptance test for the public text measurement API (#339, examples/text-measurement).

Checks:
  1. Headless --final-frame audit at default (680x580), narrow (420x820), and
     text_scale=1.5 (820x860): every label fits its measured box with zero
     overflow (<= 0.5pt), and measured line counts match audit.json.
  2. Live driver session on --socket:
     - inspect reports all measured bubbles;
     - activating controls.toggle_width switches to narrow mode, increasing
       bubble heights and line counts while keeping zero overlap between
       stacked bubbles;
     - capture writes a valid PNG.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/text-measurement/tests/e2e_text_measurement.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/text-measurement/tests/e2e_text_measurement.py
"""

import json
import os
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
TIMEOUT = 10.0
BUBBLE_ROLES = ("bubble.plain", "bubble.styled", "bubble.rtl", "bubble.emoji")


def parse_summary(text: str):
    m = re.search(
        r"Lines: plain=(\d+) styled=(\d+) rtl=(\d+) emoji=(\d+) \| baseline=([0-9.]+) \| scale=([0-9.]+)",
        text,
    )
    assert m, f"unexpected summary text: {text!r}"
    return {
        "bubble.plain": int(m.group(1)),
        "bubble.styled": int(m.group(2)),
        "bubble.rtl": int(m.group(3)),
        "bubble.emoji": int(m.group(4)),
        "baseline": float(m.group(5)),
        "scale": float(m.group(6)),
    }


def check_final_frame(binary: Path, out_dir: Path, size: str, text_scale: float):
    env = dict(os.environ)
    env["DAGDA_APPEARANCE_TEXT_SCALE"] = f"{text_scale:g}"
    cmd = [str(binary), "--size", size, "--final-frame", str(out_dir)]
    res = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=TIMEOUT)
    assert res.returncode == 0, f"{cmd} failed ({res.returncode}): {res.stderr}"

    png = (out_dir / "frame.png").read_bytes()
    assert png[:8] == b"\x89PNG\r\n\x1a\n", "invalid frame.png"

    audit = json.loads((out_dir / "audit.json").read_text(encoding="utf-8"))
    assert audit.get("ok") is True, audit
    assert abs(audit["appearance"]["text_scale"] - text_scale) < 1e-4, audit["appearance"]

    by_role = {e["role"]: e for e in audit["elements"]}
    summary = parse_summary(by_role["status.summary"]["text"])
    assert abs(summary["scale"] - text_scale) < 1e-2, summary
    assert summary["baseline"] > 0, summary

    for role in ("header.title", *BUBBLE_ROLES, "status.summary"):
        el = by_role[role]
        fit = el["text_fit"]
        assert fit is not None, f"{size} ts={text_scale}: missing text_fit for {role}"
        ov = fit["overflow"]
        worst = max(ov["left"], ov["right"], ov["top"], ov["bottom"])
        assert worst <= 0.5, f"{size} ts={text_scale}: {role} overflow={ov} text={fit['text']} box={fit['box']}"
        if role in BUBBLE_ROLES:
            assert fit["lines"] == summary[role], (
                f"{size} ts={text_scale}: {role} audit lines={fit['lines']} != measured {summary[role]}"
            )
    return by_role, summary


def check_live_toggle(binary: Path, client: Path, tmp: Path):
    sock_dir = Path(tempfile.mkdtemp(prefix="dagda-tm-"))
    sock = sock_dir / "app.sock"
    proc = subprocess.Popen(
        [str(binary), "--size", "680x860", "--socket", str(sock)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    buf, lines = bytearray(), []

    def wait_for(want, start=0):
        deadline = time.monotonic() + TIMEOUT
        while True:
            if want in lines[start:]:
                return
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError(f"timed out waiting for {want!r}; got {lines[start:]}")
            r, _, _ = select.select([proc.stdout.fileno()], [], [], left)
            if r:
                chunk = os.read(proc.stdout.fileno(), 65536)
                if not chunk:
                    raise EOFError(f"app exited early: {proc.stderr.read().decode(errors='replace')}")
                buf.extend(chunk)
                while (nl := buf.find(b"\n")) >= 0:
                    lines.append(buf[:nl].decode())
                    del buf[: nl + 1]

    def rpc(*args):
        out = subprocess.run([str(client), str(sock), *args], capture_output=True, text=True, timeout=TIMEOUT)
        resp = json.loads(out.stdout)
        assert resp.get("ok") is True, (args, resp, out.stderr)
        return resp

    try:
        wait_for("READY")
        deadline = time.monotonic() + TIMEOUT
        while not sock.exists():
            assert time.monotonic() < deadline, "socket never appeared"
            time.sleep(0.05)

        wide_els = {e["role"]: e for e in rpc("inspect")["elements"]}
        wide_sum = parse_summary(wide_els["status.summary"]["text"])

        start = len(lines)
        rpc("invoke", "7", "activate")
        wait_for("MODE narrow", start)

        narrow_els = {e["role"]: e for e in rpc("inspect")["elements"]}
        narrow_sum = parse_summary(narrow_els["status.summary"]["text"])

        # Narrowing bubbles increases wrapped lines and bubble height for every bubble.
        for role in BUBBLE_ROLES:
            wb, nb = wide_els[role]["bounds"], narrow_els[role]["bounds"]
            assert nb["width"] < wb["width"], (role, wb, nb)
            assert nb["height"] > wb["height"], (role, wb, nb)
            assert narrow_sum[role] > wide_sum[role], (role, wide_sum[role], narrow_sum[role])

        # Stacked bubbles must not overlap vertically.
        ordered = [narrow_els[r]["bounds"] for r in BUBBLE_ROLES]
        for a, b in zip(ordered, ordered[1:]):
            assert a["y"] + a["height"] < b["y"], (a, b)

        cap_path = tmp / "live-narrow.png"
        rpc("capture", "--out", str(cap_path))
        assert cap_path.read_bytes()[:8] == b"\x89PNG\r\n\x1a\n"
    finally:
        if proc.poll() is None:
            proc.terminate()
            assert proc.wait(timeout=5) == 0, "app did not exit 0"
        shutil.rmtree(sock_dir, ignore_errors=True)


def main():
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    driver = os.environ.get("SDL_VIDEODRIVER", "")
    with tempfile.TemporaryDirectory(prefix="dagda-text-measure-") as d:
        tmp = Path(d)
        binary = tmp / "text-measurement"
        client = tmp / "dagda-client"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"], check=True, cwd=ROOT)
        subprocess.run([ODIN, "build", str(ROOT / "examples/dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client}"], check=True, cwd=ROOT)

        _, sum_default = check_final_frame(binary, tmp / "ff-default", "680x580", 1.0)
        _, sum_narrow = check_final_frame(binary, tmp / "ff-narrow", "420x820", 1.0)
        _, sum_scaled = check_final_frame(binary, tmp / "ff-scaled", "820x860", 1.5)

        assert sum_narrow["bubble.plain"] > sum_default["bubble.plain"], (sum_default, sum_narrow)
        assert sum_scaled["baseline"] > sum_default["baseline"], (sum_default, sum_scaled)

        check_live_toggle(binary, client, tmp)

    print(f"PASS: text measurement acceptance ({driver or 'default'} video driver)")


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, TimeoutError, EOFError, subprocess.CalledProcessError) as e:
        print(f"FAIL: {e}", file=sys.stderr)
        sys.exit(1)
