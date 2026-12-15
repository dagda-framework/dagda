#!/usr/bin/env python3
"""The native macOS menu bar (#352), end to end.

Runs examples/menu-bar (built with its host menus, -define:MENUS=true) and
examples/deck-menus (checks and submenus) in real Cocoa windows and checks
them three ways:

  driver   from a separate dagda-client: the drawn bar is gone (no
           menu.title in inspect), every menu item is still listed, and an
           invoke reaches handle once with origin=driver; a disabled item is
           refused. The same requests as on every other platform.
  appkit   the main menu as AppKit holds it, read back by the app itself
           (DAGDA_NATIVE_MENU_TRACE=1): the app's menus between the
           application menu and Window, labels, enabled state, key
           equivalents, the standard Edit commands merged with the app's
           Edit menu, and Help last as NSApp.helpMenu.
  ax       from a separate process through the AXUIElement API (needs the
           process tree trusted for accessibility): the system menu bar
           lists the same items; AXPress on an item runs it once with
           origin=local (the same handle as a click on the drawn row); a
           disabled item does nothing; Edit > Select All does what
           Command-A does in the focused field; choosing a layout moves the check
           mark on the next rebuild; Command+B and Command+A, posted as key
           presses that also match the items' key equivalents, act once,
           through the host's own shortcut route. With --interactive (a
           person's unlocked desktop: the menus open on screen and take typed
           keys), also: Help menu search lists the app's commands and choosing
           one runs it. Real key presses need the app frontmost: when
           another app keeps the focus, the key checks print "skip: ... app
           not frontmost (<name> is)", unless DAGDA_REQUIRE_FRONTMOST=1
           (CI) makes that a failure.

The menu-bar example opts in (menu_bar = .Platform) and lifts its content
into the drawn bar's strip with menu_bar_is_native(); deck-menus does not
opt in and runs with DAGDA_NATIVE_MENU=1. Then DAGDA_NATIVE_MENU=0 brings the
drawn bar back to menu-bar (and its layout makes room again), and deck-menus
without the variable keeps the drawn bar: the system menu bar is opt-in.

    python3 examples/menu-bar/tests/e2e_native_menu.py [--evidence DIR] [--allow-tcc-skip] [--interactive]

Exit 0 on success, 1 on a failure, 3 when accessibility is not trusted and
--allow-tcc-skip was not given (the driver and appkit phases still ran).
macOS only; elsewhere it prints a skip line and exits 0.
"""

import argparse
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(os.environ["DAGDA_REPO"]).resolve() if os.environ.get("DAGDA_REPO") else Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
HERE = Path(__file__).resolve().parent

failures = []
skips = []
evidence = {}


def check(name, ok, detail=""):
    print(f"{'ok  ' if ok else 'FAIL'} {name}" + (f": {detail}" if detail and not ok else ""), flush=True)
    if not ok:
        failures.append(name)


class Lines:
    """Collects a stream's lines on a thread."""

    def __init__(self, stream):
        self.lines = []
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, args=(stream,), daemon=True).start()

    def _pump(self, stream):
        for raw in iter(stream.readline, b""):
            with self.cond:
                self.lines.append(raw.decode(errors="replace").rstrip("\r\n"))
                self.cond.notify_all()

    def wait(self, pred, timeout=10.0):
        deadline = time.monotonic() + timeout
        with self.cond:
            while True:
                for line in self.lines:
                    if pred(line):
                        return line
                left = deadline - time.monotonic()
                if left <= 0:
                    return None
                self.cond.wait(left)

    def take(self, prefix):
        with self.cond:
            got = [l for l in self.lines if l.startswith(prefix)]
            self.lines = [l for l in self.lines if not l.startswith(prefix)]
            return got


