#!/usr/bin/env python3
"""Acceptance test for layout containers (#338, examples/layout-containers).

Checks:
  1. Driver `tree` geometry at three window widths (360x620, 900x620, 1280x620):
     - split pane (sidebar + splitter + main pane) fits with zero overlap;
     - variable-height message bubbles reflow and grow taller as width narrows;
     - wrap row of reaction chips wraps onto multiple lines at 360px and sits
       on one line at 900px and 1280px;
     - Arabic bubble mirrors automatically (author right of time, chips RTL);
     - Stack overlay badge (PIN) stays inside its bubble card at bottom-end.
  2. Determinism at fractional text scales (1.25 and 1.5): repeated --snap /
     --tree runs produce byte-identical PNGs and JSON trees.
  3. Live driver + control-stdin session:
     - dragging split.handle resizes sidebar and reflows bubbles;
     - scrolling timeline reveals offscreen bottom bubbles;
     - composer grows from 1 line to 3 lines to 5 lines, caps at 5 lines on
       8-line input (scrolling internally), and shrinks back to 1 line on Send;
     - toggling RTL mirrors the entire split pane and header row;
     - driver capture writes a valid PNG.
  4. `dagda verify` passes across light/dark schemes, widths [360, 900, 1280],
     and text scales [1, 1.5, 4].

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/layout-containers/tests/e2e_layout_containers.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/layout-containers/tests/e2e_layout_containers.py
"""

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
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
TIMEOUT = 15.0

ID_SIDEBAR_BG = 2
ID_SPLITTER = 20
ID_MAIN_BG = 22
ID_HEADER_TITLE = 30
ID_RTL_TOGGLE = 31
ID_LIST_VP = 40
ID_SCROLL = 41
ID_COMPOSER = 50
ID_SEND = 51

# Message 1 (Sam, 5 reaction chips): base 1000 + 1*16 = 1016
MSG1_BG = 1016
MSG1_BODY = 1019
MSG1_CHIPS = [1020, 1021, 1022, 1023, 1024]

# Message 2 (Ada, pinned overlay badge): base 1000 + 2*16 = 1032
MSG2_BG = 1032
MSG2_BADGE = 1041

# Message 3 (Arabic RTL auto): base 1000 + 3*16 = 1048
MSG3_AUTHOR = 1049
MSG3_TIME = 1050
MSG3_CHIPS = [1052, 1053, 1054]

# Message 5 (bottom message): base 1000 + 5*16 = 1080
MSG5_BODY = 1083


def by_id(tree_doc):
    return {e["id"]: e for e in tree_doc["elements"]}


def run_snap_tree(binary: Path, png_path: Path, tree_path: Path, size: str, text_scale: float = 1.0):
    env = dict(os.environ)
    env["DAGDA_APPEARANCE_TEXT_SCALE"] = f"{text_scale:g}"
    cmd = [str(binary), "--size", size, "--snap", str(png_path), "--tree", str(tree_path)]
    res = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=TIMEOUT)
    assert res.returncode == 0, f"{cmd} failed ({res.returncode}): {res.stderr}"
    png_bytes = png_path.read_bytes()
    assert png_bytes[:8] == b"\x89PNG\r\n\x1a\n", "invalid PNG"
    tree_bytes = tree_path.read_bytes()
    return png_bytes, tree_bytes, json.loads(tree_bytes.decode("utf-8"))


