#!/usr/bin/env python3
"""Drives the menu-bar fixture through the running window.

Every scenario starts a fresh process, sends input over --control-stdin,
and compares the exact sequence of COMMIT and ACTION lines the app
printed with the sequence written down here. The app never learns where
the caret is, which element has the keyboard or which menu is open, so a
scenario proves those by typing a marker or pressing Enter and checking
what arrived. A menu title or item is clicked where `inspect` over the
--socket driver says it is, so nothing here depends on how the host lays
a menu out.

    python3 examples/menu-bar/tests/e2e_menu_bar.py
    MENUS=1 python3 examples/menu-bar/tests/e2e_menu_bar.py

Without MENUS the fixture builds its menus from buttons, which is all
today's host offers, and the run shows what that cannot do. MENUS=1
builds the fixture with its host-menu opt-in and is the run that has to
pass.

DAGDA_REPO points at a Dagda checkout when this file lives outside one,
and ODIN at a compiler when the checkout has none installed.
"""

import argparse
import json
import os
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(os.environ["DAGDA_REPO"]).resolve() if os.environ.get("DAGDA_REPO") else Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")

HOST_MENUS = os.environ.get("MENUS") == "1"
PRIMARY_MOD = "cmd" if sys.platform == "darwin" else "ctrl"
OTHER_MOD = "ctrl" if sys.platform == "darwin" else "cmd"

# The fixture starts with "abcd" in its title field. This leaves the
# caret at ab|cd whatever a click did: select all, collapse to the start,
# two steps right.
CARET = [("click", "note.title"), f"key {PRIMARY_MOD}+a", "key left", "key right", "key right"]
# Typed last in most scenarios: it lands at the caret only if the field
# still has the keyboard and its caret has not moved.
TYPE_X = "text X"
KEPT = ("COMMIT", "abXcd")


def action(name, origin="local"):
    return ("ACTION", f"{name} origin={origin}")


def click(what):
    """A click in the middle of an element, found by role or, for a menu
    title, by its text."""
    return ("click", what)


def move(what):
    """Moves the pointer to the middle of an element, found by role or, for a
    menu title, by its text."""
    return ("move", what)


def expect_open(title):
    return ("expect_open", title)


def invoke(role, ok=True):
    """A separate dagda-client activates the element with this role."""
    return ("invoke", role, ok)


def listed(role, actions, text=None):
    """A separate dagda-client's inspect lists this role with these actions (and optional text)."""
    return ("listed", role, actions, text)


SCENARIOS = [
    {
        "name": "Escape closes a menu and the caret is where it was: ab|cd, File, Escape, X",
        "steps": CARET + [click("File"), "key escape", TYPE_X],
        "expect": [KEPT],
    },
    {
        "name": "typing while a menu is open does not reach the field",
        "steps": CARET + [click("File"), "text Z", "key escape", TYPE_X],
        "expect": [KEPT],
    },
    {
        "name": "Down then Enter runs the first item, and the field has the keyboard back",
        "steps": CARET + [click("File"), "key down", "key enter", TYPE_X],
        "expect": [action("stamp"), KEPT],
    },
    {
        "name": "Down skips an item that is not enabled",
        "steps": CARET + [click("File"), "key down", "key down", "key enter", TYPE_X],
        "expect": [action("mark"), KEPT],
    },
    {
        "name": "Up from the top goes to the last enabled item",
        "steps": CARET + [click("File"), "key down", "key up", "key enter", TYPE_X],
        "expect": [action("mark"), KEPT],
    },
    {
        "name": "Right opens the next menu, and Left from the first opens the last",
        "steps": [click("File"), "key right", "key down", "key enter", click("File"), "key left", "key down", "key enter"],
        "expect": [action("flip"), action("trim" if HOST_MENUS else "flip")],
    },
    {
        "name": "Enter with nothing highlighted runs nothing and leaves the menu open",
        "steps": CARET + [click("File"), "key enter", "key down", "key enter", TYPE_X],
        "expect": [action("stamp"), KEPT],
    },
    {
        "name": "F10 opens the first menu on its first item, from the keyboard alone",
        "steps": CARET + ["key f10", "key enter", TYPE_X],
        "expect": [action("stamp"), KEPT],
    },
    {
        "name": "Alt+V opens the View menu by its letter",
        "steps": CARET + ["key alt+v", "key enter", TYPE_X],
        "expect": [action("flip"), KEPT],
    }
    if sys.platform != "darwin"
    else {
        # On macOS, Option keeps its typing role and opens no menu (#369);
        # Ctrl+F2 reaches the menu bar instead (examples/keytips).
        "name": "Option+V opens no menu on macOS, and the field keeps the keyboard",
        "steps": CARET + ["key alt+v", "key enter", TYPE_X],
        "expect": [KEPT],
    },
    {
        "name": "a click on an item runs it once and closes the menu",
        "steps": CARET + [click("File"), click("cmd.mark"), "key enter", TYPE_X],
        "expect": [action("mark"), KEPT],
    },
    {
        "name": "a click on an item that is not enabled does nothing and the menu stays open",
        "steps": CARET + [click("File"), click("cmd.locked"), "key down", "key enter", TYPE_X],
        "expect": [action("stamp"), KEPT],
    },
    {
        "name": "a click on the open menu's title closes it",
        "steps": CARET + [click("File"), click("File"), "key down", "key enter", TYPE_X],
        "expect": [KEPT],
    },
    {
        "name": "a focused button has the keyboard back after Escape",
        "steps": [click("note.title"), "key tab", "key f10", "key escape", "key enter"],
        "expect": [action("bump")],
    },
    {
        "name": "a driver finds every item with no menu open, and running one leaves the caret alone",
        "steps": CARET
        + [listed("cmd.stamp", ["activate"]), listed("cmd.locked", []), invoke("cmd.mark"), invoke("cmd.locked", ok=False), TYPE_X],
        "expect": [action("mark", "driver"), KEPT],
    },
    {
        "name": "a driver's activation does not close or move the person's open menu",
        "steps": CARET + [click("File"), "key down", invoke("cmd.flip"), "key enter", TYPE_X],
        "expect": [action("flip", "driver"), action("stamp"), KEPT],
    },
]

