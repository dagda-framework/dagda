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
INITIAL = "Hi مرحبا é "
FIELD = (60, 120, 840, 72)
CONTENT = (960, 400)


class Unavailable(Exception):
    pass


def is_japanese(s):
    return bool(s) and all(0x3040 <= ord(c) <= 0x30FF or 0x4E00 <= ord(c) <= 0x9FFF or c == "ー" for c in s)


def parse_edit(line):
    out = dict(t.split("=", 1) for t in line.split()[1:])
    for k in ("seq", "field", "caret", "anchor", "preedit_cursor", "preedit_len", "ime_cursor"):
        out[k] = int(out[k])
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
        self.report = {"binary": a.binary, "fixture_sha": a.sha, "steps": [], "checks": {}, "limits": []}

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
            "composing": e["composing"], "preedit": e["preedit"], "preedit_cursor": e["preedit_cursor"],
            "caret_x": e["caret_x"], "ime": e["ime"], "ime_cursor": e["ime_cursor"],
            "new_foreign_windows": new, "appeared_this_step": [w for w in new if w["id"] not in before],
            "screenshot": self.shot(f"step-{len(self.report['steps']):02d}-{label}"),
        }
        rec["event_source"] = posted.get("source")
        self.report["steps"].append(rec)
        self.log(f"{label}: tis={src} composing={e['composing']} preedit={e['preedit']!r} caret_x={e['caret_x']} "
                 f"ime={e['ime']} ime_cursor={e['ime_cursor']} ime_windows={[(w['owner'], w['x'], w['y'], w['w'], w['h']) for w in new]}")
        return rec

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
        res = {"label": label, "scale": scale, "title_bar_pt": round(title, 2), "diff_boxes_px": sorted(cols)}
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

    # main ----------------------------------------------------------------
    def run(self):
        env = self.nat("env")
        self.report["env"] = env
        self.original_source = env["input_source"]["id"]
        self.original_front = env["frontmost"]
        self.log(f"env: {json.dumps(env, ensure_ascii=False)}")
        if not env["post_event_access"]:
            raise Unavailable("CGPreflightPostEventAccess=false")
        self.report["tis_enable"] = self.nat("tis-enable", *ENABLE, check=False)
        self.report["tis_list"] = [s for s in self.nat("tis-list")["sources"] if "Kotoeri" in s["id"] or s["selected"]]
        self.log(f"tis enable: {self.report['tis_enable']}")

        # Warm the input method before the fixture exists: the first selection of
        # Kotoeri in a login session starts its IMK server; a text input context
        # created before that keeps sending Latin keys (seen in run 47663313640).
        warm = {"select": self.nat("tis-select", ROMAJI_MODE, check=False)}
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
        commits0 = len([l for l in self.lines() if l.startswith("COMMIT")])

        for k in "nihongo":
            self.step(f"key-{k}", [k])
        self.report["caret_composing"] = self.painted_caret("composing")
        self.step("space-convert", ["space"])
        self.step("space-candidates", ["space"])
        self.report["candidate_fullscreen"] = self.shot("candidates-fullscreen", full=True)
        self.report["caret_converting"] = self.painted_caret("converting")
        last_composing = self.edits()[-1]
        self.step("return-commit", ["return"])
        self.wait(lambda: len([l for l in self.lines() if l.startswith("COMMIT")]) > commits0, 5)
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
        c["ime_area_is_field"] = bool(comp) and all(tuple(s["ime"][:4]) == FIELD for s in comp)
        c["anchor_right_of_committed_text"] = bool(comp) and all(s["caret_x"] >= focus["caret_x"] - 0.5 for s in comp)

        # Painted caret (screen pixels) vs trace caret during composition.
        for key in ("caret_before", "caret_composing", "caret_converting", "caret_after"):
            r = self.report.get(key) or {}
            if "painted_caret_x_pt" not in r:
                self.report["limits"].append(f"{key}: no blink difference captured in the field band")
        pc = self.report.get("caret_composing") or {}
        if "painted_caret_x_pt" in pc:
            ref = typing[-1]
            c["painted_caret_matches_trace_caret_x_composing(<=2pt)"] = abs(pc["painted_caret_x_pt"] - ref["caret_x"]) <= 2.0
            c["painted_caret_matches_ime_anchor_composing(<=2pt)"] = abs(pc["painted_caret_x_pt"] - (ref["ime"][0] + ref["ime_cursor"])) <= 2.0
        pa = self.report.get("caret_after") or {}
        final_edit = self.edits()[-1]
        if "painted_caret_x_pt" in pa:
            c["painted_caret_matches_trace_after_commit(<=2pt)"] = abs(pa["painted_caret_x_pt"] - final_edit["caret_x"]) <= 2.0

        # IME-owned windows: the OS placement of prediction / candidate panels.
        gx, gy = self.content
        fx, fy, fw, fh = FIELD
        ime_wins = {}
        for s in steps[:-1]:
            for w in s["new_foreign_windows"]:
                ime_wins.setdefault(w["id"], dict(w, first_seen=s["label"], anchor_x_global=gx + s["ime"][0] + s["ime_cursor"],
                                                   comp_start_x_global=gx + focus["caret_x"]))
        cands = list(ime_wins.values())
        for w in cands:
            w["dx_from_composition_start"] = round(w["x"] - w["comp_start_x_global"], 1)
            w["dx_from_ime_anchor"] = round(w["x"] - w["anchor_x_global"], 1)
            w["top_minus_field_bottom"] = round(w["y"] - (gy + fy + fh), 1)
        self.report["ime_windows"] = cands
        if cands:
            near = [w for w in cands if -60 <= w["dx_from_composition_start"] and w["x"] <= gx + fx + fw
                    and -fh - 10 <= w["top_minus_field_bottom"] <= 60]
            c["os_candidate_window_placed_at_field_text"] = bool(near)
            self.report["ime_windows_near_field"] = [w["id"] for w in near]
        else:
            c["os_candidate_window_observed"] = False

        commits = [bytes.fromhex(l.split("=", 1)[1]).decode() for l in self.lines() if l.startswith("COMMIT")][commits0:]
        comps = [l for l in self.lines() if l.startswith("COMPOSITION")]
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
    a = ap.parse_args()
    run = Run(a)
    code = 1
    try:
        run.run()
        checks = run.report["checks"]
        code = 0 if checks and all(checks.values()) else 1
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
