"""#170 platform acceptance harness (verification only; never merged).

Flips the real OS light/dark setting on a disposable hosted runner while ONE
process keeps running, and records what that process observed. Restores the
runner's original setting afterwards and re-reads it.

The process under test prints lines on stdout; the harness takes the latest
`scheme=`/`initial=`/`event=`/`poll=` value (light|dark) as what it observed.
  --app probe   the SDL3 prerequisite probe (verify/appearance/theme_probe)
  --app CMD...  a Dagda example (feature acceptance)

No DAGDA_APPEARANCE_* / DAGDA_REDUCED_MOTION variables and no --control-stdin
are passed: a value that changes here came from the OS.

Font: records the OS UI font reference (Core Text / SPI_GETNONCLIENTMETRICS)
and reads the family, subfamily and PostScript name from that file's own name
table with fontTools. With --dagda-font-line, it also compares the font the
running Dagda process reports it loaded (path, family, style) against both.

Exit: 0 pass, 1 a check failed, 2 prerequisite unavailable.
"""
import argparse
import json
import os
import platform
import queue
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SYSTEM = platform.system()
OBS = re.compile(r"\b(?:scheme|initial|event|poll)=(light|dark)\b")
FORBIDDEN_ENV = ("DAGDA_APPEARANCE_SCHEME", "DAGDA_APPEARANCE_ACCENT", "DAGDA_APPEARANCE_TEXT_SCALE",
                 "DAGDA_APPEARANCE_CONTRAST", "DAGDA_REDUCED_MOTION")


def log(*a):
    print(*a, flush=True)


class Helper:
    def __init__(self, path):
        self.path = path

    def run(self, *args, check=True):
        if SYSTEM == "Darwin":
            cmd = [self.path, *args]
        else:
            cmd = ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", self.path, *args]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        out = r.stdout.strip().splitlines()
        if check and r.returncode != 0:
            raise RuntimeError(f"{args}: rc={r.returncode} {r.stdout} {r.stderr}")
        try:
            return json.loads(out[-1]) if out else {}
        except json.JSONDecodeError:
            return {"raw": r.stdout.strip(), "stderr": r.stderr.strip(), "rc": r.returncode}

    def get(self):
        return self.run("get")

    def set(self, scheme, route):
        if SYSTEM == "Darwin":
            return self.run(route, scheme, check=False)
        return self.run("set", scheme, check=False)

    def restore(self, original):
        if SYSTEM == "Darwin":
            want = "dark" if original.get("AppleInterfaceStyle") == "Dark" else "light"
            r = self.run("set-osascript", want, check=False)
            if not r.get("ok"):
                r = self.run("set-defaults", want, check=False)
            return r
        return self.run("restore", json.dumps({k: original.get(k) for k in ("AppsUseLightTheme", "SystemUsesLightTheme")}))

    def shot(self, path):
        if SYSTEM == "Darwin":
            subprocess.run(["screencapture", "-x", str(path)], timeout=30)
        else:
            self.run("shot", str(path), check=False)
        return Path(path).exists()