SHORTCUT_SCENARIOS = [
    {
        "name": "Print, Save, and Find shortcuts activate their menu commands locally and keep the caret at ab|cd",
        "steps": CARET + ["key primary+p", "key primary+s", "key primary+f", TYPE_X],
        "expect": [action("stamp"), action("mark"), action("flip"), KEPT],
    },
    {
        "name": "keyboard shortcut and menu click invoke the same handler and keep inspect labels intact",
        "steps": CARET
        + [
            listed("cmd.stamp", ["activate"], text="Stamp"),
            listed("cmd.locked", [], text="Locked"),
            listed("cmd.mark", ["activate"], text="Mark"),
            listed("cmd.flip", ["activate"], text="Flip"),
            "key primary+p",
            click("File"),
            click("cmd.stamp"),
            TYPE_X,
        ],
        "expect": [action("stamp"), action("stamp"), KEPT],
    },
    {
        "name": "open menu popup retains keyboard precedence over Print, Save, and Find shortcuts",
        "steps": CARET + [click("File"), "key primary+p", "key primary+s", "key primary+f", "key escape", "key primary+p", TYPE_X],
        "expect": [action("stamp"), KEPT],
    },
    {
        "name": "repeat and extra modifiers do not fire menu shortcuts",
        "steps": CARET
        + [
            "key primary+p+repeat",
            "key primary+s+repeat",
            "key primary+f+repeat",
            "key primary+shift+p",
            "key primary+alt+s",
            "key ctrl+super+f",
            f"key {OTHER_MOD}+p",
            "key primary+p",
            TYPE_X,
        ],
        "expect": [action("stamp"), KEPT],
    },
    {
        "name": "active IME preedit retains precedence over menu shortcuts and commits once",
        "steps": CARET + ["preedit 하", "key primary+p", "key primary+s", "key primary+f", "text 한", "key primary+p", TYPE_X],
        "expect": [("COMMIT", "ab한cd"), action("stamp"), ("COMMIT", "ab한Xcd")],
    },
]

MENU_ITEMS = {
    "File": {"cmd.stamp", "cmd.locked", "cmd.mark"},
    "View": {"cmd.flip"},
    "Edit": {"cmd.trim"},
}

HOVER_SCENARIOS = [
    {
        "name": "hover switches File to Edit to View; Escape restores the field at ab|cd",
        "steps": CARET + [
            click("File"), expect_open("File"),
            move("Edit"), expect_open("Edit"), "key enter", expect_open("Edit"),
            move("View"), expect_open("View"), "key enter", expect_open("View"),
            move("note.status"), expect_open("View"),
            move("cmd.flip"), "key escape", expect_open(None),
            move("File"), expect_open(None), TYPE_X,
        ],
        "expect": [KEPT],
    },
    {
        "name": "hovering an item in the switched popup highlights it for Enter",
        "steps": [click("File"), move("View"), expect_open("View"),
                  move("cmd.flip"), "key enter", expect_open(None)],
        "expect": [action("flip")],
    },
    {
        "name": "clicking the switched title or outside the popup closes it",
        "steps": [click("File"), move("Edit"), expect_open("Edit"), click("Edit"), expect_open(None),
                  click("File"), move("View"), expect_open("View"), click("note.status"), expect_open(None)],
        "expect": [],
    },
]


