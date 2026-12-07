#!/usr/bin/env python3
"""Acceptance for Label_Style.inset (#241, examples/label-inset).

Runs the real app on a driver socket at three window sizes (fitted canvas
scales 1, 2 and 0.5625) and, from a separate dagda-client process:

  - inspect reports "inset":0 on the boxless status items and the notes, and
    no inset on the boxed label;
  - every label's box is the size sdlhost.measure_canvas_element gave it;
  - in the window capture, the left status item's text starts at its box's
    left edge, the right one's ends at its right edge, the two-line notes
    start at their left edge, no text pixel falls outside a status box, and
    the boxed label's text starts after the host's 16-point padding;
  - after the Next button (a driver invoke, the same handler a click
    reaches) changes both status texts, the boxes are re-measured: the right
    item grows to the left and still ends at the same edge.

Then `dagda verify` checks the example in its 12 configurations (light and
dark, widths 360, 640 and 1280, text scale 1 and 4): it passes, and the build
with -define:LABEL_INSET_LEGACY=true (inset omitted, boxes the bare text
width, as the issue found it) fails with text_overflow on both status items.
Set LABEL_INSET_SKIP_VERIFY=1 to skip that part.

Usage:
    SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy python3 examples/label-inset/tests/e2e_label_inset.py
    SDL_VIDEODRIVER=offscreen SDL_AUDIODRIVER=dummy python3 examples/label-inset/tests/e2e_label_inset.py
"""

import json
import os
import runpy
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
decode_png_rgb = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]

CANVAS_W, CANVAS_H = 640, 360
MARGIN = 12
STATUS = {"box": "none", "font_size": 16, "valign": "middle", "inset": 0}


def is_ink(p):
    """Label text (the host's light label color) or its antialiased core."""
    return min(p) > 110 and max(p) - min(p) < 60


