#!/usr/bin/env python3
"""Native Japanese IME acceptance probe for examples/shaped-text (#183).

Unlike e2e_shaped_text.py (injected SDL preedit), this drives the real OS
input method with OS-level input: Windows SendInput with the Microsoft
Japanese IME, macOS CGEvent at the HID tap with the built-in Japanese input
method selected through Text Input Sources (macos_ime_keys.swift). The
fixture runs WITHOUT --control-stdin, so its native IME subscription stays
active; its state is read from DAGDA_EDIT_TRACE and its COMMIT lines.

Steps (both platforms):
  1. build or take the fixture (--binary), launch it, wait for READY;
  2. select Japanese input (Windows: switch the window to the 0411 layout and
     open the IME; macOS: select ...Kotoeri.RomajiTyping.Japanese), and report
     the actual active input source / layout;
  3. click the field (caret at the end of "Hi مرحبا é ");
  4. case "compose": type n i h o n g o, then Return until the IME commits
     case "convert": type n i h o n g o, Space, then Return until it commits
     (at most 3 presses; the count is recorded). The expected commit is the
     candidate the IME was showing before acceptance (live conversion or the
     user dictionary decide it, e.g. 日本語 or にほんご), never hard-coded.
Checks per case, from the trace: composition started; at least two distinct
preedit updates; a Japanese candidate shown before acceptance; on every
composing frame the IME anchor equals the caret x, the caret lies on a
preedit cluster edge at the end of the IME-selected clause, and preedit
cluster extents are contiguous left to right; exactly one COMMIT, equal to
the initial line + the shown candidate; afterwards nothing is composing and
the caret is at the end. result.json keeps every composing frame. The transcript (--out DIR) keeps the trace, stdout, and results.

Exit: 0 all checks passed; 1 a check failed; 2 native input unavailable
(no Japanese IME, no event permission) — reported, never counted as a pass.

    python examples/shaped-text/tests/native_ime_probe.py --out ime-probe
    python examples/shaped-text/tests/native_ime_probe.py --binary shaped-text.exe --out ime-probe
"""
import argparse
import json
import os
import platform
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HERE = Path(__file__).resolve().parent
INITIAL = "Hi مرحبا é "
KEYS = ["n", "i", "h", "o", "n", "g", "o"]
FIXTURE_HEIGHT = 560  # examples/shaped-text window content height (points)
FIELD = (60.0, 120.0, 840.0, 72.0)  # examples/shaped-text field ID 1 bounds (points)
PANEL_TOLERANCE = 48.0  # points between the panel's left edge and the clause start
# Input-method panels sit by the text, never in the menu bar. Window Server's
# StatusIndicator (10x18 at the top of the screen) and Cursor windows come and
# go while typing, so a "new window" alone is not a candidate panel.
PANEL_MIN_SIZE = (40.0, 20.0)
NOT_PANEL_OWNERS = {"Window_Server"}


def panel_rejection(w, field_top):
    """Why a CGWindowList window is not an input-method panel, or None."""
    if w["owner"] in NOT_PANEL_OWNERS:
        return "owned by Window Server (status indicator / cursor)"
    if w["w"] < PANEL_MIN_SIZE[0] or w["h"] < PANEL_MIN_SIZE[1]:
        return f"smaller than {PANEL_MIN_SIZE[0]:.0f}x{PANEL_MIN_SIZE[1]:.0f} points"
    if w["y"] < field_top - 4:
        return "starts above the field (menu bar area)"
    return None


class Unavailable(Exception):
    pass