class App:
    def __init__(self, binary, client, sock_dir, name, env_extra):
        self.client = client
        self.sock = str(Path(sock_dir) / f"{name}.sock")
        env = dict(os.environ)
        # A real Cocoa window: no dummy or offscreen driver.
        env.pop("SDL_VIDEODRIVER", None)
        env["SDL_AUDIODRIVER"] = "dummy"
        env["DAGDA_NATIVE_MENU_TRACE"] = "1"
        env.update(env_extra)
        self.proc = subprocess.Popen([str(binary), "--socket", self.sock], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.out = Lines(self.proc.stdout)
        self.err = Lines(self.proc.stderr)
        deadline = time.monotonic() + 20
        while not os.path.exists(self.sock):
            if self.proc.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError(f"{name} did not start: {self.err.lines[-10:]}")
            time.sleep(0.05)

    def driver(self, *args):
        p = subprocess.run([str(self.client), self.sock, *args], capture_output=True, text=True, timeout=20)
        try:
            return json.loads(p.stdout)
        except json.JSONDecodeError:
            return {"raw": p.stdout, "stderr": p.stderr}

    def elements(self):
        return self.driver("inspect").get("elements", [])

    def by_role(self, role):
        return next((e for e in self.elements() if e.get("role") == role), None)

    def actions(self, wait=1.0):
        time.sleep(wait)
        return self.out.take("ACTION")

    def tree(self, after=0):
        """The latest main menu the app read back from AppKit."""
        line = None
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            trees = [l for l in self.err.lines if l.startswith("native-menu: tree ")]
            if len(trees) > after:
                line = trees[-1]
                break
            time.sleep(0.1)
        if line is None:
            return None, None
        rest = line[len("native-menu: tree help="):]
        help_title, _, body = rest.partition(" ")
        return json.loads(help_title), json.loads(body)

    def tree_count(self):
        return len([l for l in self.err.lines if l.startswith("native-menu: tree ")])

    def stop(self):
        self.proc.send_signal(signal.SIGTERM)
        try:
            return self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            return -9


def find(menus, path):
    """A menu item by its path of titles, in AppKit or AX JSON."""
    cur = {"items": menus}
    for part in path.split("/"):
        cur = next((i for i in cur.get("items", []) if i.get("title") == part), None)
        if cur is None:
            return None
    return cur


def titles(menu):
    return [i.get("title", "-") if not i.get("separator") else "-" for i in menu.get("items", [])]


def ax(client, *args):
    p = subprocess.run([str(client), *args], capture_output=True, text=True, timeout=60)
    try:
        return p.returncode, json.loads(p.stdout)
    except json.JSONDecodeError:
        return p.returncode, {"raw": p.stdout}


def can_type(axc, app, what):
    """Real key presses reach only the frontmost application. macOS may keep
    another app (an IDE the person is typing in) in front of the test app;
    then the key checks are skipped, or fail with DAGDA_REQUIRE_FRONTMOST=1
    (set on CI, where nothing competes for focus)."""
    # A fresh CI session can take a few seconds to hand focus to a new app.
    for _ in range(8):
        _, r = ax(axc, "frontmost", str(app.proc.pid))
        if r.get("frontmost") is True:
            return True
        time.sleep(0.5)
    if r.get("pid"):
        reason = f"app not frontmost ({r.get('name') or 'pid ' + str(r.get('pid'))} is)"
    else:
        reason = "app not frontmost (no application has focus: is the screen locked?)"
    if os.environ.get("DAGDA_REQUIRE_FRONTMOST") == "1":
        check(f"{what}: the test app is frontmost (DAGDA_REQUIRE_FRONTMOST=1)", False, reason)
    else:
        print(f"skip: {what}: {reason}", flush=True)
        skips.append(what)
    return False


def build(out):
    out.mkdir(parents=True, exist_ok=True)
    menu_bar = out / "menu-bar-menus"
    deck = out / "deck-menus"
    client = out / "dagda-client"
    axc = out / "macos_menubar_client"
    for src, dst, extra in (
        ("examples/menu-bar", menu_bar, ["-define:MENUS=true"]),
        ("examples/deck-menus", deck, []),
        ("examples/dagda-client", client, []),
    ):
        subprocess.run([ODIN, "build", str(ROOT / src), "-collection:dagda=" + str(ROOT), "-out:" + str(dst), *extra], check=True)
    subprocess.run(["clang", "-Wall", "-Wextra", "-Werror", "-O1", str(HERE / "macos_menubar_client.c"),
                    "-framework", "ApplicationServices", "-framework", "CoreFoundation", "-o", str(axc)], check=True)
    return menu_bar, deck, client, axc


def menu_bar_phase(binary, client, axc, sock_dir, trusted, unlocked):
    app = App(binary, client, sock_dir, "menu-bar", {})
    try:
        app.out.wait(lambda l: l == "READY")
        # driver
        els = app.elements()
        roles = {e.get("role"): e for e in els}
        check("driver: no drawn menu titles", not any(e.get("role") == "menu.title" for e in els), [e.get("text") for e in els if e.get("role") == "menu.title"])
        title = roles.get("note.title", {}).get("bounds", {})
        check("layout: menu_bar_is_native() lifts the content into the bar's strip", title.get("y") == 88, title)
        check("driver: every menu item is listed",
              all(r in roles for r in ("cmd.stamp", "cmd.locked", "cmd.mark", "cmd.flip", "cmd.trim")), sorted(r for r in roles if r))
        stamp = roles.get("cmd.stamp", {})
        reply = app.driver("invoke", str(stamp.get("id")), "activate")
        check("driver: invoke runs Stamp once (origin=driver)", app.actions() == ["ACTION stamp origin=driver"], reply)
        locked = roles.get("cmd.locked", {})
        reply = app.driver("invoke", str(locked.get("id")), "activate")
        check("driver: a disabled item is refused", not reply.get("ok", False) and app.actions(0.5) == [], reply)

        # appkit
        help_title, tree = app.tree()
        evidence["menu_bar_appkit"] = tree
        check("appkit: main menu read back", tree is not None)
        if tree:
            names = [m.get("title") for m in tree]
            check("appkit: app menus between the application menu and Window, Help last",
                  names[1:] == ["File", "View", "Edit", "Window", "Help"], names)
            # mods is the modifier mask >> 17: 8 is Command alone.
            check("appkit: File items, enabled state and key equivalents",
                  [(i["title"], i["enabled"], i["key"]) for i in find(tree, "File")["items"]] ==
                  [("Stamp", True, "p"), ("Locked", False, ""), ("Mark", True, "s")] and
                  find(tree, "File/Stamp")["mods"] == 8 and find(tree, "File/Mark")["mods"] == 8,
                  find(tree, "File"))
            check("appkit: standard Edit commands then the app's Edit items",
                  titles(find(tree, "Edit")) == ["Undo", "Redo", "-", "Cut", "Copy", "Paste", "Select All", "-", "Trim"], titles(find(tree, "Edit")))
            check("appkit: Help is NSApp.helpMenu", help_title == "Help", help_title)
            check("appkit: SDL's Window menu kept", "Minimize" in titles(find(tree, "Window")), titles(find(tree, "Window")))

        if not trusted:
            return
        # ax
        code, bar = ax(axc, "menubar", str(app.proc.pid))
        evidence["menu_bar_ax"] = bar
        menus = bar.get("menus", [])
        check("ax: system menu bar lists the app's menus", [m.get("title") for m in menus][1:] == ["File", "View", "Edit", "Window", "Help"], [m.get("title") for m in menus])
        s = find(menus, "File/Stamp") or {}
        check("ax: Stamp shows Command-P", s.get("enabled") is True and s.get("key") == "P" and s.get("mods") == 0, s)
        check("ax: Locked is disabled", (find(menus, "File/Locked") or {}).get("enabled") is False)
        check("ax: Trim is in Edit", find(menus, "Edit/Trim") is not None)
        code, r = ax(axc, "press", str(app.proc.pid), "File/Stamp")
        check("ax: AXPress on Stamp runs it once (origin=local)", app.actions() == ["ACTION stamp origin=local"], r)
        code, r = ax(axc, "press", str(app.proc.pid), "File/Locked")
        check("ax: AXPress on disabled Locked runs nothing", app.actions() == [], r)
        code, r = ax(axc, "press", str(app.proc.pid), "Edit/Trim")
        check("ax: AXPress on the app's Edit item runs it once", app.actions() == ["ACTION trim origin=local"], r)
        # A standard Edit command does what its keys do: Select All selects
        # the focused field's text (no clipboard command, so the person's
        # clipboard is left alone).
        app.driver("raw", '{"op":"focus-set","id":1}')
        # Command-A also matches Edit > Select All's key equivalent; the
        # field gets it once, as without a menu.
        if can_type(axc, app, "Command-A key check"):
            ax(axc, "key", str(app.proc.pid), "0")  # kVK_ANSI_A
            time.sleep(0.7)
            by_key = app.driver("raw", '{"op":"text-selection"}')
            check("ax: Command-A still selects the focused field's text", by_key.get("anchor") == 0 and by_key.get("caret") == 4, by_key)
            app.driver("raw", '{"op":"text-select","id":1,"anchor":4,"caret":4}')
        before = app.driver("raw", '{"op":"text-selection"}')
        code, r = ax(axc, "press", str(app.proc.pid), "Edit/Select All")
        time.sleep(0.7)
        after = app.driver("raw", '{"op":"text-selection"}')
        check("ax: Edit > Select All selects the focused field's text",
              before.get("anchor") == before.get("caret") and after.get("anchor") == 0 and after.get("caret") == 4, (before, after))
        if unlocked:
            code, r = ax(axc, "search", str(app.proc.pid), "Mark")
            evidence["help_search"] = r
            check("ax: Help menu search finds Mark under Menu Items", "Menu Items" in r.get("results", []) and "Mark" in r.get("results", []), r)
            code, r = ax(axc, "search", str(app.proc.pid), "Flip", "--choose")
            check("ax: choosing a Help search result runs it once", app.actions(1.5) == ["ACTION flip origin=local"], r)
    finally:
        code = app.stop()
        check("menu-bar exits 0 on SIGTERM", code == 0, code)
        evidence["menu_bar_stderr"] = [l for l in app.err.lines if l.startswith("native-menu:") and not l.startswith("native-menu: tree")]


def deck_phase(binary, client, axc, sock_dir, trusted, unlocked):
    # deck-menus does not opt in; DAGDA_NATIVE_MENU=1 turns the system menu
    # bar on for it.
    app = App(binary, client, sock_dir, "deck", {"DAGDA_NATIVE_MENU": "1"})
    try:
        _, tree = app.tree()
        evidence["deck_appkit"] = tree
        if tree:
            layout = find(tree, "Slide/Layout") or {}
            check("appkit: Layout is a submenu with the current layout checked",
                  [(i["title"], i["state"]) for i in layout.get("items", [])] == [("Title Slide", 1), ("Title and Content", 0), ("Section Header", 0)], layout)
            center = find(tree, "Slide/Arrange/Align/Center") or {}
            check("appkit: a command three levels down keeps its shortcut", center.get("key") == "b" and center.get("mods") == 8, center)
            check("appkit: disabled Send to Back", (find(tree, "Slide/Arrange/Send to Back") or {}).get("enabled") is False)
        if not trusted:
            return
        before = app.tree_count()
        code, r = ax(axc, "press", str(app.proc.pid), "Slide/Layout/Section Header")
        check("ax: a nested item runs once (origin=local)", app.actions() == ["ACTION layout-section origin=local"], r)
        _, tree = app.tree(after=before)
        layout = find(tree or [], "Slide/Layout") or {}
        check("appkit: the check mark follows the rebuild",
              [(i["title"], i["state"]) for i in layout.get("items", [])] == [("Title Slide", 0), ("Title and Content", 0), ("Section Header", 1)], layout)
        code, bar = ax(axc, "menubar", str(app.proc.pid))
        mark = (find(bar.get("menus", []), "Slide/Layout/Section Header") or {}).get("mark")
        check("ax: Section Header shows the check mark", mark == "✓", mark)
        # Command-B: the host's shortcut route has the key press (SDL sees it
        # first) and AppKit also finds Center's key equivalent; the native
        # item leaves the press to the host, so Center runs once.
        if can_type(axc, app, "Command-B key check"):
            ax(axc, "key", str(app.proc.pid), "11")  # kVK_ANSI_B
            got = app.actions(1.0)
            left = app.err.wait(lambda l: l.startswith("native-menu: key equivalent left to the host id="), 2.0)
            check("appkit: Center's key equivalent is left to the host", left is not None, app.err.lines[-3:])
            check("ax: Command-B runs Center exactly once (origin=local)", got == ["ACTION align-center origin=local"], got)
    finally:
        code = app.stop()
        check("deck-menus exits 0 on SIGTERM", code == 0, code)


def opt_out_phase(binary, client, sock_dir):
    app = App(binary, client, sock_dir, "drawn", {"DAGDA_NATIVE_MENU": "0"})
    try:
        app.out.wait(lambda l: l == "READY")
        els = app.elements()
        titles_ = [e.get("text") for e in els if e.get("role") == "menu.title"]
        check("opt-out: DAGDA_NATIVE_MENU=0 keeps the drawn bar", titles_ == ["File", "View", "Edit"], titles_)
        check("opt-out: nothing installed", app.tree_count() == 0)
        title = next((e for e in els if e.get("role") == "note.title"), {}).get("bounds", {})
        check("opt-out: the layout keeps room for the drawn bar", title.get("y") == 120, title)
    finally:
        app.stop()


def default_phase(binary, client, sock_dir):
    """An app that does not opt in keeps the drawn bar on macOS too."""
    app = App(binary, client, sock_dir, "default", {})
    try:
        time.sleep(0.5)  # the socket is up once the first frame is built
        titles_ = [e.get("text") for e in app.elements() if e.get("role") == "menu.title"]
        check("default: an app that does not opt in keeps the drawn bar", titles_ == ["Design", "Slide"], titles_)
        check("default: nothing added to the system menu bar", app.tree_count() == 0)
    finally:
        app.stop()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--evidence", type=Path)
    ap.add_argument("--allow-tcc-skip", action="store_true")
    ap.add_argument("--interactive", action="store_true", help="also open Help and type a search (needs an unlocked screen)")
    args = ap.parse_args()
    if sys.platform != "darwin":
        print("e2e_native_menu: skip (macOS only)")
        return 0
    with tempfile.TemporaryDirectory(prefix="dagda-native-menu-") as tmp:
        tmp = Path(tmp)
        menu_bar, deck, client, axc = build(tmp / "bin")
        trusted = ax(axc, "trusted")[1].get("trusted") is True
        unlocked = ax(axc, "locked")[1].get("locked") is False
        print(f"accessibility trusted={trusted} screen unlocked={unlocked} interactive={args.interactive}", flush=True)
        if args.interactive and not unlocked:
            print("e2e_native_menu: --interactive needs an unlocked screen")
            return 1
        unlocked = unlocked and args.interactive
        sock_dir = tempfile.mkdtemp(prefix="dagda-nm-", dir="/tmp")
        try:
            menu_bar_phase(menu_bar, client, axc, sock_dir, trusted, unlocked)
            deck_phase(deck, client, axc, sock_dir, trusted, unlocked)
            opt_out_phase(menu_bar, client, sock_dir)
            default_phase(deck, client, sock_dir)
        finally:
            for f in Path(sock_dir).glob("*"):
                f.unlink()
            os.rmdir(sock_dir)
    if args.evidence:
        args.evidence.mkdir(parents=True, exist_ok=True)
        evidence["trusted"], evidence["unlocked"], evidence["failures"], evidence["skips"] = trusted, unlocked, failures, skips
        (args.evidence / "native-menu.json").write_text(json.dumps(evidence, indent=1))
    if failures:
        print(f"e2e_native_menu: FAIL ({len(failures)}): {failures}")
        return 1
    if not trusted:
        print("e2e_native_menu: driver and appkit phases passed; ax skipped (not trusted for accessibility)")
        return 0 if args.allow_tcc_skip else 3
    notes = ([] if unlocked else ["Help search needs --interactive"]) + [f"skipped {s}: app not frontmost" for s in skips]
    skipped = f" ({'; '.join(notes)})" if notes else ""
    print(f"e2e_native_menu: OK{skipped}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
