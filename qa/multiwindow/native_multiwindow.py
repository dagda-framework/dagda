#!/usr/bin/env python3
"""Native multiwindow QA for #180 / PR #225 on Cocoa and Windows.

Verification-only (branch test/v070-native-multiwindow, never merged).

The fixture is examples/multiwindow with its default last-window policy, on
the platform's real video driver (no dummy driver, no --control-stdin). Every
person-side input is an OS input: macOS CGEvent at the HID event tap (via
macnative), Windows SendInput (mouse_event/keybd_event). OS focus is read
from the OS, never from Dagda: macOS frontmost pid + the app's
AXFocusedWindow; Windows GetForegroundWindow + GetGUIThreadInfo focus/active.
The driver socket is used only to edit document B and to read state.

Stages (each recorded in result.json; the first failure names its stage):
  launch           both windows on screen, driver lists two windows
  arrange          both windows open at the same place, B on top: drag B by
                   its title bar (OS mouse drag) below A so neither covers
                   the other, as a person would
  focus-a          OS click on A's body; OS says A is the focused window
  type-a           OS keys End, q into A -> A body "Doc A initialq"
  driver-edit-b    driver commit on window B while A has OS focus
  a-keeps-focus    OS focus still A, driver active window still A, B changed,
                   A unchanged; next OS key x lands at A's caret
  save-undo-a      OS primary+S, primary+Z apply to A only
  focus-b          OS click on B; OS focus B; y, primary+S, primary+Z on B only
  close-a          native close of A (macOS: HID click on its close button;
                   Windows: Alt+F4 with A foreground); B alive and usable
  close-last-b     native close of B. Windows: process exits 0 and removes the
                   socket. macOS: process keeps running with zero windows and
                   still serves the driver socket
  explicit-quit    macOS only: Cmd+Q via HID (fallback: the quit Apple Event);
                   process exits and removes the socket
"""
import argparse
import json
import os
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import traceback

HERE = pathlib.Path(__file__).resolve().parent
CONTENT_W, CONTENT_H = 480, 180  # examples/multiwindow logical window size
BODY_POINT = (400, 68)           # inside doc.body {20,48,440,40}, right half
TITLE_A, TITLE_B = "Document A", "Document B"


class StageFailure(Exception):
    pass


class Evidence:
    def __init__(self, out):
        self.out = pathlib.Path(out)
        self.out.mkdir(parents=True, exist_ok=True)
        self.result = {"platform": sys.platform, "stages": [], "failed_stage": None}
        self.stage = None

    def begin(self, name):
        self.stage = {"stage": name, "status": "running", "observations": []}
        self.result["stages"].append(self.stage)
        print(f"== {name}", flush=True)

    def note(self, **kw):
        self.stage["observations"].append(kw)
        print("   " + json.dumps(kw, ensure_ascii=False)[:600], flush=True)

    def passed(self):
        self.stage["status"] = "pass"

    def fail(self, msg):
        self.stage["status"] = "fail"
        self.stage["error"] = msg
        self.result["failed_stage"] = self.stage["stage"]

    def save(self):
        (self.out / "result.json").write_text(json.dumps(self.result, indent=2, ensure_ascii=False))


def expect(cond, msg):
    if not cond:
        raise StageFailure(msg)


def until(what, fn, timeout=8.0, interval=0.1):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            last = fn()
        except Exception as e:  # keep polling; report the last value
            last = f"{type(e).__name__}: {e}"
        if last and not isinstance(last, str):
            return last
        if last is True:
            return last
        time.sleep(interval)
    raise StageFailure(f"timed out waiting for {what}; last={last!r}")


class Driver:
    def __init__(self, client, sock):
        self.client, self.sock = str(client), str(sock)

    def run(self, *args, window=None, ok=True):
        argv = [self.client, self.sock] + (["--window", str(window)] if window is not None else []) + [str(a) for a in args]
        p = subprocess.run(argv, capture_output=True, text=True, encoding="utf-8", timeout=15)
        try:
            doc = json.loads(p.stdout.strip().splitlines()[-1])
        except Exception:
            doc = {"raw": p.stdout, "stderr": p.stderr, "rc": p.returncode}
        if ok and (p.returncode != 0 or not doc.get("ok", False)):
            raise StageFailure(f"dagda-client {' '.join(argv[2:])} failed rc={p.returncode}: {p.stdout} {p.stderr}")
        return doc

    def windows(self):
        return self.run("windows")

    def text(self, window, role):
        return self.run("inspect", role, window=window)["elements"][0]["text"]