def parse_edit(line):
    out = {}
    for tok in line.split()[1:]:
        k, _, v = tok.partition("=")
        out[k] = v
    for k in ("seq", "field", "caret", "anchor", "preedit_sel_start", "preedit_sel_len", "preedit_caret", "ime_cursor"):
        out[k] = int(out[k])
    out["caret_x"] = float(out["caret_x"])
    out["ime"] = [int(v) for v in out["ime"].split(",")]
    out["clusters"] = [] if out["preedit_clusters"] == "-" else [
        tuple(float(v) for v in c.split(":")) for c in out["preedit_clusters"].split(",")]
    out["sel_x"] = None if out["preedit_sel_x"] == "-" else tuple(float(v) for v in out["preedit_sel_x"].split(":"))
    for k in ("text_hex", "preedit_hex"):
        out[k[:-4]] = "" if out[k] == "-" else bytes.fromhex(out[k]).decode()
    out["composing"] = out["composing"] == "true"
    out["focused"] = out["focused"] == "true"
    return out


def is_japanese(s):
    return all(0x3040 <= ord(c) <= 0x30FF or 0x4E00 <= ord(c) <= 0x9FFF or c == "ー" for c in s)


class Fixture:
    def __init__(self, binary, out):
        self.trace, self.stdout_path = out / "trace.txt", out / "stdout.txt"
        for p in (self.trace, self.stdout_path):
            p.unlink(missing_ok=True)
        env = dict(os.environ, DAGDA_EDIT_TRACE=str(self.trace))
        self.stdout = open(self.stdout_path, "wb")
        self.proc = subprocess.Popen([str(binary)], stdout=self.stdout, stderr=subprocess.STDOUT, env=env)

    def lines(self):
        try:
            return self.stdout_path.read_text(encoding="utf-8").splitlines()
        except FileNotFoundError:
            return []

    def edits(self):
        try:
            text = self.trace.read_text(encoding="utf-8")
        except FileNotFoundError:
            return []
        return [parse_edit(l) for l in text.splitlines() if l.startswith("EDIT ")]

    def wait(self, pred, timeout=10.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            got = pred()
            if got:
                return got
            if self.proc.poll() is not None:
                raise RuntimeError(f"fixture exited {self.proc.returncode}: {self.lines()}")
            time.sleep(0.05)
        return None

    def close(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.stdout.close()


# ---------------------------------------------------------------- macOS
class Mac:
    def __init__(self, out):
        self.helper = out / "macos_ime_keys"
        subprocess.run(["swiftc", "-O", "-o", str(self.helper), str(HERE / "macos_ime_keys.swift")], check=True)

    def run(self, *args, check=True):
        r = subprocess.run([str(self.helper), *map(str, args)], capture_output=True, text=True, timeout=30)
        if check and r.returncode != 0:
            raise Unavailable(f"{args}: {r.stdout.strip()} {r.stderr.strip()}")
        return r.stdout.strip()

    def prepare(self, fx):
        trust = self.run("trust")
        self.original = self.run("current").split("=", 1)[1]
        info = {"trust": trust, "original_source": self.original}
        if "post=false" in trust:
            raise Unavailable(f"event posting not permitted: {trust}")
        self.pid = fx.proc.pid
        self.window = self.settled_window()
        if not self.window:
            raise Unavailable("fixture window not found")
        info["window"] = self.window
        info["activate"] = self.run("activate", self.pid)
        return info

    def settled_window(self):
        """The fixture window's bounds once two reads agree: macOS 26 zooms a
        new window in from about 90% size, so an early read is off."""
        last = None
        for _ in range(40):
            out = self.run("window", self.pid, check=False)
            if out.startswith("WINDOW ") and "none" not in out:
                cur = [float(v) for v in out.split()[1:]]
                if cur == last:
                    return cur
                last = cur
            time.sleep(0.25)
        return last

    def click(self, x, y, attempt):
        """Click a content point. The content origin comes from the window
        height (the title bar is 28 points on macOS 15 and 32 on macOS 26).
        A retry re-reads the window and re-activates the fixture first."""
        if attempt:
            self.window = self.settled_window() or self.window
            self.attempts.append({"attempt": attempt, "activate": self.run("activate", self.pid, check=False)})
        else:
            self.attempts = [{"attempt": 0}]
        ox, oy = self.content_origin()
        sx, sy = ox + x, oy + y
        self.attempts[-1].update(window=self.window, at=self.run("at", sx, sy, check=False))
        self.run("click", sx, sy)

    def select_japanese(self):
        out = self.run("select-japanese", check=False)
        cur = self.run("current").split("=", 1)[1]
        if "Japanese" not in cur:
            raise Unavailable(f"Japanese input not selected: {out}; current={cur}")
        return {"select": out, "source_id": cur}

    def type(self, keys):
        self.run("keys", *keys)

    def others(self, pid):
        out = []
        for line in self.run("others", pid, check=False).splitlines():
            f = line.split()
            if len(f) == 8 and f[0] == "OTHER":
                out.append({"num": int(f[1]), "layer": int(f[2]), "owner": f[3],
                            "x": float(f[4]), "y": float(f[5]), "w": float(f[6]), "h": float(f[7])})
        return out

    def snap(self, path):
        """Full-screen screenshot (screencapture works on hosted runners)."""
        subprocess.run(["screencapture", "-x", str(path)], check=False, timeout=20)
        return Path(path).exists()

    def diffbox(self, a, b, min_y):
        f = self.run("diffbox", str(a), str(b), f"{min_y:.1f}", check=False).split()
        if len(f) >= 5 and f[0] == "DIFFBOX" and f[1] not in ("none", "error"):
            return {"x": float(f[1]), "y": float(f[2]), "w": float(f[3]), "h": float(f[4]), "raw": " ".join(f)}
        return {"none": " ".join(f)}

    def content_origin(self):
        """Screen points of the fixture's content (0,0): the window bounds
        include the title bar above a content area of the fixture's height."""
        wx, wy, _, wh = self.window
        return wx, wy + (wh - FIXTURE_HEIGHT)

    def macos_major(self):
        try:
            return int(platform.mac_ver()[0].split(".")[0])
        except ValueError:
            return 0

    def restore(self):
        if getattr(self, "original", None):
            self.run("select", self.original, check=False)


# ---------------------------------------------------------------- Windows
class Win:
    def __init__(self, out):
        import ctypes
        from ctypes import wintypes as wt
        self.c, self.wt = ctypes, wt
        self.u32, self.imm = ctypes.WinDLL("user32", use_last_error=True), ctypes.WinDLL("imm32")
        self.u32.GetKeyboardLayout.restype = ctypes.c_void_p
        self.imm.ImmGetDefaultIMEWnd.restype = wt.HWND
        self.u32.SendMessageW.restype = ctypes.c_ssize_t
        self.u32.SendMessageW.argtypes = [wt.HWND, wt.UINT, ctypes.c_size_t, ctypes.c_ssize_t]
        self.u32.PostMessageW.argtypes = [wt.HWND, wt.UINT, ctypes.c_size_t, ctypes.c_ssize_t]

    def find_window(self, pid):
        c, wt = self.c, self.wt
        found = []
        proc = c.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)

        def cb(hwnd, _):
            p = wt.DWORD()
            self.u32.GetWindowThreadProcessId(hwnd, c.byref(p))
            if p.value == pid and self.u32.IsWindowVisible(hwnd):
                found.append(hwnd)
            return True
        self.u32.EnumWindows(proc(cb), 0)
        return found[0] if found else None

    def layout(self):
        tid = self.u32.GetWindowThreadProcessId(self.hwnd, None)
        return (self.u32.GetKeyboardLayout(tid) or 0) & 0xFFFFFFFF

    def ime_open(self):
        ime = self.imm.ImmGetDefaultIMEWnd(self.hwnd)
        return bool(ime) and self.u32.SendMessageW(ime, 0x0283, 5, 0) != 0  # WM_IME_CONTROL, IMC_GETOPENSTATUS

    def prepare(self, fx):
        for _ in range(40):
            self.hwnd = self.find_window(fx.proc.pid)
            if self.hwnd:
                break
            time.sleep(0.25)
        if not self.hwnd:
            raise Unavailable("fixture window not found")
        self.u32.SetForegroundWindow(self.hwnd)
        self.original_layout = self.layout()
        dpi = self.u32.GetDpiForWindow(self.hwnd) or 96
        return {"hwnd": hex(self.hwnd), "original_layout": f"{self.original_layout:08x}", "dpi": dpi}

    def click(self, x, y, attempt):
        c, wt = self.c, self.wt
        scale = [1.0, (self.u32.GetDpiForWindow(self.hwnd) or 96) / 96.0][attempt % 2]
        pt = wt.POINT(int(x * scale), int(y * scale))
        self.u32.ClientToScreen(self.hwnd, c.byref(pt))
        self.u32.SetForegroundWindow(self.hwnd)
        self.u32.SetCursorPos(pt.x, pt.y)
        time.sleep(0.05)
        self.u32.mouse_event(0x0002, 0, 0, 0, 0)  # LEFTDOWN
        time.sleep(0.05)
        self.u32.mouse_event(0x0004, 0, 0, 0, 0)  # LEFTUP

    def select_japanese(self):
        # WM_INPUTLANGCHANGEREQUEST to the Japanese keyboard layout (0411).
        self.u32.PostMessageW(self.hwnd, 0x0050, 0, 0x04110411)
        time.sleep(0.8)
        lay = self.layout()
        if lay & 0xFFFF != 0x0411:
            raise Unavailable(f"Japanese layout not active (layout {lay:08x}); is the Microsoft IME installed?")
        if not self.ime_open():
            ime = self.imm.ImmGetDefaultIMEWnd(self.hwnd)
            self.u32.SendMessageW(ime, 0x0283, 6, 1)  # IMC_SETOPENSTATUS
            time.sleep(0.3)
        if not self.ime_open():
            self.type(["ime_on"])
            time.sleep(0.3)
        if not self.ime_open():
            raise Unavailable(f"Japanese IME did not open (layout {lay:08x})")
        return {"layout": f"{lay:08x}", "ime_open": True}

    def type(self, keys):
        vk = {"return": 0x0D, "space": 0x20, "escape": 0x1B, "ime_on": 0x16}
        for k in keys:
            code = vk.get(k, ord(k.upper()))
            self.u32.keybd_event(code, 0, 0, 0)
            time.sleep(0.05)
            self.u32.keybd_event(code, 0, 2, 0)  # KEYEVENTF_KEYUP
            time.sleep(0.15)

    def restore(self):
        if getattr(self, "hwnd", None) and getattr(self, "original_layout", 0):
            self.u32.PostMessageW(self.hwnd, 0x0050, 0, self.original_layout)


# ---------------------------------------------------------------- cases
def commits_of(fx):
    return [bytes.fromhex(l.split("=", 1)[1]).decode() for l in fx.lines() if l.startswith("COMMIT")]


def settle(fx, quiet=0.6, timeout=6.0):
    """Wait until the trace stops changing for `quiet` seconds."""
    deadline = time.monotonic() + timeout
    last, since = None, time.monotonic()
    while time.monotonic() < deadline:
        e = fx.edits()
        seq = e[-1]["seq"] if e else 0
        if seq != last:
            last, since = seq, time.monotonic()
        elif time.monotonic() - since >= quiet:
            break
        time.sleep(0.05)
    return fx.edits()[-1]


# Kotoeri's attachment to a freshly focused session is intermittent on hosted
# macOS runners: TIS reports Japanese but keys arrive as Latin. Pressing the
# JIS 英数 then かな keys inside the session attaches it (verification runs
# 47668092133 and 47668702576). Each remedy is followed by a one-key probe.
ATTACH_REMEDIES = ["none", "eisu+kana", "reselect+eisu+kana", "eisu+kana"]


def attach_ime(fx, os_, report):
    """Probe with one `n` until it composes, trying ATTACH_REMEDIES in order.
    The probe is removed with Delete (preedit or committed Latin) before the
    cases run. Never attaching is recorded, not raised: the cases then fail
    on composing=false."""
    tries = []
    report["ime_attach"] = {"attached": False, "attempt": None, "tries": tries}
    for i, remedy in enumerate(ATTACH_REMEDIES):
        t = {"attempt": i, "remedy": remedy}
        tries.append(t)
        if "reselect" in remedy:
            try:
                t["reselect"] = os_.select_japanese()
            except Unavailable as e:
                t["reselect"] = f"failed: {e}"
        if "eisu" in remedy:
            os_.type(["eisu", "kana"])
            settle(fx)
        before = settle(fx)
        os_.type(["n"])
        probe = settle(fx)
        t["composing"], t["preedit"] = probe["composing"], probe["preedit"]
        os_.type(["delete"])
        after = settle(fx)
        t["restored"] = not after["composing"] and after["text"] == before["text"]
        if probe["composing"]:
            report["ime_attach"].update(attached=True, attempt=i)
            return True
    return False


def geometry_problems(e):
    """Checks one composing frame's geometry; returns a list of problems."""
    out = []
    if abs(e["ime"][0] + e["ime_cursor"] - e["caret_x"]) > 1.0:
        out.append("IME anchor is not the caret")
    cl = e["clusters"]
    if cl:
        if len(cl) != len(list(e["preedit"])) and not any(0x300 <= ord(c) <= 0x36F for c in e["preedit"]):
            out.append(f"{len(cl)} cluster extents for {len(e['preedit'])} code points")
        edges = {round(x, 1) for c in cl for x in c}
        if not any(abs(e["caret_x"] - x) <= 1.0 for x in edges):
            out.append("caret not on a preedit cluster edge")
        for (a0, a1), (b0, b1) in zip(cl, cl[1:]):
            if a1 < a0 or abs(b0 - a1) > 1.0:
                out.append("preedit clusters not contiguous left to right")
                break
        if e["sel_x"] and abs(e["sel_x"][1] - e["caret_x"]) > 1.0:
            out.append("caret is not at the end of the IME-selected clause")
    return out


def run_case(fx, os_, name, keys, accept, report):
    """Type keys, then press `accept` until the input method commits (at
    most 3 times). The expected commit is the candidate the IME was showing
    (the last preedit), not a hard-coded string: live conversion and the
    user's dictionary decide it."""
    res = {"case": name, "keys": keys, "checks": {}}
    report["cases"].append(res)
    before = settle(fx)
    seq0, commits0 = before["seq"], len(commits_of(fx))
    base_text = before["text"]
    baseline = os_.others(fx.proc.pid) if hasattr(os_, "others") else None
    shot_dir = Path(report["out"])
    before_png = shot_dir / f"{name}-before.png"
    snapped = hasattr(os_, "snap") and os_.snap(before_png)
    os_.type(keys)
    shown = settle(fx)
    after_png = shot_dir / f"{name}-composing.png"
    snapped = snapped and os_.snap(after_png)
    if baseline is not None:
        # Device geometry: input-method windows that appeared while composing,
        # against the clause in screen points (app geometry + content origin).
        seen = {w["num"] for w in baseline}
        ox, oy = os_.content_origin()
        panels, ignored = [], []
        for w in os_.others(fx.proc.pid):
            if w["num"] in seen:
                continue
            why = panel_rejection(w, oy + FIELD[1])
            if why:
                ignored.append(dict(w, source="cgwindowlist", ignored=why))
            else:
                panels.append(dict(w, source="cgwindowlist"))
        # Reference x for a panel: the selected clause when converting;
        # otherwise the start of the composition, where Kotoeri's predictive
        # list opens (it appears in plain typing once words have been learned).
        sel, clusters = shown.get("sel_x"), shown.get("clusters")
        if sel:
            ref, clause_x = "clause", sel[0]
        elif clusters:
            ref, clause_x = "composition_start", clusters[0][0]
        else:
            ref, clause_x = "caret", shown["caret_x"]
        clause_x += ox
        field_x = FIELD[0] + ox  # the field's left edge, where a field-wide rect put the panel
        if snapped:
            # Changes below the field between the two screenshots: the
            # candidate panel (the preedit itself is inside the field).
            box = os_.diffbox(before_png, after_png, oy + FIELD[1] + FIELD[3] + 2)
            if "x" in box:
                box["source"] = "screenshot-diff"
                panels = panels + [box]
        res["device"] = {"content_origin": [ox, oy], "field_bottom_screen_y": oy + FIELD[1] + FIELD[3],
                         "clause_screen_x": clause_x,
                         "caret_screen_x": shown["caret_x"] + ox, "field_left_screen_x": field_x,
                         "ime_rect_app": shown["ime"], "panels": panels, "ignored_windows": ignored}
        # Space asks the input method to convert and show its candidates: then
        # a panel must be observed and placed at the clause. Plain typing does
        # not request one; a panel that appears anyway is still checked.
        # macOS 15's Kotoeri opens the list on the first Space; macOS 26's
        # converts the clause inline and opens it on the second (#379).
        requested = keys.count("space") >= (2 if os_.macos_major() >= 26 else 1)
        res["device"]["candidate_list_requested"] = requested
        res["device"]["panel_reference"] = ref
        if requested:
            res["checks"]["candidate_panel_observed"] = bool(panels)
        if panels:
            p = min(panels, key=lambda w: abs(w["x"] - clause_x))
            res["device"]["nearest_panel"] = p
            res["checks"]["candidate_panel_at_clause"] = abs(p["x"] - clause_x) <= PANEL_TOLERANCE
            res["checks"]["candidate_panel_not_at_field_left"] = abs(p["x"] - field_x) > PANEL_TOLERANCE or abs(clause_x - field_x) <= PANEL_TOLERANCE
        else:
            res["device"]["nearest_panel"] = None  # recorded; a failure when the list was requested
    res["shown_before_accept"] = {k: shown[k] for k in ("preedit", "preedit_sel_start", "preedit_sel_len",
                                                        "preedit_caret", "caret_x", "ime", "ime_cursor",
                                                        "preedit_clusters", "preedit_sel_x", "composing")}
    candidate = shown["preedit"] if shown["composing"] else None
    presses = 0
    while presses < 3 and len(commits_of(fx)) == commits0:
        os_.type([accept])
        presses += 1
        settle(fx)
    res["accept_presses"] = presses
    edits = [e for e in fx.edits() if e["seq"] > seq0]
    composing = [e for e in edits if e["composing"]]
    pre = []
    for e in composing:
        if e["preedit"] and (not pre or pre[-1] != e["preedit"]):
            pre.append(e["preedit"])
    res["preedit_updates"] = pre
    res["frames"] = [{k: e[k] for k in ("preedit", "preedit_sel_start", "preedit_sel_len", "preedit_caret",
                                        "caret_x", "ime_cursor", "preedit_clusters", "preedit_sel_x")}
                     for e in composing]
    problems = sorted({p for e in composing for p in geometry_problems(e)})
    res["geometry_problems"] = problems
    commits = commits_of(fx)[commits0:]
    res["commits"] = commits
    c = res["checks"]
    c["ime_rect_is_narrow_at_clause_on_cocoa"] = (not hasattr(os_, "others")) or all(
        e["ime"][2] < 200 and (e["sel_x"] is None or abs(e["ime"][0] - int(e["sel_x"][0])) <= 1) for e in composing)
    c["composition_started"] = bool(composing)
    c["preedit_updates>=2"] = len(pre) >= 2
    c["candidate_shown_before_accept"] = bool(candidate) and is_japanese(candidate)
    c["preedit_geometry"] = bool(composing) and not problems
    c["anchor_right_of_text"] = bool(composing) and all(e["caret_x"] >= before["caret_x"] - 0.5 for e in composing)
    c["one_commit"] = len(commits) == 1
    final = commits[-1] if commits else ""
    added = final[len(base_text):] if final.startswith(base_text) else None
    res["committed"] = added
    c["commit_is_shown_candidate"] = added is not None and added == candidate
    after = settle(fx)
    c["not_composing_after"] = not after["composing"]
    c["caret_at_end"] = after["caret"] == len(final.encode())
    res["passed"] = all(c.values())
    return res["passed"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", help="prebuilt examples/shaped-text binary (default: build it)")
    ap.add_argument("--out", default="ime-probe")
    a = ap.parse_args()
    out = Path(a.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    system = platform.system()
    report = {"platform": platform.platform(), "system": system, "cases": [], "out": str(out)}
    binary = Path(a.binary) if a.binary else out / ("shaped-text.exe" if system == "Windows" else "shaped-text")
    if not a.binary:
        odin = [str(ROOT / "scripts" / "odin.sh")] if system != "Windows" else [os.environ.get("ODIN", "odin")]
        subprocess.run([*odin, "build", "examples/shaped-text", f"-collection:dagda={ROOT}", f"-out:{binary}"], cwd=ROOT, check=True)
    git = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    report["head"] = git
    code = 1
    os_ = None
    fx = Fixture(binary, out)
    try:
        os_ = Mac(out) if system == "Darwin" else Win(out) if system == "Windows" else None
        if os_ is None:
            raise Unavailable(f"no native IME driver for {system}")
        ready = fx.wait(lambda: next((l for l in fx.lines() if l.startswith("READY")), None))
        if not ready:
            raise RuntimeError("no READY")
        kv = dict(t.split("=", 1) for t in ready.split()[1:])
        cx, cy = (int(v) for v in kv["click"].split(","))
        if system == "Darwin":
            # Select the input source before the fixture is activated and
            # focused: an app that is already active with an open text input
            # context kept the previous source in CI (keys arrived as Latin).
            report["input"] = os_.select_japanese()
        report["prepare"] = os_.prepare(fx)
        for attempt in range(4):
            os_.click(cx, cy, attempt)
            if fx.wait(lambda: fx.edits() and fx.edits()[-1]["focused"], timeout=1.5):
                break
        else:
            report["click_attempts"] = getattr(os_, "attempts", None)
            raise Unavailable("could not focus the field with a native click")
        report["click_attempts"] = getattr(os_, "attempts", None)
        report["focused"] = fx.edits()[-1]
        if system == "Darwin":
            report["input_after_focus"] = os_.run("current")
            if "Japanese" not in report["input_after_focus"]:
                report["reselect"] = os_.select_japanese()
        else:
            report["input"] = os_.select_japanese()
        if system == "Darwin":
            attach_ime(fx, os_, report)
        ok1 = run_case(fx, os_, "compose", KEYS, "return", report)
        ok2 = run_case(fx, os_, "convert", KEYS + ["space"], "return", report)
        # A second Space opens Kotoeri's candidate list: the panel whose
        # placement follows the IME rect (#183 Cocoa candidate placement).
        ok3 = run_case(fx, os_, "candidates", KEYS + ["space", "space"], "return", report)
        attached = system != "Darwin" or report["ime_attach"]["attached"]
        code = 0 if attached and ok1 and ok2 and ok3 else 1
    except Unavailable as e:
        report["unavailable"] = str(e)
        code = 2
    except Exception as e:  # noqa: BLE001 - recorded in the transcript
        report["error"] = repr(e)
        code = 1
    finally:
        if os_ is not None:
            try:
                os_.restore()
            except Exception:  # noqa: BLE001
                pass
        fx.close()
        report["exit"] = code
        # unavailable (2) means no Japanese IME was driven: never a pass.
        report["status"] = {0: "passed", 1: "failed", 2: "unavailable"}.get(code, "error")
        (out / "result.json").write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        # Console: ASCII-escaped, so a cp1252 Windows console can print it
        # (the UTF-8 file above is the readable transcript).
        print(json.dumps(report, ensure_ascii=True, indent=2))
    return code


if __name__ == "__main__":
    sys.exit(main())
