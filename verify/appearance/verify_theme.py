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
        report["route"] = used
        c["same_process_alive"] = app.proc.poll() is None
        c["observed_switch_to_" + target] = report["steps"][0]["observed"]
        c["observed_switch_back_to_" + first] = report["steps"][1]["observed"]
        pid_lines = [l for _, l in app.lines if re.search(r"\bpid=\d+", l)]
        report["pid_lines"] = pid_lines[:3]

        if a.dagda_font_line:
            fl = next((l for _, l in app.lines if re.match(a.dagda_font_line, l)), None)
            report["dagda_font_line"] = fl
            kv = dict(re.findall(r'(\w+)="([^"]*)"', fl or "")) | dict(re.findall(r'(\w+)=(\S+)', fl or ""))
            report["dagda_font"] = kv
            loaded = kv.get("font_path") or kv.get("path", "")
            report["dagda_font_name_table"] = name_table(loaded)
            fam_os = ref.get("family", "")
            faces = report["dagda_font_name_table"].get("faces", [])
            fams_file = {f["family"] for f in faces} | {f["typographic_family"] for f in faces}
            ps_file = {f["postscript"] for f in faces}
            c["loaded_file_is_os_ui_font_file"] = bool(ref.get("file")) and Path(loaded).resolve() == Path(ref["file"]).resolve()
            c["loaded_family_reported_matches_os"] = kv.get("family", "").strip() in {fam_os, *fams_file} and bool(kv.get("family"))
            # macOS names its UI font ".AppleSystemUIFont" to apps; the file's own names are compared too.
            c["loaded_file_names_match_os_reference"] = bool(faces) and (
                fam_os in fams_file or ref.get("postscript", "") in ps_file
                or {f["postscript"] for f in ref.get("name_table", {}).get("faces", [])} & ps_file != set())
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