# ---------------------------------------------------------------- macOS
class Mac:
    name = "macos"
    primary = "cmd"

    def __init__(self, binary, helper, ev, tmp):
        self.binary, self.helper, self.ev, self.tmp = pathlib.Path(binary), str(helper), ev, pathlib.Path(tmp)
        self.pid = None

    def h(self, *args, ok=True):
        p = subprocess.run([self.helper, *map(str, args)], capture_output=True, text=True, timeout=30)
        try:
            doc = json.loads(p.stdout.strip().splitlines()[-1])
        except Exception:
            doc = {"raw": p.stdout, "stderr": p.stderr}
        if ok and (p.returncode != 0 or "error" in doc):
            raise StageFailure(f"macnative {' '.join(map(str, args))} rc={p.returncode}: {doc}")
        return doc

    def env(self):
        return self.h("env")

    def launch(self, sock, log):
        app = self.tmp / "DagdaMultiwindowQA.app"
        shutil.rmtree(app, ignore_errors=True)
        (app / "Contents" / "MacOS").mkdir(parents=True)
        self.exe = app / "Contents" / "MacOS" / "DagdaMultiwindowQA"
        shutil.copy2(self.binary, self.exe)
        with open(app / "Contents" / "Info.plist", "wb") as f:
            plistlib.dump({"CFBundleExecutable": "DagdaMultiwindowQA", "CFBundleIdentifier": "dev.dagda.qa.multiwindow",
                           "CFBundleName": "DagdaMultiwindowQA", "CFBundlePackageType": "APPL", "CFBundleVersion": "1",
                           "CFBundleShortVersionString": "0.0.0", "LSMinimumSystemVersion": "13.0",
                           "NSHighResolutionCapable": True, "NSPrincipalClass": "NSApplication"}, f)
        sign = subprocess.run(["codesign", "--force", "--sign", "-", str(app)], capture_output=True, text=True, timeout=60)
        cmd = ["open", "-n", "-F", "--stdout", str(log), "--stderr", str(log), str(app), "--args", "--socket", str(sock)]
        subprocess.run(cmd, check=True, timeout=30)
        def pid():
            r = subprocess.run(["pgrep", "-n", "-f", str(self.exe)], capture_output=True, text=True)
            return int(r.stdout.strip()) if r.stdout.strip() else None
        self.pid = until("fixture pid", pid, timeout=20)
        return {"launch": cmd, "pid": self.pid, "codesign_rc": sign.returncode, "video_driver": "cocoa (LaunchServices .app)"}

    def alive(self):
        return subprocess.run(["kill", "-0", str(self.pid)], capture_output=True).returncode == 0

    def axwin(self):
        return self.h("axwin", self.pid)

    def window(self, title):
        for w in self.axwin()["windows"]:
            if w["title"] == title:
                return w
        return None

    def os_focus(self):
        a = self.axwin()
        return {"front_pid": a["front"]["pid"], "front_is_fixture": a["front"]["pid"] == self.pid,
                "focused_window": a["focused_window"], "main": [w["title"] for w in a["windows"] if w["main"]],
                "ax_windows": [w["title"] for w in a["windows"]]}

    def focused_title(self):
        f = self.os_focus()
        return f["focused_window"] if f["front_is_fixture"] else None

    def activate(self):
        return self.h("activate", self.pid)

    def rect(self, title):
        w = self.window(title)
        return w["frame"] if w else None

    def drag_title(self, title, dx, dy):
        x, y, wd, _ = self.rect(title)
        if self.os_focus()["front_pid"] != self.pid:
            self.ev.note(activate=self.activate())
        sx, sy = x + 120, y + 14  # title bar, clear of the traffic lights
        return self.h("drag", "--pid", self.pid, sx, sy, sx + dx, sy + dy)

    def click_body(self, title):
        w = self.window(title)
        expect(w is not None, f"no AX window {title!r}")
        x, y, wd, ht = w["frame"]
        bar = ht - CONTENT_H  # title bar height in points
        px, py = x + BODY_POINT[0] * (wd / CONTENT_W), y + bar + BODY_POINT[1]
        if self.os_focus()["front_pid"] != self.pid:
            self.ev.note(activate=self.activate())
        return self.h("click", "--pid", self.pid, px, py) | {"window_frame": w["frame"], "title_bar": bar}

    def keys(self, *specs):
        specs = [s.replace("primary", self.primary) for s in specs]
        return self.h("keys", "--pid", self.pid, *specs)

    def close(self, title):
        w = self.window(title)
        expect(w is not None and "close" in w, f"no close button on {title!r}: {w}")
        cx, cy, cw, chh = w["close"]
        if self.os_focus()["front_pid"] != self.pid:
            self.ev.note(activate=self.activate())
        r = self.h("click", "--pid", self.pid, cx + cw / 2, cy + chh / 2)
        route = "HID click on the window's close button"
        try:
            until(f"{title} gone from AX", lambda: self.window(title) is None, timeout=4)
        except StageFailure:
            r = self.h("ax-close", self.pid, title)
            route = "AXPress on the window's close button (HID click did not close it)"
        return {"route": route, "detail": r}

    def screenshot(self, name):
        path = self.ev.out / f"{name}.png"
        subprocess.run(["screencapture", "-x", str(path)], capture_output=True, timeout=20)
        return str(path.name)

    def exit_code(self):
        return None  # LaunchServices parent; see clean-exit evidence instead