def check_three_widths(binary: Path, tmp: Path):
    trees = {}
    for w in (360, 900, 1280):
        _, _, doc = run_snap_tree(binary, tmp / f"w{w}.png", tmp / f"w{w}.json", f"{w}x620")
        els = by_id(doc)
        trees[w] = els

        sb = els[ID_SIDEBAR_BG]["bounds"]
        sp = els[ID_SPLITTER]["bounds"]
        mn = els[ID_MAIN_BG]["bounds"]
        comp = els[ID_COMPOSER]["bounds"]
        send = els[ID_SEND]["bounds"]

        # Split pane ordering and containment inside window.
        assert 0 <= sb["x"] and sb["x"] + sb["width"] < sp["x"], (w, sb, sp)
        assert sp["x"] + sp["width"] < mn["x"], (w, sp, mn)
        assert mn["x"] + mn["width"] <= w + 0.5, (w, mn)
        assert comp["x"] + comp["width"] < send["x"], (w, comp, send)
        assert send["x"] + send["width"] <= mn["x"] + mn["width"] + 0.5, (w, send, mn)

        # Stack overlay badge sits inside its bubble card at the bottom-end corner.
        bg2 = els[MSG2_BG]["bounds"]
        badge2 = els[MSG2_BADGE]["bounds"]
        assert badge2["x"] >= bg2["x"] - 0.5 and badge2["x"] + badge2["width"] <= bg2["x"] + bg2["width"] + 0.5, (w, bg2, badge2)
        assert abs((badge2["x"] + badge2["width"]) - (bg2["x"] + bg2["width"])) < 1.0, (w, bg2, badge2)
        assert abs((badge2["y"] + badge2["height"]) - (bg2["y"] + bg2["height"])) < 1.0, (w, bg2, badge2)

        # Arabic RTL bubble mirrors automatically: author on right, time on left, chips RTL.
        au3 = els[MSG3_AUTHOR]["bounds"]
        tm3 = els[MSG3_TIME]["bounds"]
        assert au3["x"] > tm3["x"], (w, au3, tm3)
        c0 = els[MSG3_CHIPS[0]]["bounds"]
        c1 = els[MSG3_CHIPS[1]]["bounds"]
        if abs(c0["y"] - c1["y"]) < 1.0:
            assert c0["x"] > c1["x"], (w, c0, c1)

    # Variable-height bubble grows taller as width narrows.
    h360 = trees[360][MSG1_BODY]["bounds"]["height"]
    h900 = trees[900][MSG1_BODY]["bounds"]["height"]
    h1280 = trees[1280][MSG1_BODY]["bounds"]["height"]
    assert h360 > h900 >= h1280, (h360, h900, h1280)

    # Reaction chips wrap onto multiple lines at 360px and stay on one line at 900px and 1280px.
    ys_360 = {round(trees[360][cid]["bounds"]["y"], 1) for cid in MSG1_CHIPS}
    ys_900 = {round(trees[900][cid]["bounds"]["y"], 1) for cid in MSG1_CHIPS}
    ys_1280 = {round(trees[1280][cid]["bounds"]["y"], 1) for cid in MSG1_CHIPS}
    assert len(ys_360) >= 2, f"expected chips to wrap at 360px, got ys={ys_360}"
    assert len(ys_900) == 1, f"expected single chip row at 900px, got ys={ys_900}"
    assert len(ys_1280) == 1, f"expected single chip row at 1280px, got ys={ys_1280}"


def check_fractional_determinism(binary: Path, tmp: Path):
    for scale in (1.25, 1.5):
        png1, tree1, _ = run_snap_tree(binary, tmp / f"det-{scale}-1.png", tmp / f"det-{scale}-1.json", "900x620", scale)
        png2, tree2, _ = run_snap_tree(binary, tmp / f"det-{scale}-2.png", tmp / f"det-{scale}-2.json", "900x620", scale)
        assert png1 == png2, f"non-deterministic PNG at scale {scale}"
        assert tree1 == tree2, f"non-deterministic tree JSON at scale {scale}"


