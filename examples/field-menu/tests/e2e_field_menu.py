#!/usr/bin/env python3
"""Drives examples/field-menu: an editable field's own context menu, merged
with the spelling menu on a misspelled word and opened where the pointer or
the caret is (#276).

    SDL_VIDEODRIVER=dummy python3 examples/field-menu/tests/e2e_field_menu.py
    SDL_VIDEODRIVER=offscreen python3 examples/field-menu/tests/e2e_field_menu.py

Pointer and keys reach the window as real SDL events over --control-stdin; a
separate dagda-client process inspects the menu and invokes its rows. The
bundled word list is forced (DAGDA_SPELL_PROVIDER=bundled) so the marks and
suggestions are the same on every machine.

  pointer   A right-click on "Recieve" focuses the title with the caret at
            the click and opens one menu: suggestions, Ignore, Add to
            Dictionary, a separator, then Cut ... Look Up, with Bold's check,
            Format's submenu and Look Up disabled. Bold reaches App.handle
            with the clicked offset and word.
  caret     In the body, a right-click moves the caret from the end of the
            text to the click; Format > Upper Case (a submenu item, chosen by
            the pointer) rewrites the clicked word. With all text selected,
            a right-click keeps the selection.
  keyboard  Shift+F10 in "Recieve" opens the combined menu below the caret,
            first suggestion highlighted: Enter replaces the word. The Menu
            key on a correct word opens the field's own items: Up skips the
            disabled row, Right opens Format, Down and Enter choose Lower Case.
  unfocused With the caret in the title, a right-click on a correct word of
            the body moves text focus and the caret there, so Upper Case
            changes the body, not the title.
  ime       While the title composes, Shift+F10 and the Menu key open
            nothing, and a right-click on the title or on the body opens no
            menu at all, moves no caret and keeps the composition. After it
            ends, Shift+F10 opens the combined menu again.
  driver    Closed menus list the field's items without bounds and no
            spelling rows. A driver Shift+F10 opens the combined menu; a
            separate client invokes a suggestion; then it invokes Bold while
            the body's menu is open and the app sees origin Driver with the
            clicked word.
"""

import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(os.environ["DAGDA_REPO"]).resolve() if os.environ.get("DAGDA_REPO") else Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import DeadlineLineReader, decode_png_rgb, stop_process  # noqa: E402

ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
EXE = ".exe" if os.name == "nt" else ""
WAIT_S = 3.0
TITLE, BODY = 1, 2
TITLE_TEXT = "Recieve the quarterly report"
BODY_TEXT = "Report draft is ready.\nPlease review the plan."
FIELD_ROLES = ["field.cut", "field.copy", "field.paste", "field.bold", "field.format", "field.lookup"]


def blen(text: str) -> int:
    return len(text.encode("utf-8"))