# ---------------------------------------------------------------- Windows
class Win:
    name = "windows"
    primary = "ctrl"
    VK = {"end": 0x23, "home": 0x24, "ctrl": 0x11, "alt": 0x12, "shift": 0x10, "f4": 0x73}

    def __init__(self, binary, helper, ev, tmp):
        import ctypes
        from ctypes import wintypes as wt
        self.c, self.wt = ctypes, wt
        self.u32 = ctypes.WinDLL("user32", use_last_error=True)
        self.u32.GetForegroundWindow.restype = wt.HWND
        self.u32.GetWindowTextW.argtypes = [wt.HWND, wt.LPWSTR, ctypes.c_int]
        self.u32.GetWindowThreadProcessId.argtypes = [wt.HWND, ctypes.POINTER(wt.DWORD)]
        self.binary, self.ev, self.tmp = binary, ev, pathlib.Path(tmp)
        try:
            self.u32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))  # per-monitor v2: physical pixels
        except Exception:
            pass

        class GUITHREADINFO(ctypes.Structure):
            _fields_ = [("cbSize", wt.DWORD), ("flags", wt.DWORD), ("hwndActive", wt.HWND), ("hwndFocus", wt.HWND),
                        ("hwndCapture", wt.HWND), ("hwndMenuOwner", wt.HWND), ("hwndMoveSize", wt.HWND),
                        ("hwndCaret", wt.HWND), ("rcCaret", wt.RECT)]
        self.GUITHREADINFO = GUITHREADINFO

    def env(self):
        return {"dpi_system": self.u32.GetDpiForSystem() if hasattr(self.u32, "GetDpiForSystem") else None,
                "session_foreground": self.title(self.u32.GetForegroundWindow())}

    def launch(self, sock, log):
        self.logf = open(log, "w", encoding="utf-8")
        env = {k: v for k, v in os.environ.items() if k not in ("SDL_VIDEODRIVER",)}
        self.proc = subprocess.Popen([str(self.binary), "--socket", str(sock)], stdout=self.logf, stderr=subprocess.STDOUT, env=env)
        self.pid = self.proc.pid
        return {"pid": self.pid, "video_driver": "windows (SDL default)", "SDL_VIDEODRIVER": os.environ.get("SDL_VIDEODRIVER")}

    def alive(self):
        return self.proc.poll() is None

    def title(self, hwnd):
        if not hwnd:
            return None
        buf = self.c.create_unicode_buffer(256)
        self.u32.GetWindowTextW(hwnd, buf, 256)
        return buf.value

    def hwnds(self):
        c, wt = self.c, self.wt
        found = {}
        proc = c.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)

        def cb(hwnd, _):
            p = wt.DWORD()
            self.u32.GetWindowThreadProcessId(hwnd, c.byref(p))
            if p.value == self.pid and self.u32.IsWindowVisible(hwnd):
                found[self.title(hwnd)] = hwnd
            return True
        self.u32.EnumWindows(proc(cb), 0)
        return found

    def window(self, title):
        return self.hwnds().get(title)

    def os_focus(self):
        fg = self.u32.GetForegroundWindow()
        pid = self.wt.DWORD()
        tid = self.u32.GetWindowThreadProcessId(fg, self.c.byref(pid)) if fg else 0
        info = self.GUITHREADINFO()
        info.cbSize = self.c.sizeof(info)
        ok = bool(tid) and self.u32.GetGUIThreadInfo(tid, self.c.byref(info))
        return {"foreground": self.title(fg), "foreground_pid": pid.value, "front_is_fixture": pid.value == self.pid,
                "keyboard_focus": self.title(info.hwndFocus) if ok else None, "active": self.title(info.hwndActive) if ok else None,
                "windows": sorted(t for t in self.hwnds() if t)}

    def focused_title(self):
        f = self.os_focus()
        return f["keyboard_focus"] if f["front_is_fixture"] and f["keyboard_focus"] == f["foreground"] else None

    def rect(self, title):
        hwnd = self.window(title)
        if not hwnd:
            return None
        r = self.wt.RECT()
        self.u32.GetWindowRect(hwnd, self.c.byref(r))
        return [r.left, r.top, r.right - r.left, r.bottom - r.top]

    def drag_title(self, title, dx, dy):
        x, y, wd, _ = self.rect(title)
        sx, sy = x + 120, y + 14  # caption, clear of the icon and buttons
        self.u32.SetCursorPos(sx, sy)
        time.sleep(0.1)
        self.u32.mouse_event(0x0002, 0, 0, 0, 0)  # LEFTDOWN
        time.sleep(0.15)
        for i in range(1, 21):
            self.u32.SetCursorPos(int(sx + dx * i / 20), int(sy + dy * i / 20))
            time.sleep(0.025)
        time.sleep(0.15)
        self.u32.mouse_event(0x0004, 0, 0, 0, 0)  # LEFTUP
        return {"dragged": [sx, sy, sx + dx, sy + dy], "route": "SetCursorPos + mouse_event"}

    def click_body(self, title):
        c, wt = self.c, self.wt
        hwnd = self.window(title)
        expect(hwnd, f"no window {title!r}")
        rc = wt.RECT()
        self.u32.GetClientRect(hwnd, c.byref(rc))
        scale = (rc.right - rc.left) / CONTENT_W
        pt = wt.POINT(int(BODY_POINT[0] * scale), int(BODY_POINT[1] * scale))
        self.u32.ClientToScreen(hwnd, c.byref(pt))
        self.u32.SetCursorPos(pt.x, pt.y)
        time.sleep(0.08)
        self.u32.mouse_event(0x0002, 0, 0, 0, 0)  # LEFTDOWN
        time.sleep(0.06)
        self.u32.mouse_event(0x0004, 0, 0, 0, 0)  # LEFTUP
        return {"screen_point": [pt.x, pt.y], "client": [rc.right, rc.bottom], "scale": scale, "route": "SetCursorPos + mouse_event"}

    def _key(self, vk, up):
        self.u32.keybd_event(vk, 0, 2 if up else 0, 0)
        time.sleep(0.04)

    def keys(self, *specs):
        posted = []
        for spec in specs:
            parts = spec.replace("primary", self.primary).split("+")
            key = parts.pop()
            vk = self.VK.get(key, ord(key.upper()) if len(key) == 1 else None)
            expect(vk is not None, f"unknown key {spec}")
            fg = self.os_focus()
            expect(fg["front_is_fixture"], f"refusing to post {spec}: foreground is {fg}")
            for m in parts:
                self._key(self.VK[m], False)
            self._key(vk, False)
            self._key(vk, True)
            for m in reversed(parts):
                self._key(self.VK[m], True)
            posted.append(spec)
            time.sleep(0.08)
        return {"posted": posted, "route": "keybd_event"}

    def close(self, title):
        hwnd = self.window(title)
        expect(hwnd, f"no window {title!r}")
        f = self.os_focus()
        expect(f["foreground"] == title, f"Alt+F4 needs {title} in the foreground: {f}")
        return self.keys("alt+f4") | {"route": "Alt+F4 (keybd_event) with the window in the foreground"}

    def screenshot(self, name):
        path = self.ev.out / f"{name}.png"
        ps = ("Add-Type -AssemblyName System.Windows.Forms,System.Drawing;"
              "$b=[System.Windows.Forms.SystemInformation]::VirtualScreen;"
              "$i=New-Object System.Drawing.Bitmap $b.Width,$b.Height;"
              "$g=[System.Drawing.Graphics]::FromImage($i);$g.CopyFromScreen($b.Left,$b.Top,0,0,$i.Size);"
              f"$i.Save('{path}');")
        subprocess.run(["powershell", "-NoProfile", "-Command", ps], capture_output=True, timeout=30)
        return path.name

    def exit_code(self):
        return self.proc.poll()