def window_fit(h, pid, shot, out_png):
    """Crop the app's content area from a full-screen shot and measure how far
    the lowest and rightmost non-background pixels are from the content edges
    (screen pixels). Labels that overflow reach the bottom edge (margin ~0)."""
    try:
        from PIL import Image
    except ImportError:
        return {"error": "Pillow not installed"}
    win = h.run("window", str(pid), check=False)
    if "x" not in win:
        return {"error": f"window not found: {win}"}
    im = Image.open(shot).convert("RGB")
    sc = float(win.get("scale", 1))
    top = win["y"] + win.get("title_bar", 0)
    box = [int(win["x"] * sc), int(top * sc), int((win["x"] + win["w"]) * sc), int((win["y"] + win["h"]) * sc)]
    box[2], box[3] = min(box[2], im.width), min(box[3], im.height)
    crop = im.crop(box)
    crop.save(out_png)
    W, H = crop.size
    # macOS windows have ~10 pt rounded bottom corners where the desktop shows
    # through: sample the background at the bottom centre and skip a 16 px
    # band at each corner when scanning.
    bg = crop.getpixel((W // 2, H - 5))
    far = lambda p: max(abs(p[i] - bg[i]) for i in range(3)) > 24
    px = crop.load()
    k = 16
    last_row = max((y for y in range(H - 2) if any(far(px[x, y]) for x in range(k, W - k, 2))), default=-1)
    last_col = max((x for x in range(W - 2) if any(far(px[x, y]) for y in range(k, H - k, 2))), default=-1)
    return {"window": win, "crop_px": [W, H], "background": bg,
            "bottom_margin_px": H - 1 - last_row, "right_margin_px": W - 1 - last_col}


def name_table(path):
    try:
        from fontTools.ttLib import TTFont, TTCollection
    except ImportError:
        return {"error": "fontTools not installed"}
    if not path or not Path(path).exists():
        return {"error": f"missing file {path!r}"}
    p = str(path)
    fonts = TTCollection(p).fonts if p.lower().endswith((".ttc", ".otc")) else [TTFont(p, lazy=True)]
    out = []
    for f in fonts:
        n = f["name"]
        g = lambda i: (n.getDebugName(i) or "")
        out.append({"family": g(1), "subfamily": g(2), "full": g(4), "postscript": g(6),
                    "typographic_family": g(16), "typographic_subfamily": g(17)})
    return {"file": p, "faces": out}


class App:
    def __init__(self, cmd, env, out):
        self.lines, self.q = [], queue.Queue()
        self.log = open(out / "app-stdout.txt", "w", encoding="utf-8")
        self.proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env,
                                     text=True, encoding="utf-8", errors="replace", bufsize=1)
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self):
        for line in self.proc.stdout:
            line = line.rstrip("\n")
            self.lines.append((time.monotonic(), line))
            self.log.write(line + "\n")
            self.log.flush()

    def observed(self):
        for _, l in reversed(self.lines):
            m = OBS.search(l)
            if m:
                return m.group(1), l
        return None, None

    def wait(self, pred, timeout):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            v = pred()
            if v:
                return v
            if self.proc.poll() is not None:
                return None
            time.sleep(0.1)
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--helper", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--label", default="")
    ap.add_argument("--wait", type=float, default=10.0, help="seconds to wait for each observed change")
    ap.add_argument("--probe-exe", default="", help="built theme_probe executable (for --app probe)")
    ap.add_argument("--check-fit", action="store_true", help="measure the app window in each screenshot")
    ap.add_argument("--dagda-font-line", default="", help="regex prefix of the Dagda line reporting the loaded font")
    ap.add_argument("app", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    h = Helper(a.helper)
    report = {"label": a.label, "platform": platform.platform(), "system": SYSTEM, "checks": {}, "steps": []}
    c = report["checks"]
    code = 1
    original = None
    app = None
    stop = out / "stop"
    try:
        env = {k: v for k, v in os.environ.items() if k not in FORBIDDEN_ENV}
        report["overrides_cleared"] = [k for k in FORBIDDEN_ENV if k in os.environ]
        original = h.get()
        report["original"] = original
        log("original", original)
        ref = h.run("font", check=False)
        ref["name_table"] = name_table(ref.get("file"))
        report["os_font_reference"] = ref
        log("os font", json.dumps(ref, ensure_ascii=False))

        cmd = a.app[1:] if a.app and a.app[0] == "--" else a.app
        if cmd == ["probe"]:
            exe = a.probe_exe or str(HERE / ("theme_probe.exe" if SYSTEM == "Windows" else "theme_probe"))
            cmd = [str(exe), str(stop), "180"]
        report["command"] = cmd
        app = App(cmd, env, out)
        first = app.wait(lambda: app.observed()[0], 20)
        report["initial_observed"] = app.observed()[1]
        if not first:
            report["unavailable"] = "the process reported no scheme within 20 s"
            code = 2
            return
        time.sleep(1.5)
        h.shot(out / f"0-initial-{first}.png")
        fits = report.setdefault("fit", {})
        pid = app.proc.pid
        fits["0-initial"] = window_fit(h, pid, out / f"0-initial-{first}.png", out / f"0-initial-{first}-window.png")
        target = "light" if first == "dark" else "dark"
        routes = ["set-osascript", "set-defaults"] if SYSTEM == "Darwin" else ["registry"]
        used = None
        for scheme, n in ((target, 1), (first, 2)):
            step = {"n": n, "requested": scheme, "tries": []}
            report["steps"].append(step)
            seen = None
            for route in ([used] if used else routes):
                t0 = time.monotonic()
                r = h.set(scheme, route)
                os_state = h.get()
                seen = app.wait(lambda: app.observed()[0] == scheme and app.observed()[1], a.wait)
                step["tries"].append({"route": route, "set": r, "os_after": os_state,
                                      "observed_line": seen or app.observed()[1],
                                      "latency_s": round(time.monotonic() - t0, 2) if seen else None})
                if seen:
                    used = route
                    break
            step["observed"] = bool(seen)
            time.sleep(1.5)
            h.shot(out / f"{n}-after-{scheme}.png")
            fits[f"{n}-after-{scheme}"] = window_fit(h, pid, out / f"{n}-after-{scheme}.png", out / f"{n}-after-{scheme}-window.png")
        report["route"] = used
        if a.check_fit:
            ok = [f for f in fits.values() if "bottom_margin_px" in f]
            c["window_measured_every_state"] = len(ok) == len(fits) == 3
            c["content_clear_of_window_bottom"] = bool(ok) and all(f["bottom_margin_px"] >= 6 for f in ok)
            c["content_clear_of_window_right"] = bool(ok) and all(f["right_margin_px"] >= 6 for f in ok)
        c["same_process_alive"] = app.proc.poll() is None
        c["observed_switch_to_" + target] = report["steps"][0]["observed"]
        c["observed_switch_back_to_" + first] = report["steps"][1]["observed"]
        pid_lines = [l for _, l in app.lines if re.search(r"\bpid=\d+", l)]
        report["pid_lines"] = pid_lines[:3]

        # The OS scheme read by a separate helper must equal what the app reported first.
        c["initial_scheme_equals_os"] = first == original.get("scheme")
        rm = re.search(r"\breduced_motion=(\d)", report["initial_observed"] or "")
        if rm:
            report["reduced_motion_app_vs_os"] = {"app": rm.group(1) == "1", "os": original.get("reduced_motion")}
            c["reduced_motion_equals_os"] = (rm.group(1) == "1") == bool(original.get("reduced_motion"))
        c["changes_reported_by_on_appearance"] = (not a.dagda_font_line) or sum(
            1 for _, l in app.lines if "event=changed" in l) >= 2
        if a.dagda_font_line:
            fl = next((l for _, l in app.lines if re.match(a.dagda_font_line, l)), None)
            report["dagda_font_line"] = fl
            kv = {}
            for k, v in re.findall(r'(\w+)=("(?:[^"\\]|\\.)*"|\S+)', fl or ""):
                kv[k] = json.loads(v) if v.startswith('"') else v
            report["dagda_font"] = kv
            loaded = kv.get("path", "")
            idx = int(kv.get("face_index", 0) or 0)
            nt = name_table(loaded)
            report["dagda_font_file_name_table"] = nt
            face = (nt.get("faces") or [None])[idx] if idx < len(nt.get("faces") or []) else None
            # 1. Dagda's report describes the file it opened (read independently with fontTools).
            c["reported_face_matches_opened_file"] = bool(face) and kv.get("postscript") == face["postscript"] \
                and kv.get("family") in {face["family"], face["typographic_family"]} \
                and kv.get("style") in {face["subfamily"], face["typographic_subfamily"]}
            # 2. That face is the OS UI font: PostScript name and family against the OS reference
            #    (Core Text / SPI_GETNONCLIENTMETRICS) and the OS reference file's own names.
            ref_faces = ref.get("name_table", {}).get("faces", [])
            os_ps = {ref.get("postscript", "")} | {f["postscript"] for f in ref_faces}
            os_fam = {ref.get("family", "")} | {f["family"] for f in ref_faces} | {f["typographic_family"] for f in ref_faces}
            os_ps.discard(""); os_fam.discard("")
            report["os_identity"] = {"postscript": sorted(os_ps), "family": sorted(os_fam)}
            c["loaded_postscript_is_os_ui_font"] = kv.get("postscript") in os_ps
            c["loaded_family_is_os_ui_font"] = kv.get("family") in os_fam
            c["loaded_style_is_regular"] = kv.get("style", "").lower() in {"regular", ref.get("style", "").lower()}
            report["loaded_file_is_os_reference_file"] = bool(ref.get("file")) and bool(loaded) and \
                Path(loaded).resolve() == Path(ref["file"]).resolve()
        code = 0 if all(c.values()) else 1
    except Exception as e:  # noqa: BLE001
        report["error"] = repr(e)
        code = 1
    finally:
        if app is not None:
            stop.write_text("stop")
            try:
                app.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                app.proc.kill()
        if original is not None:
            report["restore"] = h.restore(original)
            after = h.get()
            report["restored_state"] = after
            keys = ("AppleInterfaceStyle",) if SYSTEM == "Darwin" else ("AppsUseLightTheme", "SystemUsesLightTheme")
            c["os_setting_restored"] = all(after.get(k) == original.get(k) for k in keys)
            if code == 0 and not c["os_setting_restored"]:
                code = 1
        report["exit"] = code
        (out / "receipts.json").write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        log(json.dumps(report, ensure_ascii=False, indent=2))
    sys.exit(code)


if __name__ == "__main__":
    main()