def build(out: Path, *defines):
    cmd = [ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{out}", *(f"-define:{d}" for d in defines)]
    subprocess.run(cmd, check=True, cwd=ROOT)


class App:
    def __init__(self, binary: Path, client: Path, size: str, tmp: Path):
        self.client, self.tmp = client, tmp
        self.sock_dir = Path(tempfile.mkdtemp(prefix="dagda-inset-"))
        self.sock = self.sock_dir / "s.sock"
        self.proc = subprocess.Popen([str(binary), "--size", size, "--socket", str(self.sock)],
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.buf, self.lines, self.n = bytearray(), [], 0
        self.wait("READY")
        deadline = time.monotonic() + TIMEOUT
        while not self.sock.exists():
            assert time.monotonic() < deadline, "socket never appeared"
            time.sleep(0.05)

    def wait(self, want, start=0):
        deadline = time.monotonic() + TIMEOUT
        while True:
            if want in self.lines[start:]:
                return
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError(f"no {want!r} in {self.lines[start:]}")
            ready, _, _ = select.select([self.proc.stdout.fileno()], [], [], left)
            if ready:
                chunk = os.read(self.proc.stdout.fileno(), 65536)
                if not chunk:
                    raise EOFError(f"app exited: {self.proc.stderr.read().decode(errors='replace')}")
                self.buf.extend(chunk)
                while (nl := self.buf.find(b"\n")) >= 0:
                    self.lines.append(self.buf[:nl].decode())
                    del self.buf[: nl + 1]

    def client_json(self, *args):
        out = subprocess.run([str(self.client), str(self.sock), *args], capture_output=True, text=True, timeout=TIMEOUT)
        resp = json.loads(out.stdout)
        assert resp.get("ok") is True, (args, resp, out.stderr)
        return resp

    def inspect(self):
        return {e["role"]: e for e in self.client_json("inspect")["elements"]}

    def capture(self):
        self.n += 1
        path = self.tmp / f"capture{self.n}.png"
        self.client_json("capture", "--out", str(path))
        w, h, px = decode_png_rgb(path)
        return path, w, h, px

    def invoke(self, el_id, action):
        start = len(self.lines)
        self.client_json("invoke", str(el_id), action)
        return start

    def close(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                assert self.proc.wait(timeout=5) == 0, "app did not exit 0"
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
                raise
        shutil.rmtree(self.sock_dir, ignore_errors=True)


def ink_box(shot, rect, grow=0):
    """Pixel bbox (x0, y0, x1, y1) of ink inside rect grown by `grow` pixels."""
    _, w, h, px = shot
    x0, y0 = max(int(rect[0]) - grow, 0), max(int(rect[1]) - grow, 0)
    x1, y1 = min(int(rect[0] + rect[2] + 0.999) + grow, w), min(int(rect[1] + rect[3] + 0.999) + grow, h)
    xs, ys = [], []
    for y in range(y0, y1):
        row = y * w
        for x in range(x0, x1):
            i = (row + x) * 3
            if is_ink(tuple(px[i : i + 3])):
                xs.append(x)
                ys.append(y)
    if not xs:
        return None
    return min(xs), min(ys), max(xs) + 1, max(ys) + 1


def bands(shot, rect):
    _, w, _, px = shot
    rows = []
    for y in range(int(rect[1]), int(rect[1] + rect[3])):
        row = y * w
        if any(is_ink(tuple(px[(row + x) * 3 : (row + x) * 3 + 3])) for x in range(int(rect[0]), int(rect[0] + rect[2]))):
            rows.append(y)
    out = []
    for r in rows:
        if out and r == out[-1][1] + 1:
            out[-1][1] = r
        else:
            out.append([r, r])
    return out


def rect_of(el):
    b = el["bounds"]
    return (b["x"], b["y"], b["width"], b["height"])


def check(app: App, size, report):
    win_w, win_h = (int(v) for v in size.split("x"))
    s = min(win_w / CANVAS_W, win_h / CANVAS_H)
    off_x = (win_w - CANVAS_W * s) / 2
    canvas_right = off_x + CANVAS_W * s
    edge_tol = 2 * s + 2  # a glyph's side bearing, in pixels

    els = app.inspect()
    pos, saved, notes, note = els["status.position"], els["status.saved"], els["notes"], els["note"]
    assert pos["style"] == {**STATUS, "align": "left"}, pos.get("style")
    assert saved["style"] == {**STATUS, "align": "right"}, saved.get("style")
    assert notes["style"] == {"box": "none", "font_size": 16, "align": "left", "valign": "top", "inset": 0}, notes.get("style")
    assert note["style"] == {"font_size": 16, "align": "left"}, note.get("style")

    p, sv, nt, bx = rect_of(pos), rect_of(saved), rect_of(notes), rect_of(note)
    # Placement from the app's measured sizes.
    assert abs(p[0] - (off_x + MARGIN * s)) < 0.01, (p, off_x, s)
    assert abs(sv[0] + sv[2] - (canvas_right - MARGIN * s)) < 0.01, (sv, canvas_right, s)

    shot = app.capture()
    assert (shot[1], shot[2]) == (win_w, win_h), (shot[1], shot[2], size)

    # Status items: flush with their own edges, nothing outside the box.
    ip = ink_box(shot, p)
    assert ip, f"{size}: no text in status.position"
    assert 0 <= ip[0] - p[0] <= edge_tol, f"{size}: position ink starts {ip[0] - p[0]:.2f}px into its box"
    assert ink_box(shot, p, grow=8) == ip, f"{size}: position text outside its box: {ink_box(shot, p, grow=8)} vs {ip}"
    isv = ink_box(shot, sv)
    assert isv, f"{size}: no text in status.saved"
    assert 0 <= sv[0] + sv[2] - isv[2] <= edge_tol, f"{size}: saved ink ends {sv[0] + sv[2] - isv[2]:.2f}px before its edge"
    assert ink_box(shot, sv, grow=8) == isv, f"{size}: saved text outside its box"

    # Two-line notes, flush left.
    inotes = ink_box(shot, nt)
    assert inotes and 0 <= inotes[0] - nt[0] <= edge_tol, f"{size}: notes ink {inotes} box {nt}"
    nb = bands(shot, nt)
    assert len(nb) == 2, f"{size}: expected 2 note lines, got {nb}"
    assert inotes[2] <= nt[0] + nt[2], f"{size}: notes text past the right edge"

    # Boxed label, inset omitted: the host padding, max(16 x clamped scale, 10).
    pad = max(16 * min(max(s, 0.4), 2.0), 10)
    ibx = ink_box(shot, bx)
    assert ibx, f"{size}: no text in note"
    assert pad - 1 <= ibx[0] - bx[0] <= pad + edge_tol, f"{size}: boxed ink starts {ibx[0] - bx[0]:.2f}px in, padding {pad:.2f}"

    report.append(
        f"{size} (scale {s:g}): position box x={p[0]:.2f} ink x={ip[0]}; saved box right={sv[0] + sv[2]:.2f} ink right={isv[2]}; "
        f"notes 2 lines ink x={inotes[0]} box x={nt[0]:.2f}; boxed ink {ibx[0] - bx[0]:.2f}px in (pad {pad:.2f})"
    )
    return saved


def run_window(binary, client, size, tmp, report):
    app = App(binary, client, size, tmp)
    try:
        before = check(app, size, report)
        assert before["text"] == "Saved", before["text"]
        start = app.invoke(5, "activate")
        app.wait("SLIDE 2", start)
        after = check(app, size, report)
        assert after["text"] == "Unsaved changes", after["text"]
        assert app.inspect()["status.position"]["text"] == "Slide 2 of 3"
        b0, b1 = before["bounds"], after["bounds"]
        assert b1["width"] > b0["width"], (b0, b1)
        assert abs((b0["x"] + b0["width"]) - (b1["x"] + b1["width"])) < 0.01, (b0, b1)
        report.append(f"{size}: after Next, saved re-measured {b0['width']:.2f} -> {b1['width']:.2f}, right edge kept")
    finally:
        app.close()


def run_verify(dagda: Path, tmp: Path, report):
    env = {k: v for k, v in os.environ.items() if k != "DAGDA_ROOT"}
    ok = subprocess.run([str(dagda), "verify", str(EXAMPLE), "--dagda", str(ROOT), "--out", str(tmp / "verify"), "--json"],
                        capture_output=True, text=True, timeout=900, env=env)
    out = json.loads(ok.stdout)
    assert ok.returncode == 0 and out["ok"], f"verify failed:\n{ok.stdout[-4000:]}\n{ok.stderr[-2000:]}"
    counts = out["result"]["counts"]
    assert counts["runs"] == 12 and counts["findings"] == 0 and counts["failed_runs"] == 0, counts
    report.append(f"verify: passed, {counts['runs']} runs, 0 findings")

    legacy = subprocess.run([str(dagda), "verify", str(EXAMPLE), "--dagda", str(ROOT), "--define", "LABEL_INSET_LEGACY=true",
                             "--out", str(tmp / "verify-legacy"), "--json"], capture_output=True, text=True, timeout=900, env=env)
    out = json.loads(legacy.stdout)
    assert legacy.returncode == 1 and not out["ok"], f"legacy build should fail verify: {legacy.stdout[-2000:]}"
    findings = out["result"]["findings"]
    overflowing = sorted(f["element"]["role"] for f in findings if f["check"] == "text_overflow")
    assert overflowing == ["status.position", "status.saved"], [(f["check"], f["element"]) for f in findings]
    assert all(f["failing_configs"] == 12 for f in findings), [f["failing_configs"] for f in findings]
    report.append(f"verify LABEL_INSET_LEGACY=true: text_overflow on {', '.join(overflowing)} in 12 of 12 configurations")


def main():
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    driver = os.environ.get("SDL_VIDEODRIVER", "")
    report = []
    with tempfile.TemporaryDirectory(prefix="dagda-label-inset-") as d:
        tmp = Path(d)
        binary, client, dagda = tmp / "label-inset", tmp / "dagda-client", tmp / "dagda"
        build(binary)
        subprocess.run([ODIN, "build", str(ROOT / "examples/dagda-client"), f"-collection:dagda={ROOT}", f"-out:{client}"], check=True, cwd=ROOT)
        for size in ("640x360", "1280x720", "360x360"):
            run_window(binary, client, size, tmp, report)
        if os.environ.get("LABEL_INSET_SKIP_VERIFY") != "1":
            subprocess.run([ODIN, "build", str(ROOT / "tools/dagda"), f"-collection:dagda={ROOT}", f"-out:{dagda}"], check=True, cwd=ROOT)
            run_verify(dagda, tmp, report)
    for line in report:
        print(line)
    print(f"PASS: label inset acceptance ({driver or 'default'} video driver)")


if __name__ == "__main__":
    try:
        main()
    except (AssertionError, TimeoutError, EOFError, subprocess.CalledProcessError) as e:
        print(f"FAIL: {e}", file=sys.stderr)
        sys.exit(1)