# ---------------------------------------------------------------- scenario
def scenario(be, drv, ev, sock, log):
    def bodies():
        return drv.text(wa, "doc.body"), drv.text(wb, "doc.body")

    def want_bodies(want, what=None):
        seen = []
        def check():
            seen[:] = [bodies()]
            return seen[0] == want or None
        try:
            until(what or f"bodies {want}", check)
        except StageFailure as e:
            raise StageFailure(f"{e}; bodies were {seen[0] if seen else None}, want {want}")

    def focus_field(title):
        # A click on an inactive window activates it; the field takes the
        # caret from a click once the window is active (Cocoa first-mouse
        # rule, and SDL on Windows). Both clicks are OS input.
        first = be.click_body(title)
        until(f"OS focus on {title}", lambda: be.focused_title() == title or None)
        time.sleep(0.7)  # not a double click
        second = be.click_body(title)
        time.sleep(0.3)
        return {"activate_click": first, "field_click": second, "os_focus": be.os_focus()}

    def status(w):
        return drv.text(w, "doc.status")

    ev.begin("launch")
    ev.note(env=be.env())
    ev.note(**be.launch(sock, log))
    until("driver socket", lambda: os.path.exists(sock) or None, timeout=20)
    wins = until("two windows in the driver", lambda: (lambda d: d if len(d["windows"]) == 2 else None)(drv.windows()), timeout=20)
    ids = {w["title"]: w["id"] for w in wins["windows"]}
    wa, wb = ids[TITLE_A], ids[TITLE_B]
    until("both windows on screen (OS)", lambda: be.window(TITLE_A) and be.window(TITLE_B), timeout=15)
    ev.note(driver_windows=wins, os_focus=be.os_focus(), bodies=bodies())
    ev.passed()

    ev.begin("arrange")
    ra, rb = be.rect(TITLE_A), be.rect(TITLE_B)
    ev.note(rect_a=ra, rect_b=rb, overlap=overlaps(ra, rb), os_focus=be.os_focus(), screenshot=be.screenshot("launch"))
    if overlaps(ra, rb):
        dx, dy = 20 - rb[0], ra[1] + ra[3] + 15 - rb[1]
        ev.note(drag=be.drag_title(TITLE_B, dx, dy))
        until("B moved clear of A", lambda: not overlaps(be.rect(TITLE_A), be.rect(TITLE_B)) or None)
    ev.note(rect_a=be.rect(TITLE_A), rect_b=be.rect(TITLE_B), driver=drv.windows(), bodies=bodies(),
            screenshot=be.screenshot("arranged"))
    expect(len(drv.windows()["windows"]) == 2 and bodies() == ("Doc A initial", "Doc B initial"), "moving B changed state")
    ev.passed()

    ev.begin("focus-a")
    ev.note(focus=focus_field(TITLE_A))
    until("driver active window A", lambda: drv.windows()["active_window"] == wa or None)
    ev.note(os_focus=be.os_focus(), driver_active=drv.windows()["active_window"])
    ev.passed()

    ev.begin("type-a")
    ev.note(keys=be.keys("end", "q"))
    want_bodies(("Doc A initialq", "Doc B initial"), "A body 'Doc A initialq'")
    ev.note(bodies=bodies())
    ev.passed()

    ev.begin("driver-edit-b")
    rev_b = drv.run("edits", 1, window=wb)
    commit = drv.run("commit", 1, "set_body", 0, "text", "remote B", window=wb)
    ev.note(edits_b=rev_b, commit=commit)
    until("B body 'remote B'", lambda: bodies()[1] == "remote B" or None)
    ev.passed()

    ev.begin("a-keeps-focus")
    time.sleep(0.5)  # let any focus change the edit might cause land
    f = be.os_focus()
    active = drv.windows()["active_window"]
    ev.note(os_focus=f, driver_active=active, bodies=bodies())
    expect(be.focused_title() == TITLE_A, f"OS focus left A after the driver edit of B: {f}")
    expect(active == wa, f"driver active window moved to {active}")
    expect(bodies() == ("Doc A initialq", "remote B"), f"bodies {bodies()}")
    ev.note(keys=be.keys("x"))
    want_bodies(("Doc A initialqx", "remote B"), "x at A's caret")
    ev.note(screenshot=be.screenshot("after-driver-edit-b"), os_focus=be.os_focus())
    ev.passed()

    ev.begin("save-undo-a")
    ev.note(keys=be.keys("primary+s"))
    until("A saved=1", lambda: "saved=1" in status(wa) or None)
    expect("saved=0" in status(wb), f"Save reached B: {status(wb)}")
    ev.note(keys=be.keys("primary+z"))
    want_bodies(("Doc A initialq", "remote B"), "A undo")
    time.sleep(0.3)
    expect(bodies()[1] == "remote B" and "saved=0" in status(wb), f"B changed: {bodies()} {status(wb)}")
    expect(be.focused_title() == TITLE_A, f"OS focus left A: {be.os_focus()}")
    ev.note(status_a=status(wa), status_b=status(wb), bodies=bodies())
    ev.passed()

    ev.begin("focus-b")
    ev.note(focus=focus_field(TITLE_B))
    until("driver active window B", lambda: drv.windows()["active_window"] == wb or None)
    ev.note(keys=be.keys("end", "y"))
    want_bodies(("Doc A initialq", "remote By"), "y in B")
    ev.note(keys=be.keys("primary+s"))
    until("B saved=1", lambda: "saved=1" in status(wb) or None)
    expect("saved=1" in status(wa), f"A's save count changed: {status(wa)}")
    ev.note(keys=be.keys("primary+z"))
    want_bodies(("Doc A initialq", "remote B"), "B undo")
    ev.note(status_a=status(wa), status_b=status(wb), os_focus=be.os_focus())
    ev.passed()

    ev.begin("close-a")
    ev.note(focus=focus_field(TITLE_A))
    ev.note(close=be.close(TITLE_A))
    until("driver lists only B", lambda: [w["id"] for w in drv.windows()["windows"]] == [wb] or None)
    until("A gone from the OS", lambda: be.window(TITLE_A) is None or None)
    expect(be.alive(), "process exited after closing A")
    ev.note(driver=drv.windows(), os_focus=be.os_focus(), body_b=drv.text(wb, "doc.body"), log=read(log))
    expect(drv.text(wb, "doc.body") == "remote B", "B's document changed")
    # B is still usable by OS input.
    ev.note(focus=focus_field(TITLE_B))
    ev.note(keys=be.keys("end", "y"))
    until("B takes typing after A closed", lambda: drv.text(wb, "doc.body") == "remote By" or None)
    ev.passed()

    ev.begin("close-last-b")
    ev.note(close=be.close(TITLE_B))
    until("B gone from the OS", lambda: be.window(TITLE_B) is None or None, timeout=8)
    if be.name == "windows":
        code = until("process exit", lambda: be.proc.poll() is not None or None, timeout=10)
        ev.note(exit_code=be.exit_code(), socket_exists=os.path.exists(sock), log=read(log))
        expect(be.exit_code() == 0, f"exit code {be.exit_code()}")
        until("socket removed", lambda: (not os.path.exists(sock)) or None, timeout=5)
        ev.passed()
        return
    time.sleep(2.0)
    expect(be.alive(), "macOS default: process exited when its last window closed")
    d = drv.windows()
    no_active = drv.run("inspect", ok=False)
    ev.note(alive=True, socket_exists=os.path.exists(sock), driver=d, inspect_without_window=no_active,
            os=be.axwin(), log=read(log))
    expect(d["windows"] == [] and d["active_window"] is None, f"driver windows after last close: {d}")
    expect(be.axwin()["windows"] == [], "AX still lists windows")
    ev.passed()

    ev.begin("explicit-quit")
    f = be.os_focus()
    if not f["front_is_fixture"]:
        ev.note(activate=be.activate())
    route = None
    if be.os_focus()["front_is_fixture"]:
        ev.note(keys=be.keys("cmd+q"))
        route = "Cmd+Q via HID"
        try:
            until("exit after Cmd+Q", lambda: (not be.alive()) or None, timeout=8)
        except StageFailure:
            route = None
    if route is None:
        ev.note(quit=be.h("quit", be.pid))
        route = "quit Apple Event (NSRunningApplication.terminate)"
        until("exit after quit event", lambda: (not be.alive()) or None, timeout=10)
    until("socket removed", lambda: (not os.path.exists(sock)) or None, timeout=5)
    ev.note(route=route, socket_exists=os.path.exists(sock), log=read(log),
            crash_reports=sorted(p.name for p in pathlib.Path.home().glob("Library/Logs/DiagnosticReports/DagdaMultiwindowQA*")))
    ev.passed()


