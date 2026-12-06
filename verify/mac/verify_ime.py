#!/usr/bin/env python3
"""Independent macOS OS-receipt verification for #183 (shaped-text, real Japanese IME).

Verification-only. Drives a prebuilt examples/shaped-text binary on the Cocoa
video driver with:
  - Text Input Sources: enables Kotoeri Romaji and Kana typing, selects the
    Romaji Japanese (hiragana) mode, and records the TISInputSourceID the OS
    reports before and after every key;
  - CGEvent keyboard/mouse events posted at the HID event tap (macnative), so the
    real input method composes. Nothing injects SDL TEXT_EDITING.

OS receipts collected, each compared with the fixture's DAGDA_EDIT_TRACE:
  - candidate: every on-screen window (CGWindowList) that is not the fixture's
    and appears during composition (prediction / candidate panels of the input
    method), with its global rectangle, compared with the field and IME anchor;
  - caret: window screenshots (screencapture -l) taken while idle; pixels that
    change between shots in the field band are the blinking painted caret,
    whose x is compared with the trace caret_x and IME anchor;
  - screenshots of the live preedit after each key.

Sequence: click field end, n i h o n g o (live preedit), Space (convert),
Space (candidate list), Return (one commit). The original input source and
frontmost app are restored and re-read on exit. All waits are bounded.
Exit: 0 every hard check passed, 1 a check failed, 2 native input unavailable.
"""
import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fixture_app  # noqa: E402

ROMAJI_MODE = "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"
ENABLE = [
    "com.apple.inputmethod.Kotoeri.RomajiTyping",
    "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese",
    "com.apple.inputmethod.Kotoeri.KanaTyping",
    "com.apple.inputmethod.Kotoeri.KanaTyping.Japanese",
]
INITIAL = "Hi \u0645\u0631\u062d\u0628\u0627 e\u0301 "  # e + U+0301, as the fixture
FIELD = (60, 120, 840, 72)
CONTENT = [960, 400]  # overridden by --content-height (d97b66c: 560)


class Unavailable(Exception):
    pass


def is_japanese(s):
    return bool(s) and all(0x3040 <= ord(c) <= 0x30FF or 0x4E00 <= ord(c) <= 0x9FFF or c == "ー" for c in s)


def parse_edit(line):
    out = dict(t.split("=", 1) for t in line.split()[1:])
    for k in ("seq", "field", "caret", "anchor", "ime_cursor", "preedit_sel_start", "preedit_sel_len", "preedit_caret"):
        if k in out:
            out[k] = int(out[k])
    def spans(v):
        return [] if v in (None, "-", "") else [tuple(float(x) for x in p.split(":")) for p in v.split(",")]
    out["clusters"] = spans(out.get("preedit_clusters"))
    sx = spans(out.get("preedit_sel_x"))
    out["sel_x"] = sx[0] if sx else None
    out["caret_x"] = float(out["caret_x"])
    out["ime"] = [int(v) for v in out["ime"].split(",")]
    for k in ("text_hex", "preedit_hex"):
        out[k[:-4]] = "" if out[k] == "-" else bytes.fromhex(out[k]).decode()
    out["composing"] = out["composing"] == "true"
    out["focused"] = out["focused"] == "true"
    return out


