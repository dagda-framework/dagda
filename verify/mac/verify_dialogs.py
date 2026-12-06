#!/usr/bin/env python3
"""Independent macOS verification for #155 / PR #191: real Cocoa file panels.

Verification-only. Runs a prebuilt (debug) examples/file-shortcuts on the Cocoa
video driver and drives only real native input (CGEvent at the HID tap, via
macnative); the external Accessibility client reads the panels as receipts.

  1. Cmd+O opens the native Open panel ("Open Document"); Cmd+Shift+G, type the
     full path of a file whose folder and name contain spaces, Return, Return.
     If Return does not accept, the route falls back to a targeted external
     AXPress of the panel's "Open" button, and the report says so.
  2. Cmd+Shift+S opens the native Save panel; Escape cancels it.
  3. Exactly two DIALOG lines result: open ok with that exact path, then save
     cancelled with no path; nothing more arrives in a bounded settle window.
  4. lldb, attached externally, records the thread of every on_file_dialog
     call: each must be the main (host) thread, com.apple.main-thread.
The previously frontmost app is reactivated on exit. All waits are bounded.
Exit: 0 pass, 1 a check failed, 2 native input unavailable.
"""
import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fixture_app  # noqa: E402

LLDB_HOOK = '''
import json, os
def hit(frame, bp_loc, extra_args, internal_dict):
    t = frame.GetThread()
    rec = {"thread_index": t.GetIndexID(), "thread_id": t.GetThreadID(), "queue": t.GetQueueName(),
           "name": t.GetName(), "function": frame.GetFunctionName()}
    with open(os.environ["LLDB_HIT_LOG"], "a") as f:
        f.write(json.dumps(rec) + "\\n")
    return False
'''


class Unavailable(Exception):
    pass