def overlaps(a, b):
    return a[0] < b[0] + b[2] and b[0] < a[0] + a[2] and a[1] < b[1] + b[3] and b[1] < a[1] + a[3]


def read(path):
    try:
        return pathlib.Path(path).read_text(encoding="utf-8", errors="replace").splitlines()[-30:]
    except OSError:
        return []


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", required=True)
    ap.add_argument("--client", required=True)
    ap.add_argument("--helper", help="macnative binary (macOS)")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    ev = Evidence(a.out)
    tmp = tempfile.mkdtemp(prefix="dmw-", dir=None if sys.platform == "win32" else "/tmp")
    sock = os.path.join(tmp, "app.sock")
    log = ev.out / "fixture.log"
    be = (Mac if sys.platform == "darwin" else Win)(a.binary, a.helper, ev, tmp)
    drv = Driver(a.client, sock)
    rc = 0
    try:
        scenario(be, drv, ev, sock, str(log))
    except Exception as e:
        rc = 1
        ev.fail(f"{type(e).__name__}: {e}")
        ev.note(traceback=traceback.format_exc().splitlines()[-6:])
        try:
            ev.note(os_focus=be.os_focus(), screenshot=be.screenshot("failure"), log=read(log))
            ev.note(driver_state={w["title"]: {r: drv.text(w["id"], r) for r in ("doc.body", "doc.status")}
                                  for w in drv.windows()["windows"]})
        except Exception as e2:
            ev.note(diagnostics_error=str(e2))
    finally:
        try:
            if be.pid and be.alive():
                if sys.platform == "darwin":
                    subprocess.run(["kill", "-TERM", str(be.pid)])
                else:
                    be.proc.terminate()
        except Exception:
            pass
        ev.result["summary"] = {s["stage"]: s["status"] for s in ev.result["stages"]}
        ev.save()
    print(json.dumps(ev.result["summary"]), "FAILED at " + str(ev.result["failed_stage"]) if rc else "PASS")
    return rc


if __name__ == "__main__":
    sys.exit(main())