class Window:
    def __init__(self, binary, client):
        self.client = client
        self.socket = Path(tempfile.mkdtemp(prefix="dagda-menu-sock-")) / "menu.sock"
        args = [str(binary), "--size", "960x540", "--control-stdin", "--socket", str(self.socket)]
        self.proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.fd = self.proc.stdout.fileno()
        self.buf = bytearray()
        self.events = []
        self.errors = []

    def close(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=3)
        self.proc.stdin.close()
        self.proc.stdout.close()
        self.socket.unlink(missing_ok=True)
        self.socket.parent.rmdir()

    def call(self, *args):
        done = subprocess.run([str(self.client), str(self.socket), *args], capture_output=True, text=True, timeout=10)
        try:
            return json.loads(done.stdout)
        except json.JSONDecodeError:
            return {"unreadable": done.stdout, "stderr": done.stderr}

    def find(self, what):
        """The one element with this role, or this text for a menu title."""
        elements = self.call("inspect").get("elements", [])
        found = [el for el in elements if el.get("role") == what or (el.get("role") == "menu.title" and el.get("text") == what)]
        return found[0] if len(found) == 1 else None

    def wait_open_state(self, title):
        # Closed items remain discoverable. Check that all IDs are represented
        # and only the expected menu's rows have visible window bounds.
        roles = set().union(*MENU_ITEMS.values())
        expected = MENU_ITEMS.get(title, set())
        deadline = time.monotonic() + 2
        while True:
            boxes = {el["role"]: el["bounds"] for el in self.call("inspect").get("elements", [])
                     if el.get("role") in roles}
            visible = {role for role, box in boxes.items() if box["width"] > 0 and box["height"] > 0}
            if boxes.keys() == roles and visible == expected:
                return
            if time.monotonic() >= deadline:
                raise TimeoutError(f"expected {title!r} open: visible={sorted(visible)}, missing={sorted(roles - boxes.keys())}")
            time.sleep(0.02)

    def read_line(self, timeout=5.0):
        deadline = time.monotonic() + timeout
        while True:
            nl = self.buf.find(b"\n")
            if nl >= 0:
                raw = bytes(self.buf[:nl])
                del self.buf[: nl + 1]
                return raw.decode("utf-8")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"no complete line within {timeout}s; partial {bytes(self.buf)!r}")
            ready, _, _ = select.select([self.fd], [], [], remaining)
            if ready:
                chunk = os.read(self.fd, 4096)
                if not chunk:
                    raise EOFError("the window exited")
                self.buf.extend(chunk)

    def note(self, line):
        """Keeps an app line; returns True for a control reply."""
        if line.startswith("CONTROL_"):
            if line.startswith("CONTROL_ERR"):
                self.errors.append(f"host refused: {line}")
            return True
        kind, _, rest = line.partition(" ")
        if kind == "COMMIT":
            self.events.append((kind, rest.partition("text=")[2]))
        elif kind == "ACTION":
            self.events.append((kind, rest))
        return False

    def settle(self):
        """Returns once every event queued before this call has been handled."""
        self.proc.stdin.write(b"window-info\n")
        self.proc.stdin.flush()
        while True:
            line = self.read_line()
            if self.note(line) and "window-info" in line:
                return

    def wait_ready(self):
        while not self.read_line().startswith("READY"):
            pass
        self.settle()

    def send(self, line):
        self.proc.stdin.write((line + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        while not self.note(self.read_line()):
            pass
        self.settle()

    def step(self, step):
        if isinstance(step, str):
            self.send(step)
            return
        if step[0] in ("click", "move"):
            op, target = step
            el = self.find(target)
            # Inspect reports window coordinates even for popups over a letterbox.
            box = el and el.get("bounds")
            if not box or box["width"] <= 0 or box["height"] <= 0:
                self.errors.append(f"no visible bounds for {op} on {target!r}")
                return
            self.send(f"{op} {box['x'] + box['width'] / 2:g} {box['y'] + box['height'] / 2:g}")
        elif step[0] == "expect_open":
            self.wait_open_state(step[1])
        elif step[0] == "listed":
            el = self.find(step[1])
            if el is None:
                self.errors.append(f"inspect does not list {step[1]}")
            else:
                if el.get("actions") != step[2]:
                    self.errors.append(f"inspect lists {step[1]} with actions {el.get('actions')}, wanted {step[2]}")
                if len(step) > 3 and step[3] is not None and el.get("text") != step[3]:
                    self.errors.append(f"inspect lists {step[1]} with text {el.get('text')!r}, wanted {step[3]!r}")
        elif step[0] == "invoke":
            el = self.find(step[1])
            if el is None:
                self.errors.append(f"a driver cannot find {step[1]}")
                return
            reply = self.call("invoke", str(el["id"]), "activate")
            if reply.get("ok") is not step[2]:
                self.errors.append(f"driver invoke {step[1]}: wanted ok={step[2]}, got {reply}")
            if step[2] is False and reply.get("error") != "Unsupported_Action":
                self.errors.append(f"driver invoke {step[1]}: wanted error Unsupported_Action, got {reply}")
            self.settle()


def show(event):
    return f"{event[0]} {'text=' if event[0] == 'COMMIT' else ''}{event[1]}"


def run_scenario(binary, client, scenario):
    window = Window(binary, client)
    problem = None
    try:
        window.wait_ready()
        for step in scenario["steps"]:
            window.step(step)
    except (TimeoutError, EOFError, subprocess.TimeoutExpired) as err:
        problem = str(err)
    finally:
        window.close()
    lines = []
    if problem:
        lines.append(f"stopped early: {problem}")
    lines += window.errors
    if window.events != scenario["expect"]:
        lines.append("expected:")
        lines += [f"    {show(e)}" for e in scenario["expect"]] or ["    (nothing)"]
        lines.append("got:")
        lines += [f"    {show(e)}" for e in window.events] or ["    (nothing)"]
    return lines


def run_two_windows_shortcut_scenario(binary, client):
    """Main cross-window isolation check: two independent windows A and B share
    the same Print item ID; sending primary+p to B activates B once, A zero
    times, and typing X in B produces abXcd."""
    win_a = Window(binary, client)
    win_b = Window(binary, client)
    problem = None
    try:
        win_a.wait_ready()
        win_b.wait_ready()
        for step in CARET:
            win_b.step(step)
        win_b.step("key primary+p")
        win_b.step(TYPE_X)
        win_a.settle()
    except (TimeoutError, EOFError, subprocess.TimeoutExpired) as err:
        problem = str(err)
    finally:
        win_a.close()
        win_b.close()
    lines = []
    if problem:
        lines.append(f"stopped early: {problem}")
    lines += [f"window A: {e}" for e in win_a.errors]
    lines += [f"window B: {e}" for e in win_b.errors]
    if win_a.events:
        lines.append("window A expected nothing, got:")
        lines += [f"    {show(e)}" for e in win_a.events]
    want_b = [action("stamp"), KEPT]
    if win_b.events != want_b:
        lines.append("window B expected:")
        lines += [f"    {show(e)}" for e in want_b]
        lines.append("window B got:")
        lines += [f"    {show(e)}" for e in win_b.events] or ["    (nothing)"]
    return lines


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--only", help="run scenarios whose name contains this text")
    opts = parser.parse_args()

    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    menus = HOST_MENUS

    with tempfile.TemporaryDirectory(prefix="dagda-menu-") as tmp:
        binary = Path(tmp) / "menu-bar"
        build = [ODIN, "build", str(EXAMPLE), f"-collection:dagda={ROOT}", f"-out:{binary}"]
        if menus:
            build.append("-define:MENUS=true")
        if subprocess.call(build, cwd=ROOT) != 0:
            print("\nthe fixture did not build" + (" with its host-menu opt-in" if menus else ""))
            return 2
        client = Path(tmp) / "dagda-client"
        subprocess.check_call([ODIN, "build", "examples/dagda-client", f"-collection:dagda={ROOT}", f"-out:{client}"], cwd=ROOT)

        all_scenarios = SCENARIOS + (SHORTCUT_SCENARIOS + HOVER_SCENARIOS if menus else [])
        chosen = [s for s in all_scenarios if not opts.only or opts.only in s["name"]]
        failed = 0
        total = len(chosen)
        for scenario in chosen:
            lines = run_scenario(binary, client, scenario)
            print(f"{'FAIL' if lines else 'PASS'}  {scenario['name']}")
            for line in lines:
                print(f"      {line}")
            failed += bool(lines)

        two_win_name = "two independent windows A and B: Print in B activates only B and keeps ab|cd"
        if menus and (not opts.only or opts.only in two_win_name):
            total += 1
            lines = run_two_windows_shortcut_scenario(binary, client)
            print(f"{'FAIL' if lines else 'PASS'}  {two_win_name}")
            for line in lines:
                print(f"      {line}")
            failed += bool(lines)

    mode = "host menus" if menus else "today's host, menus built from buttons"
    print(f"\n{total - failed} of {total} scenarios passed ({mode}, SDL {os.environ['SDL_VIDEODRIVER']})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