class Run:
    def __init__(self, a):
        self.a = a
        self.out = Path(a.out).resolve()
        self.out.mkdir(parents=True, exist_ok=True)
        self.report = {"binary": a.binary, "pr191_sha": a.sha, "events": [], "checks": {}, "limits": []}
        self.logs = []

    def log(self, msg):
        line = f"[{time.strftime('%H:%M:%S')}] {msg}"
        print(line, flush=True)
        self.logs.append(line)

    def nat(self, *args, timeout=20, check=True):
        r = subprocess.run([self.a.helper, *map(str, args)], capture_output=True, text=True, timeout=timeout)
        try:
            data = json.loads(r.stdout.strip().splitlines()[-1])
        except (ValueError, IndexError):
            data = {"raw": r.stdout, "stderr": r.stderr}
        if check and r.returncode != 0:
            raise Unavailable(f"macnative {args[0]} rc={r.returncode}: {data}")
        return data

    def lines(self):
        return self.stdout_path.read_text(encoding="utf-8", errors="replace").splitlines() if self.stdout_path.exists() else []

    def dialogs(self):
        return [l for l in self.lines() if l.startswith("DIALOG ")]

    def wait(self, pred, timeout):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            got = pred()
            if got:
                return got
            if self.proc.poll() is not None:
                raise RuntimeError(f"fixture exited rc={self.proc.returncode}: {self.lines()[-10:]}")
            time.sleep(0.1)
        return None

    def panel(self, title_hint):
        """AX receipt of the fixture's windows/sheets; returns (dump, found)."""
        dump = self.nat("ax", self.proc.pid, 8, check=False)
        text = json.dumps(dump, ensure_ascii=False)
        others = [w for w in self.nat("windows")["windows"] if w["pid"] != self.proc.pid and "Open" in w["owner"] + w["name"]]
        return dump, (title_hint in text) or ("AXSheet" in text and "AXButton" in text), others

    def wait_panel(self, label, title_hint, timeout=10):
        deadline = time.monotonic() + timeout
        dump, found, others = None, False, []
        while time.monotonic() < deadline and not found:
            dump, found, others = self.panel(title_hint)
            if not found:
                time.sleep(0.3)
        p = self.out / f"ax-{label}.json"
        p.write_text(json.dumps(dump, ensure_ascii=False, indent=1), encoding="utf-8")
        shot = self.out / f"{label}.png"
        subprocess.run(["screencapture", "-x", str(shot)], timeout=15)
        self.report["events"].append({"panel": label, "found": found, "ax_dump": str(p), "screenshot": str(shot),
                                      "panel_service_windows": others})
        self.log(f"panel {label}: found={found} (AX dump {p.name}); out-of-process panel windows={others}")
        return found

    def status_label(self):
        """Public UI receipt: screenshot of the fixture window, whose status label
        reads e.g. "open=1 save_as=1 | save:cancelled" after the callbacks."""
        p = self.out / f"status-{len(self.report['events']):02d}.png"
        wins = [w for w in self.nat("windows", self.proc.pid)["windows"] if w["layer"] == 0 and w["w"] > 100]
        if wins:
            subprocess.run(["screencapture", "-x", "-o", "-l", str(wins[0]["id"]), str(p)], timeout=15)
        return str(p) if p.exists() else None

    def keys(self, label, *keys):
        r = self.nat("keys", "--pid", self.proc.pid, *keys)
        self.report["events"].append({"keys": label, "posted": r})
        self.log(f"keys {label}: {r.get('posted')} via {r.get('tap')}")

    def attach_lldb(self):
        hook = self.out / "lldb_hits.py"
        hook.write_text(LLDB_HOOK)
        self.hits = self.out / "lldb-hits.jsonl"
        self.hits.unlink(missing_ok=True)
        cmds = self.out / "lldb-cmds.txt"
        cmds.write_text("\n".join([
            "process handle SIGTERM -s false -p true -n false",
            f"command script import {hook}",
            "breakpoint set -r on_file_dialog",
            "breakpoint command add -F lldb_hits.hit 1",
            "breakpoint list",
            "process continue",
        ]) + "\n")
        self.lldb_log = open(self.out / "lldb.log", "wb")
        env = dict(os.environ, LLDB_HIT_LOG=str(self.hits))
        self.lldb = subprocess.Popen(["lldb", "--batch", "-p", str(self.proc.pid), "-s", str(cmds)],
                                     stdout=self.lldb_log, stderr=subprocess.STDOUT, env=env)
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            t = (self.out / "lldb.log").read_text(errors="replace")
            if "resolved = 1" in t and "(lldb) process continue" in t and self.lldb.poll() is None:
                self.log("lldb attached; breakpoint on on_file_dialog set")
                return True
            if self.lldb.poll() is not None:
                break
            time.sleep(0.3)
        self.report["limits"].append("lldb could not attach; host-thread delivery not observed by debugger")
        self.log("lldb attach failed: " + (self.out / "lldb.log").read_text(errors="replace")[-600:])
        if self.lldb.poll() is None:
            self.lldb.kill()
        self.lldb = None
        return False

    def run(self):
        env = self.nat("env")
        self.report["env"] = env
        self.original_front = env["frontmost"]
        folder = self.out / "Dagda dialog check"
        folder.mkdir(exist_ok=True)
        target = folder / "two words.txt"
        target.write_text("verification file\n")
        target = Path(os.path.realpath(target))
        self.report["target_path"] = str(target)

        self.stdout_path = self.out / "fixture-stdout.txt"
        self.stdout_path.unlink(missing_ok=True)
        self.stdout_path.touch()
        app, exe, sign = fixture_app.make_app(self.a.binary, "file-shortcuts", "dev.dagda.verify.file-shortcuts", self.out)
        pid, cmd = fixture_app.launch(app, exe, {"SDL_VIDEODRIVER": "cocoa"}, self.stdout_path)
        self.proc = fixture_app.Proc(pid)
        self.report["launch"] = {"app": str(app), "bundle_id": "dev.dagda.verify.file-shortcuts", "codesign": sign, "open": cmd, "pid": pid}
        if not self.wait(lambda: any(l.startswith("READY") for l in self.lines()), 30):
            raise RuntimeError("fixture never printed READY")
        self.log(f"fixture pid={self.proc.pid} launched via LaunchServices as {app.name}, SDL_VIDEODRIVER=cocoa")
        self.lldb = None
        if self.a.lldb:
            self.attach_lldb()
        self.report["status_label_before"] = self.status_label()
        act = self.nat("activate", self.proc.pid, timeout=30)
        self.report["activation"] = act
        self.log(f"activate: {act}")
        if act["front"]["pid"] != self.proc.pid:
            raise Unavailable(f"fixture could not be made frontmost: {act}")
        time.sleep(0.5)

        # Open: select a space-containing path natively.
        self.keys("Cmd+O", "cmd+o")
        if not self.wait_panel("open-panel", "Open Document"):
            raise Unavailable("native Open panel not observed via AX after Cmd+O")
        self.keys("Cmd+Shift+G", "cmd+shift+g", "sleep:900")
        self.keys("type path", f"text:{target}", "sleep:500")
        self.wait_panel("open-goto", "Open Document", timeout=3)
        self.keys("Return (go)", "return", "sleep:1500")
        self.wait_panel("open-selected", "Open Document", timeout=3)
        self.keys("Return (open)", "return")
        route = "keyboard Return"
        if not self.wait(lambda: any(l.startswith("DIALOG open") for l in self.dialogs()), 6):
            pressed = self.nat("ax-press", self.proc.pid, "Open", check=False)
            route = f"targeted external AXPress 'Open' ({pressed})"
            self.log(f"Return did not accept; {route}")
            self.wait(lambda: any(l.startswith("DIALOG open") for l in self.dialogs()), 6)
        self.report["open_accept_route"] = route

        # Save As: cancel natively.
        time.sleep(0.8)
        self.keys("Cmd+Shift+S", "cmd+shift+s")
        if not self.wait_panel("save-panel", "Save Document As"):
            raise Unavailable("native Save panel not observed via AX after Cmd+Shift+S")
        self.keys("Escape", "escape")
        self.wait(lambda: any(l.startswith("DIALOG save") for l in self.dialogs()), 8)
        time.sleep(3.0)  # bounded settle: no duplicate or late callback may arrive

        self.report["status_label_after"] = self.status_label()
        d = self.dialogs()
        self.report["dialog_lines"] = d
        self.report["fixture_stdout"] = self.lines()
        c = self.report["checks"]
        c["exactly_two_dialog_callbacks"] = len(d) == 2
        c["open_ok_exact_space_path"] = bool(d) and d[0] == f"DIALOG open status=ok paths={target}"
        c["open_once"] = sum(l.startswith("DIALOG open") for l in d) == 1
        c["save_cancelled_no_path"] = len(d) > 1 and d[1] == "DIALOG save status=cancelled paths="
        c["save_once"] = sum(l.startswith("DIALOG save") for l in d) == 1
        acts = [l for l in self.lines() if l.startswith("ACTION ")]
        c["actions_local_open_then_save_as"] = acts == ["ACTION open id=41 origin=local", "ACTION save_as id=43 origin=local"]
        if self.lldb is not None:
            hits = [json.loads(l) for l in self.hits.read_text().splitlines()] if self.hits.exists() else []
            self.report["lldb_hits"] = hits
            c["lldb_two_callback_hits"] = len(hits) == 2
            c["callbacks_on_main_thread"] = bool(hits) and all(h["queue"] == "com.apple.main-thread" and h["thread_index"] == 1 for h in hits)

    def restore(self):
        for p in (getattr(self, "proc", None), getattr(self, "lldb", None)):
            if p and p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    p.kill()
        of = getattr(self, "original_front", None)
        if of and of.get("pid", -1) > 0:
            r = self.nat("activate", of["pid"], check=False)
            self.report["restore"] = {"front_restored": r.get("front", {}).get("pid") == of["pid"], "activate": r}


def main():
    ap = argparse.ArgumentParser()
    for k in ("binary", "helper", "sha", "out"):
        ap.add_argument(f"--{k}", required=True)
    ap.add_argument("--lldb", action="store_true", help="also record callback threads with lldb (optional)")
    a = ap.parse_args()
    run = Run(a)
    code = 1
    try:
        run.run()
        code = 0 if run.report["checks"] and all(run.report["checks"].values()) else 1
    except Unavailable as e:
        run.report["unavailable"] = str(e)
        code = 2
    except Exception as e:  # noqa: BLE001
        run.report["error"] = repr(e)
    finally:
        run.restore()
        run.report["exit"] = code
        (run.out / "dialog-receipts.json").write_text(json.dumps(run.report, ensure_ascii=False, indent=2), encoding="utf-8")
        (run.out / "dialog-receipts.log").write_text("\n".join(run.logs) + "\n", encoding="utf-8")
        for k, v in run.report["checks"].items():
            print(f"{'PASS' if v else 'FAIL'} {k}")
        for lim in run.report["limits"]:
            print(f"LIMIT {lim}")
        print(f"verify_dialogs exit={code}")
    return code


if __name__ == "__main__":
    sys.exit(main())