def check_live_interactions(binary: Path, client: Path, tmp: Path):
    sock_dir = Path(tempfile.mkdtemp(prefix="dagda-lc-"))
    sock = sock_dir / "app.sock"
    proc = subprocess.Popen(
        [str(binary), "--size", "900x620", "--socket", str(sock), "--control-stdin"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    buf, lines = bytearray(), []

    def wait_for(prefix, start=0):
        deadline = time.monotonic() + TIMEOUT
        while True:
            for ln in lines[start:]:
                if ln.startswith(prefix):
                    return ln
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError(f"timed out waiting for {prefix!r}; got {lines[start:]}")
            r, _, _ = select.select([proc.stdout.fileno()], [], [], left)
            if r:
                chunk = os.read(proc.stdout.fileno(), 65536)
                if not chunk:
                    raise EOFError(f"app exited early: {proc.stderr.read().decode(errors='replace')}")
                buf.extend(chunk)
                while (nl := buf.find(b"\n")) >= 0:
                    lines.append(buf[:nl].decode())
                    del buf[: nl + 1]

    def send_ctrl(cmd_line: str):
        proc.stdin.write((cmd_line + "\n").encode("utf-8"))
        proc.stdin.flush()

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

        t0 = by_id(rpc("tree"))
        sb0 = t0[ID_SIDEBAR_BG]["bounds"]
        sp0 = t0[ID_SPLITTER]["bounds"]
        mn0 = t0[ID_MAIN_BG]["bounds"]
        b1_0 = t0[MSG1_BODY]["bounds"]
        comp0 = t0[ID_COMPOSER]["bounds"]
        assert abs(comp0["height"] - 57.0) < 1.0, f"expected 1-line composer ~57pt, got {comp0}"

        # 1. Drag resizable split pane rightward by +140pt.
        sx = sp0["x"] + sp0["width"] * 0.5
        sy = sp0["y"] + sp0["height"] * 0.5
        start = len(lines)
        send_ctrl(f"down {sx:.1f} {sy:.1f}")
        send_ctrl(f"move {sx + 140:.1f} {sy:.1f}")
        send_ctrl(f"up {sx + 140:.1f} {sy:.1f}")
        wait_for("SPLIT ", start)

        t1 = by_id(rpc("tree"))
        sb1 = t1[ID_SIDEBAR_BG]["bounds"]
        mn1 = t1[ID_MAIN_BG]["bounds"]
        b1_1 = t1[MSG1_BODY]["bounds"]
        assert sb1["width"] > sb0["width"] + 100, (sb0, sb1)
        assert mn1["width"] < mn0["width"] - 100, (mn0, mn1)
        assert b1_1["height"] >= b1_0["height"], (b1_0, b1_1)

        # 2. Scrolling column of variable-height bubbles.
        sc = rpc("raw", json.dumps({"op": "scroll", "id": ID_SCROLL}))
        container = sc.get("container")
        assert container and container["id"] == ID_SCROLL, sc
        max_y = container["max_offset"]["y"]
        assert max_y > 40, f"expected scrollable timeline, got max_offset={container['max_offset']}"
        rpc("raw", json.dumps({"op": "scroll-set", "id": ID_SCROLL, "x": 0, "y": max_y}))
        t_scrolled = by_id(rpc("tree"))
        assert t_scrolled[MSG5_BODY]["drawn"] is not None, "bottom message not drawn after scrolling to end"

        # 3. Composer grows from 1 line -> 3 lines -> 5 lines, caps at 5 lines on 8 lines.
        rev = 0
        start = len(lines)
        rpc("commit", str(ID_COMPOSER), "replace_text", str(rev), "text", "Line 1\nLine 2\nLine 3")
        wait_for("EDIT ", start)
        rev += 1
        t_c3 = by_id(rpc("tree"))
        h_c3 = t_c3[ID_COMPOSER]["bounds"]["height"]
        assert abs(h_c3 - 123.0) < 1.0, f"expected 3-line composer ~123pt, got {h_c3}"
        assert t_c3[ID_LIST_VP]["bounds"]["height"] < t1[ID_LIST_VP]["bounds"]["height"], "timeline did not shrink for composer"

        start = len(lines)
        rpc("commit", str(ID_COMPOSER), "replace_text", str(rev), "text", "L1\nL2\nL3\nL4\nL5")
        wait_for("EDIT ", start)
        rev += 1
        h_c5 = by_id(rpc("tree"))[ID_COMPOSER]["bounds"]["height"]
        assert abs(h_c5 - 189.0) < 1.0, f"expected 5-line composer ~189pt, got {h_c5}"

        start = len(lines)
        rpc("commit", str(ID_COMPOSER), "replace_text", str(rev), "text", "L1\nL2\nL3\nL4\nL5\nL6\nL7\nL8")
        wait_for("EDIT ", start)
        rev += 1
        h_c8 = by_id(rpc("tree"))[ID_COMPOSER]["bounds"]["height"]
        assert abs(h_c8 - h_c5) < 0.5, f"expected 8-line composer capped at 5-line height {h_c5}, got {h_c8}"

        # Sending resets composer to 1 line and appends a message.
        start = len(lines)
        rpc("invoke", str(ID_SEND), "activate")
        wait_for("SENT ", start)
        h_after_send = by_id(rpc("tree"))[ID_COMPOSER]["bounds"]["height"]
        assert abs(h_after_send - 57.0) < 1.0, f"expected composer reset to ~57pt, got {h_after_send}"

        # 4. Global RTL toggle mirrors split pane and header row.
        start = len(lines)
        rpc("invoke", str(ID_RTL_TOGGLE), "activate")
        wait_for("DIR rtl", start)
        t_rtl = by_id(rpc("tree"))
        assert t_rtl[ID_SIDEBAR_BG]["bounds"]["x"] > t_rtl[ID_SPLITTER]["bounds"]["x"] > t_rtl[ID_MAIN_BG]["bounds"]["x"], "split pane did not mirror in RTL"
        assert t_rtl[ID_HEADER_TITLE]["bounds"]["x"] > t_rtl[ID_RTL_TOGGLE]["bounds"]["x"], "header row did not mirror in RTL"

        cap = tmp / "live-rtl.png"
        rpc("capture", "--out", str(cap))
        assert cap.read_bytes()[:8] == b"\x89PNG\r\n\x1a\n"
    finally:
        if proc.poll() is None:
            proc.terminate()
            assert proc.wait(timeout=5) == 0, "app did not exit 0"
        shutil.rmtree(sock_dir, ignore_errors=True)


def check_dagda_verify(dagda_cli: Path, tmp: Path):
    out_dir = tmp / "verify"
    cmd = [
        str(dagda_cli),
        "verify",
        str(EXAMPLE),
        "--dagda",
        str(ROOT),
        "--out",
        str(out_dir),
        "--widths",
        "360,app,1280",
        "--schemes",
        "light,dark",
        "--text-scales",
        "1,1.5,4",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    assert res.returncode == 0, f"dagda verify failed ({res.returncode}):\n{res.stdout}\n{res.stderr}"
    reports = list(out_dir.glob("run-*/report.json"))
    assert len(reports) == 1, f"expected 1 verify report, found {reports}"
    rep = json.loads(reports[0].read_text(encoding="utf-8"))
    assert rep.get("ok") is True, rep
    assert len(rep.get("runs", [])) == 18, f"expected 18 verify runs (2 schemes * 3 widths * 3 scales), got {len(rep.get('runs', []))}"


def main():
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    video = os.environ.get("SDL_VIDEODRIVER", "")
    with tempfile.TemporaryDirectory(prefix="dagda-layout-containers-") as d:
        tmp = Path(d)
        binary = tmp / "layout-containers"
        client = tmp / "dagda-client"
        dagda_cli = tmp / "dagda"
        subprocess.run([ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"], check=True, cwd=ROOT)
        subprocess.run([ODIN, "build", str(ROOT / "examples/dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client}"], check=True, cwd=ROOT)
        subprocess.run([ODIN, "build", str(ROOT / "tools/dagda"), f"-collection:dagda={ROOT}", f"-out:{dagda_cli}"], check=True, cwd=ROOT)

        check_three_widths(binary, tmp)
        check_fractional_determinism(binary, tmp)
        check_live_interactions(binary, client, tmp)
        check_dagda_verify(dagda_cli, tmp)

    print(f"PASS: layout containers acceptance ({video or 'default'} video driver)")


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, TimeoutError, EOFError, subprocess.CalledProcessError) as e:
        print(f"FAIL: {e}", file=sys.stderr)
        sys.exit(1)