class Run:
    def __init__(self, a):
        self.a = a
        self.out = Path(a.out).resolve()
        self.out.mkdir(parents=True, exist_ok=True)
        self.helper = a.helper
        self.log_lines = []
        self.report = {"binary": a.binary, "fixture_sha": a.sha, "label": a.label, "steps": [], "checks": {}, "limits": []}

    def log(self, msg):
        line = f"[{time.strftime('%H:%M:%S')}] {msg}"
        print(line, flush=True)
        self.log_lines.append(line)

    def nat(self, *args, timeout=20, check=True):
        r = subprocess.run([self.helper, *map(str, args)], capture_output=True, text=True, timeout=timeout)
        try:
            data = json.loads(r.stdout.strip().splitlines()[-1])
        except (ValueError, IndexError):
            data = {"raw": r.stdout, "stderr": r.stderr}
        if check and r.returncode != 0:
            raise Unavailable(f"macnative {args[0]} failed rc={r.returncode}: {data}")
        return data

    # fixture -----------------------------------------------------------
    def start_fixture(self):
        self.trace = self.out / "edit-trace.txt"
        self.stdout_path = self.out / "fixture-stdout.txt"
        for f in (self.trace, self.stdout_path):
            f.unlink(missing_ok=True)
        self.stdout_path.touch()
        env = {"DAGDA_EDIT_TRACE": str(self.trace), "SDL_VIDEODRIVER": "cocoa"}
        if self.a.launch == "app":
            app, exe, sign = fixture_app.make_app(self.a.binary, "shaped-text", "dev.dagda.verify.shaped-text", self.out)
            pid, cmd = fixture_app.launch(app, exe, env, self.stdout_path)
            self.proc = fixture_app.Proc(pid)
            self.report["launch"] = {"mode": "app", "app": str(app), "bundle_id": "dev.dagda.verify.shaped-text", "codesign": sign, "open": cmd, "pid": pid}
        else:
            import os
            self.fx_out = open(self.stdout_path, "wb")
            self.proc = subprocess.Popen([self.a.binary], stdout=self.fx_out, stderr=subprocess.STDOUT, env=dict(os.environ, **env))
            self.report["launch"] = {"mode": "direct", "argv": [self.a.binary], "pid": self.proc.pid}

    def lines(self):
        return self.stdout_path.read_text(encoding="utf-8", errors="replace").splitlines() if self.stdout_path.exists() else []

    def edits(self):
        if not self.trace.exists():
            return []
        return [parse_edit(l) for l in self.trace.read_text(encoding="utf-8").splitlines() if l.startswith("EDIT ")]

    def wait(self, pred, timeout):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            got = pred()
            if got:
                return got
            if self.proc.poll() is not None:
                raise RuntimeError(f"fixture exited rc={self.proc.returncode}: {self.lines()[-10:]}")
            time.sleep(0.05)
        return None

    # receipts ----------------------------------------------------------
    def shot(self, name, full=False):
        p = self.out / f"{name}.png"
        cmd = ["screencapture", "-x"] + ([] if full else ["-o", "-l", str(self.win["id"])]) + [str(p)]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
        return str(p) if r.returncode == 0 and p.exists() else None

    def foreign_windows(self):
        return [w for w in self.nat("windows")["windows"] if w["pid"] != self.proc.pid]

    def step(self, label, keys):
        before = {w["id"] for w in self.foreign_windows()}
        posted = self.nat("keys", "--pid", self.proc.pid, *keys)
        time.sleep(0.5)
        e = self.edits()[-1]
        src = self.nat("tis-current")["id"]
        new = [w for w in self.foreign_windows() if w["id"] not in self.baseline]
        rec = {
            "label": label, "keys": keys, "tap": posted.get("tap"), "tis_after": src,
            "composing": e["composing"], "preedit": e["preedit"], "preedit_caret": e.get("preedit_caret"),
            "preedit_sel": [e.get("preedit_sel_start"), e.get("preedit_sel_len")], "clusters": e["clusters"], "sel_x": e["sel_x"],
            "caret_x": e["caret_x"], "ime": e["ime"], "ime_cursor": e["ime_cursor"],
            "new_foreign_windows": new, "appeared_this_step": [w for w in new if w["id"] not in before],
            "all_foreign_windows": self.foreign_windows(),
            "screenshot": self.shot(f"step-{len(self.report['steps']):02d}-{label}"),
        }
        rec["event_source"] = posted.get("source")
        self.report["steps"].append(rec)
        self.log(f"{label}: tis={src} composing={e['composing']} preedit={e['preedit']!r} caret_x={e['caret_x']} "
                 f"ime={e['ime']} ime_cursor={e['ime_cursor']} ime_windows={[(w['owner'], w['x'], w['y'], w['w'], w['h']) for w in new]}")
        return rec

    def attach_ime(self):
        """Bounded attach step. Probe with n; if it composes, that n starts the
        case. If it commits Latin, Backspace restores the text and the next
        user-level remedy is applied. Every attempt is recorded."""
        att = {"attempts": [], "attached": False}
        self.report["attach"] = att
        pid = self.proc.pid
        remedies = [
            ("none", lambda: None),
            ("JIS eisu then kana keys", lambda: self.nat("keys", "--pid", pid, "eisu", "sleep:300", "kana", "sleep:500", check=False)),
            ("reactivate app (Finder, then fixture)", lambda: (self.nat("activate", self.original_front["pid"], check=False),
                                                         time.sleep(0.5), self.nat("activate", pid, timeout=30, check=False))),
            ("TIS toggle US -> Japanese while front", lambda: (self.nat("tis-select", "com.apple.keylayout.US", check=False),
                                                              time.sleep(0.5), self.nat("tis-select", ROMAJI_MODE, check=False))),
            ("menu bar input menu via AX: Hiragana", lambda: (self.nat("input-menu", "Hiragana", check=False),
                                                             time.sleep(0.5), self.nat("activate", pid, timeout=30, check=False))),
        ]
        for name, remedy in remedies:
            out = remedy()
            time.sleep(0.8)
            before = self.edits()[-1]
            comps_before = len([l for l in self.lines() if l.startswith("COMPOSITION")])
            self.nat("keys", "--pid", pid, "n")
            time.sleep(0.6)
            e = self.edits()[-1]
            rec = {"remedy": name, "remedy_out": str(out)[:400], "tis": self.nat("tis-current")["id"],
                   "front": self.nat("front").get("pid"), "composing": e["composing"], "preedit": e["preedit"], "text": e["text"]}
            att["attempts"].append(rec)
            self.log(f"attach try [{name}]: composing={e['composing']} preedit={e['preedit']!r} tis={rec['tis']}")
            if e["composing"]:
                att["attached"], att["route"] = True, name
                att["comps_before_probe"] = comps_before  # the composing probe n opens the case's composition
                return
            if e["text"] != before["text"]:
                self.nat("keys", "--pid", pid, "delete")
                time.sleep(0.4)
                if self.edits()[-1]["text"] != INITIAL:
                    raise RuntimeError(f"attach probe could not restore the initial text: {self.edits()[-1]['text']!r}")
        att["route"] = None

    def record_attached_n(self):
        """The attach probe's n already composed: record it as the case's first step."""
        e = self.edits()[-1]
        rec = {"label": "key-n", "keys": ["n"], "tap": "cghidEventTap", "tis_after": self.nat("tis-current")["id"],
               "composing": e["composing"], "preedit": e["preedit"], "preedit_caret": e.get("preedit_caret"),
               "preedit_sel": [e.get("preedit_sel_start"), e.get("preedit_sel_len")], "clusters": e["clusters"], "sel_x": e["sel_x"],
               "caret_x": e["caret_x"], "ime": e["ime"], "ime_cursor": e["ime_cursor"], "new_foreign_windows": [],
               "appeared_this_step": [], "all_foreign_windows": self.foreign_windows(), "screenshot": self.shot("step-00-key-n"),
               "event_source": "nil", "attach_probe": True}
        self.report["steps"].append(rec)
        self.log(f"key-n (attach probe): composing=True preedit={e['preedit']!r} caret_x={e['caret_x']} ime={e['ime']}")

    def painted_caret(self, label):
        """Blink diff: idle, then up to 8 window shots 220 ms apart; return the
        x (window points) of changed pixels inside the field band, if any."""
        try:
            from PIL import Image, ImageChops
        except ImportError:
            self.report["limits"].append("Pillow unavailable: no painted-caret pixel receipt")
            return None
        time.sleep(0.8)
        shots = []
        for i in range(8):
            p = self.shot(f"caret-{label}-{i}")
            if p:
                shots.append(Image.open(p).convert("RGB"))
            time.sleep(0.22)
        if len(shots) < 2:
            return {"label": label, "error": "screencapture failed"}
        img_w, img_h = shots[0].size
        scale = img_w / self.win["w"]
        title = (img_h / scale) - CONTENT[1]  # title-bar height in points
        fx, fy, fw, fh = FIELD
        box = (int(fx * scale), int((title + fy) * scale), int((fx + fw) * scale), int((title + fy + fh) * scale))
        cols = set()
        for a, b in zip(shots, shots[1:]):
            d = ImageChops.difference(a.crop(box), b.crop(box)).convert("L").point(lambda v: 255 if v > 40 else 0)
            bb = d.getbbox()
            if bb:
                cols.add((bb[0], bb[2], bb[1], bb[3]))
        res = {"label": label, "scale": scale, "title_bar_pt": round(title, 2), "diff_boxes_px": sorted(cols),
               "trace": self.edits()[-1], "shots": [str(self.out / f"caret-{label}-{i}.png") for i in range(len(shots))]}
        if cols:
            x0 = min(c[0] for c in cols)
            x1 = max(c[1] for c in cols)
            res["caret_px_span"] = [x0, x1]
            res["painted_caret_x_pt"] = round(fx + (x0 + x1) / 2 / scale, 2)
            res["painted_caret_width_pt"] = round((x1 - x0) / scale, 2)
            res["painted_caret_height_pt"] = round(max(c[3] for c in cols) / scale - min(c[2] for c in cols) / scale, 2)
            # Annotated copy for human review: green = painted caret, red = IME anchor.
            e = self.edits()[-1]
            from PIL import ImageDraw
            ann = shots[0].copy()
            dr = ImageDraw.Draw(ann)
            ax = (e["ime"][0] + e["ime_cursor"]) * scale
            dr.line([(ax, box[1] - 12), (ax, box[1] - 2)], fill=(255, 0, 0), width=2)
            cx = (x0 + x1) / 2 + box[0]
            dr.line([(cx, box[3] + 2), (cx, box[3] + 12)], fill=(0, 160, 0), width=2)
            p = self.out / f"caret-{label}-annotated.png"
            ann.save(p)
            res["annotated"] = str(p)
        return res

    def preedit_ink(self, before, during):
        """x extent (window points) of pixels that differ between a frame before
        composition and one during it, inside the field band: the painted
        preedit (glyphs, underline, caret)."""
        try:
            from PIL import Image, ImageChops
        except ImportError:
            return None
        if not before or not during:
            return None
        a = Image.open(before["shots"][0]).convert("RGB")
        b = Image.open(during["shots"][0]).convert("RGB")
        scale, title = before["scale"], before["title_bar_pt"]
        fx, fy, fw, fh = FIELD
        box = (int(fx * scale), int((title + fy) * scale), int((fx + fw) * scale), int((title + fy + fh) * scale))
        d = ImageChops.difference(a.crop(box), b.crop(box)).convert("L").point(lambda v: 255 if v > 40 else 0)
        bb = d.getbbox()
        if not bb:
            return {"bbox_px": None}
        return {"bbox_px": bb, "x0_pt": round(fx + bb[0] / scale, 2), "x1_pt": round(fx + bb[2] / scale, 2)}

    def panel_from_pixels(self):
        """Candidate panel rectangle (global points) from screen pixels: the solid
        region that changed between the full-screen frames before Space and with
        the candidate list open, below the field. CGWindowList does not list the
        Kotoeri panel on macOS 15 (seen in run 47664919261)."""
        try:
            from PIL import Image, ImageChops
        except ImportError:
            return None
        a, b = self.report.get("pre_convert_fullscreen"), self.report.get("candidate_fullscreen")
        if not a or not b:
            return None
        A, B = Image.open(a).convert("RGB"), Image.open(b).convert("RGB")
        scr = self.report["env"]["screens"][0]
        scale = B.size[0] / scr["frame"][2]
        gx, gy = self.content
        fx, fy, fw, fh = FIELD
        top = int((gy + fy + fh + 2) * scale)
        bottom = int(B.size[1] - 80 * scale)  # above the Dock
        m = ImageChops.difference(A.crop((0, top, B.size[0], bottom)), B.crop((0, top, B.size[0], bottom))).convert("L").point(lambda v: 255 if v > 40 else 0)
        w, h = m.size
        px = m.load()
        cols = [x for x in range(w) if sum(1 for y in range(h) if px[x, y]) > 100 * scale]
        rows = [y for y in range(h) if sum(1 for x in range(w) if px[x, y]) > 100 * scale]
        if not cols or not rows:
            return {"found": False}
        return {"found": True, "x": round(min(cols) / scale, 1), "y": round((top + min(rows)) / scale, 1),
                "w": round((max(cols) - min(cols) + 1) / scale, 1), "h": round((max(rows) - min(rows) + 1) / scale, 1),
                "source": "full-screen pixel diff before Space vs candidate list open"}

    # main ----------------------------------------------------------------
    def run(self):
        env = self.nat("env")
        self.report["env"] = env
        self.original_source = env["input_source"]["id"]
        self.original_front = env["frontmost"]
        self.log(f"env: {json.dumps(env, ensure_ascii=False)}")
        if not env["post_event_access"]:
            raise Unavailable("CGPreflightPostEventAccess=false")
        if self.a.selector == "mine":
            self.report["tis_enable"] = self.nat("tis-enable", *ENABLE, check=False)
        self.report["tis_list"] = [s for s in self.nat("tis-list")["sources"] if "Kotoeri" in s["id"] or s["selected"]]
        self.log(f"tis enable: {self.report.get('tis_enable', 'skipped (owner selector)')}")

        # Warm the input method before the fixture exists: the first selection of
        # Kotoeri in a login session starts its IMK server; a text input context
        # created before that keeps sending Latin keys (seen in run 47663313640).
        warm = {"select": self.nat("tis-select", ROMAJI_MODE, check=False)} if self.a.selector == "mine" else None
        if warm is None:
            self.report["imk_warmup"] = "skipped (owner selector: no extra enable/select before launch)"
        if warm is not None:
            deadline = time.monotonic() + 15
            procs = ""
            while time.monotonic() < deadline and "JapaneseIM" not in procs:
                procs = subprocess.run(["pgrep", "-lf", "JapaneseIM"], capture_output=True, text=True).stdout
                time.sleep(0.3)
            warm["imk_process"] = procs.strip()
            warm["restore"] = self.nat("tis-select", self.original_source, check=False).get("current", {}).get("id")
            self.report["imk_warmup"] = warm
            self.log(f"IMK warm-up: {json.dumps(warm, ensure_ascii=False)[:600]}")
            if "JapaneseIM" not in procs:
                self.report["limits"].append("JapaneseIM process not observed within 15 s of selection")
        self.start_fixture()
        ready = self.wait(lambda: next((l for l in self.lines() if l.startswith("READY")), None), 30)
        if not ready:
            raise RuntimeError("fixture never printed READY")
        self.log(f"fixture pid={self.proc.pid} SDL_VIDEODRIVER=cocoa: {ready}")
        kv = dict(t.split("=", 1) for t in ready.split()[1:])
        cx, cy = (int(v) for v in kv["click"].split(","))
        wins = []
        for _ in range(40):
            wins = [w for w in self.nat("windows", self.proc.pid)["windows"] if w["layer"] == 0 and w["w"] > 100]
            if wins:
                break
            time.sleep(0.25)
        if not wins:
            raise Unavailable("fixture window not on screen (CGWindowList)")
        self.win = wins[0]
        self.content = (self.win["x"], self.win["y"] + self.win["h"] - CONTENT[1])
        self.report["content_size"] = CONTENT
        self.report["title_bar_pt_from_window"] = self.win["h"] - CONTENT[1]
        if self.win["w"] != CONTENT[0] or self.win["h"] - CONTENT[1] != 28:
            raise RuntimeError(f"window {self.win['w']}x{self.win['h']} does not match content {CONTENT} + 28 pt title bar")
        self.report["window"] = self.win
        self.report["content_origin_global"] = self.content
        self.log(f"window: {self.win}; content origin (global pt) {self.content}")

        act = self.nat("activate", self.proc.pid, timeout=30)
        self.log(f"activate: {act}")
        if act["front"]["pid"] != self.proc.pid:
            raise Unavailable(f"fixture could not be made frontmost: {act}")
        self.nat("click", "--pid", self.proc.pid, self.content[0] + cx, self.content[1] + cy)
        if not self.wait(lambda: (e := self.edits()) and e[-1]["focused"], 5):
            raise Unavailable("native click did not focus the field")
        focus = self.edits()[-1]
        self.report["focused"] = focus
        self.log(f"focused: caret={focus['caret']} caret_x={focus['caret_x']} text={focus['text']!r}")

        if self.a.selector == "owner":
            r = subprocess.run([self.a.owner_helper, "select-japanese"], capture_output=True, text=True, timeout=40)
            sel = {"owner_helper_output": r.stdout.strip().splitlines(), "rc": r.returncode, "current": self.nat("tis-current"),
                   "front": self.nat("front")}
        else:
            sel = self.nat("tis-japanese", "--pid", self.proc.pid, check=False, timeout=40)
        self.report["tis_select"] = sel
        self.log(f"tis-japanese: {json.dumps(sel, ensure_ascii=False)}")
        if sel.get("current", {}).get("id") != ROMAJI_MODE:
            raise Unavailable(f"OS reports input source {sel.get('current', {}).get('id')}, not {ROMAJI_MODE}; routes: {sel.get('tries')}")
        if self.edits()[-1]["composing"] or not self.edits()[-1]["focused"]:
            raise Unavailable("selection routes disturbed field focus/composition before typing")
        time.sleep(0.5)
        self.baseline = {w["id"] for w in self.foreign_windows()}
        self.report["caret_before"] = self.painted_caret("before")
        self.attach_ime()
        commits0 = len([l for l in self.lines() if l.startswith("COMMIT")])
        self.comps0 = self.report["attach"].get("comps_before_probe", len([l for l in self.lines() if l.startswith("COMPOSITION")]))

        if not self.report["attach"]["attached"]:
            self.report["checks"]["ime_attached_to_fixture"] = False
            self.log("input method never attached to this fixture session; case not run")
            return
        self.record_attached_n()
        for k in "ihongo":
            self.step(f"key-{k}", [k])
        self.report["caret_composing"] = self.painted_caret("composing")
        self.report["pre_convert_fullscreen"] = self.shot("pre-convert-fullscreen", full=True)
        self.step("space-convert", ["space"])
        self.step("space-candidates", ["space"])
        self.report["candidate_fullscreen"] = self.shot("candidates-fullscreen", full=True)
        self.report["candidate_trace"] = self.edits()[-1]
        imk = subprocess.run(["pgrep", "-f", "JapaneseIM"], capture_output=True, text=True).stdout.split()
        self.report["imk_pids"] = imk
        for i, pid in enumerate(imk[:3]):
            (self.out / f"ax-imk-{pid}.json").write_text(json.dumps(self.nat("ax", pid, 8, check=False), ensure_ascii=False, indent=1), encoding="utf-8")
        self.report["caret_converting"] = self.painted_caret("converting")
        last_composing = self.edits()[-1]
        for attempt in range(3):  # NATIVE_IME.md: Return, repeated until committed (at most 3)
            self.step(f"return-{attempt + 1}", ["return"])
            if self.wait(lambda: len([l for l in self.lines() if l.startswith("COMMIT")]) > commits0, 3):
                break
            last_composing = self.edits()[-1]
        self.report["returns_needed"] = attempt + 1
        time.sleep(2.0)  # bounded settle, then count: exactly one commit expected
        self.report["caret_after"] = self.painted_caret("after")
        self.check(focus, last_composing, commits0)

    def check(self, focus, last_composing, commits0):
        c = self.report["checks"]
        steps = self.report["steps"]
        typing = steps[:7]
        c["tis_romaji_during_every_key"] = all(s["tis_after"] == ROMAJI_MODE for s in steps)
        c["key_events_at_hid_tap"] = all(s["tap"] == "cghidEventTap" for s in steps)
        pre = []
        for s in typing:
            if s["composing"] and s["preedit"] and (not pre or pre[-1] != s["preedit"]):
                pre.append(s["preedit"])
        self.report["preedit_progression"] = pre
        c["live_preedit_>=4_distinct_updates"] = len(pre) >= 4
        c["preedit_is_kana_after_typing"] = is_japanese(typing[-1]["preedit"])
        comp = [s for s in steps if s["composing"]]
        c["trace_ime_anchor_eq_caret_x"] = bool(comp) and all(abs(s["ime"][0] + s["ime_cursor"] - s["caret_x"]) <= 1.0 for s in comp)
        # 8731450: under Cocoa the IME rect is narrowed to start at the active clause
        # (or the caret when nothing is selected) on the caret line, inside the field.
        def area_ok(s):
            x, y, w, h = s["ime"]
            start = s["sel_x"][0] if s.get("sel_x") else s["caret_x"]
            fx_, fy_, fw_, fh_ = FIELD
            return abs(x - int(start)) <= 1 and fx_ <= x and x + w <= fx_ + fw_ and fy_ <= y and y + h <= fy_ + fh_
        c["ime_area_starts_at_clause_or_caret_in_field(<=1pt)"] = bool(comp) and all(area_ok(s) for s in comp)
        self.report["ime_areas"] = [{"label": s["label"], "ime": s["ime"], "ime_cursor": s["ime_cursor"], "sel_x": s.get("sel_x"), "caret_x": s["caret_x"]} for s in comp]
        c["anchor_right_of_committed_text"] = bool(comp) and all(s["caret_x"] >= focus["caret_x"] - 0.5 for s in comp)

        # Cluster geometry (trace) on every composing step.
        geo = []
        for s in comp:
            cl, pc_ = s["clusters"], s.get("preedit_caret")
            prob = []
            if len(cl) != len(s["preedit"]):
                prob.append(f"{len(cl)} clusters for {len(s['preedit'])} runes")
            if cl and abs(cl[0][0] - focus["caret_x"]) > 0.5:
                prob.append(f"first cluster x0 {cl[0][0]} != insertion x {focus['caret_x']}")
            for (a0, a1), (b0, b1) in zip(cl, cl[1:]):
                if abs(a1 - b0) > 0.5 or a1 < a0:
                    prob.append(f"non-contiguous {a0}:{a1} {b0}:{b1}")
            if cl and pc_ is not None:
                edge = cl[0][0] if pc_ == 0 else cl[min(pc_, len(cl)) - 1][1]
                if abs(edge - s["caret_x"]) > 0.5:
                    prob.append(f"caret_x {s['caret_x']} not at cluster edge {edge} (preedit_caret={pc_})")
            geo.append({"label": s["label"], "preedit": s["preedit"], "sel": s["preedit_sel"], "preedit_caret": pc_,
                        "clusters": cl, "sel_x": s["sel_x"], "caret_x": s["caret_x"], "problems": prob})
        self.report["preedit_geometry"] = geo
        c["clusters_contiguous_from_insertion_and_caret_on_edge"] = bool(geo) and not any(g["problems"] for g in geo)

        # Painted preedit ink (screen pixels) vs cluster extents.
        ink = {}
        for label in ("composing", "converting"):
            st = self.report.get(f"caret_{label}") or {}
            r = self.preedit_ink(self.report.get("caret_before"), st)
            tr = st.get("trace") or {}
            if r and r.get("bbox_px") and tr.get("clusters"):
                r["clusters_x0"], r["clusters_x1"] = tr["clusters"][0][0], tr["clusters"][-1][1]
                r["ok"] = abs(r["x0_pt"] - r["clusters_x0"]) <= 3.0 and abs(r["x1_pt"] - max(r["clusters_x1"], tr["caret_x"] + 1)) <= 3.0
                c[f"painted_preedit_extent_matches_clusters_{label}(<=3pt)"] = r["ok"]
            ink[label] = r
        self.report["preedit_ink"] = ink

        # Painted caret (screen pixels) vs the trace frame captured with it.
        for label in ("composing", "converting", "after"):
            st = self.report.get(f"caret_{label}") or {}
            tr = st.get("trace")
            if "painted_caret_x_pt" in st and tr:
                c[f"painted_caret_eq_trace_caret_x_{label}(<=2pt)"] = abs(st["painted_caret_x_pt"] - tr["caret_x"]) <= 2.0
                c[f"painted_caret_eq_ime_anchor_{label}(<=2pt)"] = abs(st["painted_caret_x_pt"] - (tr["ime"][0] + tr["ime_cursor"])) <= 2.0

        # Painted caret (screen pixels) vs trace caret during composition.
        for key in ("caret_before", "caret_composing", "caret_converting", "caret_after"):
            r = self.report.get(key) or {}
            if "painted_caret_x_pt" not in r:
                self.report["limits"].append(f"{key}: no blink difference captured in the field band")
        final_edit = self.edits()[-1]

        # IME-owned windows: the OS placement of prediction / candidate panels.
        gx, gy = self.content
        fx, fy, fw, fh = FIELD
        ime_wins = {}
        system_owners = {"Window Server", "Dock", "Finder", "SystemUIServer", "Control Center", "Spotlight", "Notification Center", "WindowManager"}
        for s in steps[:-1]:
            for w in s["all_foreign_windows"]:
                if w["owner"] in system_owners or w.get("alpha", 1) == 0 or w["w"] < 40 or w["h"] < 40:
                    continue
                # A panel the input method shows near the field: overlaps the band from the field down.
                if not (w["y"] < gy + fy + fh + 300 and w["y"] + w["h"] > gy + fy and w["x"] < gx + fx + fw and w["x"] + w["w"] > gx):
                    continue
                key = (w["id"], w["x"], w["y"], w["w"], w["h"])
                ime_wins.setdefault(key, dict(w, first_seen=s["label"], preedit=s["preedit"], anchor_x_global=gx + s["ime"][0] + s["ime_cursor"],
                                              comp_start_x_global=gx + focus["caret_x"],
                                              area_x_global=gx + s["ime"][0],
                                              sel_x_global=[gx + v for v in s["sel_x"]] if s.get("sel_x") else None,
                                              field_global=[gx + fx, gy + fy, fw, fh]))
        cands = list(ime_wins.values())
        for w in cands:
            w["dx_from_composition_start"] = round(w["x"] - w["comp_start_x_global"], 1)
            w["dx_from_ime_anchor"] = round(w["x"] - w["anchor_x_global"], 1)
            w["top_minus_field_bottom"] = round(w["y"] - (gy + fy + fh), 1)
            w["dx_from_ime_area_x"] = round(w["x"] - w["area_x_global"], 1)
            if w.get("sel_x_global"):
                w["dx_from_selected_clause_x0"] = round(w["x"] - w["sel_x_global"][0], 1)
        self.report["ime_windows"] = cands
        if cands:
            near = [w for w in cands if -60 <= w["dx_from_composition_start"] and w["x"] <= gx + fx + fw
                    and -fh - 10 <= w["top_minus_field_bottom"] <= 60]
            c["os_candidate_window_placed_at_field_text"] = bool(near)
            # #183 asks for the IME window at the caret / converting clause, not at the field origin.
            c["os_candidate_window_x_at_clause_or_caret(<=40pt)"] = any(
                min(abs(w["x"] - w["anchor_x_global"]), abs(w["x"] - (w["sel_x_global"] or [w["anchor_x_global"]])[0]),
                    abs(w["x"] - w["comp_start_x_global"])) <= 40 for w in cands)
            self.report["ime_windows_near_field"] = [w["id"] for w in near]
        else:
            self.report["limits"].append("CGWindowList lists no IME panel window (Kotoeri panel hidden from the window list)")
        panel = self.panel_from_pixels()
        self.report["candidate_panel_pixels"] = panel
        tr = self.report.get("candidate_trace") or {}
        if panel and panel.get("found") and tr:
            clause_x0 = gx + (tr["sel_x"][0] if tr.get("sel_x") else focus["caret_x"])
            anchor = gx + tr["ime"][0] + tr["ime_cursor"]
            area_x = gx + tr["ime"][0]
            panel.update({"clause_x0_global": round(clause_x0, 2), "ime_anchor_global": round(anchor, 2), "ime_area_x_global": area_x,
                          "field_bottom_global": gy + fy + fh, "dx_clause": round(panel["x"] - clause_x0, 1),
                          "dx_anchor": round(panel["x"] - anchor, 1), "dx_area_origin": round(panel["x"] - area_x, 1),
                          "top_below_field": round(panel["y"] - (gy + fy + fh), 1)})
            c["os_candidate_panel_observed_on_screen"] = True
            c["os_candidate_panel_below_field(0..60pt)"] = 0 <= panel["top_below_field"] <= 60
            c["os_candidate_panel_x_at_clause_or_caret(<=40pt)"] = min(abs(panel["dx_clause"]), abs(panel["dx_anchor"])) <= 40
        else:
            c["os_candidate_panel_observed_on_screen"] = False

        commits = [bytes.fromhex(l.split("=", 1)[1]).decode() for l in self.lines() if l.startswith("COMMIT")][commits0:]
        comps = [l for l in self.lines() if l.startswith("COMPOSITION")][getattr(self, "comps0", 0):]
        self.report["commits"] = commits
        self.report["composition_lines"] = comps
        c["exactly_one_commit"] = len(commits) == 1
        self.report["imk_client_log_seen"] = any("IMKCFRunLoopWakeUpReliable" in l for l in self.lines())
        added = commits[0][len(INITIAL):] if commits and commits[0].startswith(INITIAL) else None
        self.report["committed_appended"] = added
        c["commit_is_initial_plus_japanese"] = added is not None and is_japanese(added)
        c["commit_equals_last_preedit"] = added == last_composing["preedit"]
        c["composition_start_end_once"] = comps == ["COMPOSITION start field=1", "COMPOSITION end field=1"]
        c["not_composing_after"] = not final_edit["composing"]
        c["caret_at_end_after"] = bool(commits) and final_edit["caret"] == len(commits[-1].encode())

    def restore(self):
        try:
            if getattr(self, "proc", None) and self.proc.poll() is None:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
        finally:
            r = {}
            if getattr(self, "original_source", None):
                r["select"] = self.nat("tis-select", self.original_source, check=False)
                r["source_restored"] = r["select"].get("current", {}).get("id") == self.original_source
            of = getattr(self, "original_front", None)
            if of and of.get("pid", -1) > 0:
                r["activate"] = self.nat("activate", of["pid"], check=False)
                r["front_restored"] = r["activate"].get("front", {}).get("pid") == of["pid"]
            self.report["restore"] = r
            self.log(f"restore: {json.dumps(r, ensure_ascii=False)}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", required=True)
    ap.add_argument("--helper", required=True)
    ap.add_argument("--sha", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--launch", choices=["app", "direct"], default="app")
    ap.add_argument("--selector", choices=["owner", "mine"], default="owner",
                    help="owner: the fixture owner's macos_ime_keys select-japanese at the SHA under test")
    ap.add_argument("--owner-helper", default="")
    ap.add_argument("--content-height", type=int, default=400)
    ap.add_argument("--label", default="", help="tree label for the report, e.g. baseline-2162007 / fix-8731450")
    a = ap.parse_args()
    CONTENT[1] = a.content_height
    run = Run(a)
    code = 1
    try:
        run.run()
        checks = run.report["checks"]
        code = 0 if checks and all(checks.values()) else 1
        if code and not run.report.get("attach", {}).get("attached") and not run.report.get("preedit_progression"):
            code = 4  # the input method never composed in this session (cold IMK), retryable
    except Unavailable as e:
        run.report["unavailable"] = str(e)
        code = 2
    except Exception as e:  # noqa: BLE001 - recorded
        run.report["error"] = repr(e)
    finally:
        run.restore()
        if run.report.get("restore", {}).get("source_restored") is False:
            run.report["checks"]["input_source_restored"] = False
            code = code or 1
        run.report["exit"] = code
        (run.out / "ime-receipts.json").write_text(json.dumps(run.report, ensure_ascii=False, indent=2), encoding="utf-8")
        (run.out / "ime-receipts.log").write_text("\n".join(run.log_lines) + "\n", encoding="utf-8")
        for k, v in run.report["checks"].items():
            print(f"{'PASS' if v else 'FAIL'} {k}")
        for lim in run.report["limits"]:
            print(f"LIMIT {lim}")
        print(f"verify_ime exit={code}")
    return code


if __name__ == "__main__":
    sys.exit(main())