class Fixture:
    def __init__(self, app: Path, client: Path, out: Path, sock_dir: Path) -> None:
        self.client, self.out = client, out
        os.chmod(sock_dir, 0o700)
        self.sock = sock_dir / "field-menu.sock"
        self.lines: list[str] = []
        env = dict(os.environ, DAGDA_SPELL_PROVIDER="bundled")
        self.proc = subprocess.Popen([str(app), "--socket", str(self.sock), "--control-stdin"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, cwd=ROOT, env=env)
        try:
            self.reader = DeadlineLineReader(self.proc.stdout)
            ready = self.reader.read_line("startup", timeout=10.0)
            assert ready.startswith("READY "), ready
            pts = dict(p.split("=") for p in ready.split()[1:])
            self.point = {TITLE: tuple(int(v) for v in pts["title"].split(",")),
                          BODY: tuple(int(v) for v in pts["body"].split(","))}
            listening = self.reader.read_line("listening", timeout=10.0)
            assert listening == f"Listening {self.sock}", listening
        except BaseException:
            stop_process(self.proc)
            raise

    def control(self, *commands: str) -> None:
        self.proc.stdin.write("".join(c + "\n" for c in commands).encode("utf-8"))
        self.proc.stdin.flush()
        for command in commands:
            while True:
                line = self.reader.read_line(f"control {command}", timeout=5.0)
                if line.startswith("CONTROL_"):
                    assert line.startswith("CONTROL_OK"), f"{command!r} -> {line!r}"
                    break
                self.lines.append(line)

    def settle(self) -> None:
        self.control("window-info")

    def last(self, prefix: str) -> str | None:
        self.settle()
        found = [line for line in self.lines if line.startswith(prefix)]
        return found[-1] if found else None

    def wait_line(self, prefix: str, what: str) -> str:
        start = time.monotonic()
        while True:
            self.settle()
            found = [line for line in self.lines if line.startswith(prefix)]
            if found:
                return found[-1]
            assert time.monotonic() - start < WAIT_S, f"{what}: no {prefix!r} line in {self.lines}"
            time.sleep(0.02)

    def selection(self) -> tuple[int, int, int] | None:
        line = self.last("SELECTION id=")
        if line is None:
            return None
        parts = dict(p.split("=") for p in line.split()[1:])
        return int(parts["id"]), int(parts["anchor"]), int(parts["caret"])

    def menu_line(self, what: str) -> dict:
        line = self.wait_line("MENU ", what)
        self.lines.remove(line)
        return dict(p.split("=", 1) for p in line.split()[1:] if "=" in p)

    def driver(self, *args: str) -> dict:
        proc = subprocess.run([str(self.client), str(self.sock), *args], capture_output=True, timeout=10)
        return json.loads(proc.stdout)

    def elements(self) -> list[dict]:
        self.settle()
        return self.driver("inspect").get("elements", [])

    def by_role(self, role: str) -> list[dict]:
        return [el for el in self.elements() if el.get("role") == role]

    def one(self, role: str) -> dict:
        found = self.by_role(role)
        assert len(found) == 1, f"{role}: {found}"
        return found[0]

    def menu_rows(self) -> list[dict]:
        """The open menu's rows, top to bottom."""
        rows = [el for el in self.elements()
                if (el.get("role", "").startswith("spelling.") or el.get("role", "").startswith("field."))
                and el.get("bounds", {}).get("width", 0) > 0]
        return sorted(rows, key=lambda el: el["bounds"]["y"])

    def center(self, el: dict) -> str:
        b = el["bounds"]
        return f"{b['x'] + b['width'] / 2:g} {b['y'] + b['height'] / 2:g}"

    def right_click(self, field: int, dx: int = 0) -> None:
        x, y = self.point[field]
        self.control(f"right-click {x + dx} {y}")

    def driver_key(self, name: str) -> None:
        reply = self.driver("raw", json.dumps({"op": "input", "kind": "key", "key": name}))
        assert reply.get("ok") and reply.get("tracked"), reply
        start = time.monotonic()
        while self.driver("raw", '{"op":"about"}')["input_done"] < reply["seq"]:
            assert time.monotonic() - start < WAIT_S, f"driver key {name} never handled"
            time.sleep(0.01)

    def focus(self, field: int, end: bool = False) -> None:
        x, y = self.point[field]
        self.control(f"click {x} {y}", "key primary+end" if end else "key primary+home")

    def close(self) -> int:
        try:
            self.control("quit")
            return self.proc.wait(timeout=5)
        except Exception:
            return -1
        finally:
            stop_process(self.proc)


def expect_combined(f: Fixture) -> list[dict]:
    rows = f.menu_rows()
    roles = [r["role"] for r in rows]
    spell = [r for r in roles if r.startswith("spelling.")]
    assert spell and spell[-2:] == ["spelling.ignore", "spelling.add"], roles
    assert roles[len(spell):] == FIELD_ROLES, roles
    assert rows[0]["text"] == "Receive", rows[0]
    add, cut = rows[len(spell) - 1]["bounds"], rows[len(spell)]["bounds"]
    assert cut["y"] > add["y"] + add["height"], f"no separator before the field's items: {add} {cut}"
    return rows


def case_pointer(f: Fixture) -> None:
    # Closed: the field's items are discoverable without bounds; no spelling rows.
    assert all(f.one(role)["bounds"]["width"] == 0 for role in FIELD_ROLES)
    assert not f.by_role("spelling.suggestion")
    f.right_click(TITLE)
    sel = f.selection()
    assert sel and sel[0] == TITLE and sel[1] == sel[2] and 0 < sel[2] < 7, sel
    rows = expect_combined(f)
    by = {r["role"]: r for r in rows}
    assert by["field.bold"].get("checked") is False, by["field.bold"]
    assert by["field.format"].get("submenu") is True, by["field.format"]
    assert by["field.lookup"]["actions"] == [], by["field.lookup"]
    upper = f.one("field.upper")
    assert upper["bounds"]["width"] == 0 and upper.get("menu_parent") == by["field.format"]["id"], upper
    shot = f.out / "combined.png"
    f.control(f"screenshot {shot}")
    decode_png_rgb(shot)

    f.control(f"click {f.center(by['field.bold'])}")
    m = f.menu_line("Bold")
    assert m == {"item": "field.bold", "origin": "Local", "field": str(TITLE), "offset": str(sel[2]),
                 "word": "0,7", "misspelled": "true", "pointer": "true"}, m
    assert f.one("field.bold").get("checked") is True
    assert not f.menu_rows(), "the menu closed"
    assert not [line for line in f.lines if line.startswith("COMMIT")], f.lines


def case_caret(f: Fixture) -> None:
    f.focus(BODY, end=True)
    assert f.selection() == (BODY, blen(BODY_TEXT), blen(BODY_TEXT)), f.selection()
    f.right_click(BODY)
    sel = f.selection()
    assert sel[0] == BODY and sel[1] == sel[2] and 0 < sel[2] < 6, f"caret not moved to the click: {sel}"
    rows = f.menu_rows()
    assert [r["role"] for r in rows] == FIELD_ROLES, rows
    fmt = {r["role"]: r for r in rows}["field.format"]
    f.control(f"move {f.center(fmt)}")
    upper = f.one("field.upper")
    assert upper["bounds"]["width"] > 0, "Format's submenu did not open"
    f.control(f"click {f.center(upper)}")
    m = f.menu_line("Upper Case")
    assert m["item"] == "field.upper" and m["offset"] == str(sel[2]) and m["word"] == "0,6" and m["misspelled"] == "false", m
    commit = f.wait_line("COMMIT field=2", "upper case")
    assert commit == 'COMMIT field=2 text="REPORT draft is ready.\\nPlease review the plan."', commit

    # A click inside the selection keeps it.
    f.control("key primary+a")
    whole = (BODY, 0, blen(BODY_TEXT))
    assert f.selection() == whole, f.selection()
    f.right_click(BODY, dx=8)
    assert f.selection() == whole, f"selection changed: {f.selection()}"
    copy = f.one("field.copy")
    f.control(f"click {f.center(copy)}")
    m = f.menu_line("Copy")
    assert m["item"] == "field.copy" and 0 < int(m["offset"]) < 6, m
    assert f.selection() == whole


def case_keyboard(f: Fixture) -> None:
    f.focus(TITLE)
    assert f.selection() == (TITLE, 0, 0), f.selection()
    f.control("key shift+f10")
    expect_combined(f)
    f.control("key enter")
    commit = f.wait_line("COMMIT field=1", "suggestion")
    assert commit == 'COMMIT field=1 text="Receive the quarterly report"', commit
    assert not [line for line in f.lines if line.startswith("MENU ")], "a suggestion reached App.handle"
    assert not f.menu_rows()

    f.control("key menu")
    rows = f.menu_rows()
    assert [r["role"] for r in rows] == FIELD_ROLES, rows
    f.control("key up", "key right", "key down", "key enter")
    m = f.menu_line("Lower Case")
    caret = f.selection()[2]
    assert m == {"item": "field.lower", "origin": "Local", "field": str(TITLE), "offset": str(caret),
                 "word": "0,7", "misspelled": "false", "pointer": "false"}, m
    commit = f.wait_line('COMMIT field=1 text="receive', "lower case")
    assert commit == 'COMMIT field=1 text="receive the quarterly report"', commit


def case_unfocused(f: Fixture) -> None:
    f.focus(TITLE, end=True)
    assert f.selection() == (TITLE, blen(TITLE_TEXT), blen(TITLE_TEXT)), f.selection()
    f.right_click(BODY)
    sel = f.selection()
    assert sel[0] == BODY and sel[1] == sel[2] and 0 < sel[2] < 6, f"the body did not take focus and the caret: {sel}"
    assert [r["role"] for r in f.menu_rows()] == FIELD_ROLES
    f.control(f"move {f.center(f.one('field.format'))}")
    f.control(f"click {f.center(f.one('field.upper'))}")
    m = f.menu_line("Upper Case")
    assert m["field"] == str(BODY) and m["word"] == "0,6", m
    commit = f.wait_line("COMMIT", "upper case")
    assert commit == 'COMMIT field=2 text="REPORT draft is ready.\\nPlease review the plan."', commit
    assert not [line for line in f.lines if line.startswith("COMMIT field=1")], f.lines


def case_ime(f: Fixture) -> None:
    f.focus(TITLE)
    f.control("preedit ka")
    f.wait_line(f"COMPOSITION id={TITLE} composing=true", "preedit")
    before = f.selection()
    f.control("key shift+f10", "key menu")
    assert not f.menu_rows(), "a menu opened during composition"
    # Neither the composing field nor the other document field opens any
    # menu, app rows included.
    for field in (TITLE, BODY):
        f.right_click(field, dx=20)
        assert not f.menu_rows(), f"a menu opened on field {field} during composition: {f.menu_rows()}"
        assert f.selection() == before, (field, before, f.selection())
    assert f"COMPOSITION id={TITLE} composing=false" not in f.lines, f.lines
    f.control("key escape", "key escape")
    f.wait_line(f"COMPOSITION id={TITLE} composing=false", "composition end")
    f.focus(TITLE)
    f.control("key shift+f10")
    expect_combined(f)


def case_driver(f: Fixture) -> None:
    f.focus(TITLE)
    f.driver_key("shift+f10")
    rows = expect_combined(f)
    reply = f.driver("invoke", str(rows[0]["id"]), "activate")
    assert reply.get("ok"), reply
    commit = f.wait_line("COMMIT field=1", "driver suggestion")
    assert commit == 'COMMIT field=1 text="Receive the quarterly report"', commit
    assert not f.menu_rows()

    f.right_click(BODY)
    caret = f.selection()[2]
    bold = f.one("field.bold")
    assert bold["bounds"]["width"] > 0
    reply = f.driver("invoke", str(bold["id"]), "activate")
    assert reply.get("ok"), reply
    m = f.menu_line("driver Bold")
    assert m == {"item": "field.bold", "origin": "Driver", "field": str(BODY), "offset": str(caret),
                 "word": "0,6", "misspelled": "false", "pointer": "true"}, m


CASES = [case_pointer, case_caret, case_unfocused, case_keyboard, case_ime, case_driver]


def main() -> int:
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    video = os.environ["SDL_VIDEODRIVER"]
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "build" / f"field-menu-{video}"
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="dagda-field-menu-") as tmp:
        app, client = Path(tmp) / f"field-menu{EXE}", Path(tmp) / f"dagda-client{EXE}"
        for src, dst in (("examples/field-menu", app), ("examples/dagda-client", client)):
            subprocess.check_call([ODIN, "build", src, f"-collection:dagda={ROOT}", f"-out:{dst}"], cwd=ROOT)
        failed = 0
        for case in CASES:
            sock_dir = Path(tempfile.mkdtemp(prefix="fm-", dir=tmp))
            f = Fixture(app, client, out, sock_dir)
            try:
                case(f)
                print(f"PASS  {case.__name__}")
            except (AssertionError, TimeoutError, EOFError, subprocess.TimeoutExpired, json.JSONDecodeError, TypeError, KeyError, IndexError) as err:
                failed += 1
                print(f"FAIL  {case.__name__}: {err}")
            finally:
                code = f.close()
                if code != 0:
                    failed += 1
                    print(f"FAIL  {case.__name__}: the window exited {code}")
    print(f"\n{len(CASES) - failed} of {len(CASES)} field-menu cases passed (SDL {video})")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
