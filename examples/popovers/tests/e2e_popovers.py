#!/usr/bin/env python3
"""Drives examples/popovers: app-defined popovers (#346).

    SDL_VIDEODRIVER=dummy python3 examples/popovers/tests/e2e_popovers.py
    SDL_VIDEODRIVER=offscreen python3 examples/popovers/tests/e2e_popovers.py

Pointer and keys reach the window as real SDL events over --control-stdin; a
separate dagda-client process reads and drives the popover.

  keyboard  Typing "@an" in the message field opens the mention list at the
            caret (below the caret band). Down moves the highlight, typing
            "n" still goes to the field and keeps the highlight, Enter
            inserts "@Annika Berg " with the caret after it. Escape closes
            the list until the next "@"; Tab accepts.
  pointer   A click on a row inserts it; a click outside closes the list and
            reaches nothing under it.
  driver    popover reads the list; popover-set moves the highlight; an
            invoke on a row accepts it and a popover-set dismiss closes it,
            all with origin Driver.
  focus     The profile card (anchored to its button) takes keyboard focus
            into its Message button and gives it back to the button on Escape
            and on Close.
  pixels    --script/--final-frame runs at 1x (software) and, on macOS, at 2x
            (a high-density cocoa window): the panel's border, background and
            highlight row are where the tree says; Metal (macOS) or OpenGL
            (elsewhere, offscreen) paints those regions exactly as software.
"""

import json
import math
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(os.environ["DAGDA_REPO"]).resolve() if os.environ.get("DAGDA_REPO") else Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import DeadlineLineReader, decode_png_rgb, stop_process  # noqa: E402

EXE = ".exe" if os.name == "nt" else ""
WAIT_S = 3.0
MENTION, CARD = 50, 60
ANN, ANNIKA, ANAND, CARL = 100, 101, 102, 105
POPUP_BORDER = (92, 108, 138)
POPUP_BG = (30, 35, 46)
HIGHLIGHT = (58, 118, 212)


def build(src: str, out: Path) -> None:
    subprocess.run([str(ROOT / "scripts" / "odin.sh"), "build", str(ROOT / src),
                    f"-collection:dagda={ROOT}", f"-out:{out}"], check=True)


class Fixture:
    def __init__(self, app: Path, client: Path, sock_dir: Path) -> None:
        self.client = client
        os.chmod(sock_dir, 0o700)
        self.sock = sock_dir / "popovers.sock"
        self.lines: list[str] = []
        self.proc = subprocess.Popen([str(app), "--socket", str(self.sock), "--control-stdin"],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, cwd=ROOT)
        try:
            self.reader = DeadlineLineReader(self.proc.stdout)
            ready = self.reader.read_line("startup", timeout=10.0)
            assert ready.startswith("READY "), ready
            pts = dict(p.split("=") for p in ready.split()[1:])
            self.field = pts["field"].replace(",", " ")
            self.profile = pts["profile"].replace(",", " ")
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

    def take(self, prefix: str) -> list[str]:
        """The lines starting with prefix since the last take, oldest first."""
        self.settle()
        found = [line for line in self.lines if line.startswith(prefix)]
        self.lines = [line for line in self.lines if not line.startswith(prefix)]
        return found

    def events(self) -> list[dict]:
        return [dict(p.split("=", 1) for p in line.split()[1:]) for line in self.take("POPOVER ")]

    def text(self) -> str:
        commits = self.take("COMMIT ")
        assert commits, "no commit"
        return json.loads(commits[-1].split("text=", 1)[1])

    def driver(self, *args: str) -> dict:
        self.settle()
        proc = subprocess.run([str(self.client), str(self.sock), *args], capture_output=True, timeout=10)
        return json.loads(proc.stdout)

    def popover(self) -> dict:
        return self.driver("raw", '{"op":"popover"}')

    def popover_set(self, **kw) -> dict:
        return self.driver("raw", json.dumps({"op": "popover-set", **kw}))

    def focus_role(self) -> str | None:
        path = self.driver("raw", '{"op":"focus"}').get("path") or []
        return path[0]["role"] if path else None

    def element(self, id_: int) -> dict:
        for el in self.driver("inspect")["elements"]:
            if el["id"] == id_:
                return el
        raise AssertionError(f"no element {id_}")

    def centre(self, id_: int) -> str:
        b = self.element(id_)["bounds"]
        return f"{b['x'] + b['width'] / 2:g} {b['y'] + b['height'] / 2:g}"

    def close(self) -> int:
        try:
            self.control("quit")
            return self.proc.wait(timeout=5)
        except Exception:
            return -1
        finally:
            stop_process(self.proc)


def clear_field(f: Fixture) -> None:
    f.control(f"click {f.field}", "key end", "key shift+home", "key backspace")
    f.take("COMMIT ")
    f.events()


def case_keyboard(f: Fixture) -> None:
    f.control(f"click {f.field}", "text @an")
    assert f.text() == "@an"
    p = f.popover()
    assert p["open"] and p["id"] == MENTION and p["anchor"] == "caret" and p["anchor_id"] == 1, p
    a, b = p["anchor_rect"], p["bounds"]
    # Below the caret band, snapped to whole points.
    assert p["side"] == "below" and b["y"] == math.floor(a["y"] + a["height"] + 2.5) and b["x"] == math.floor(a["x"] + 0.5), p
    assert [i["id"] for i in p["items"]] == [ANN, ANNIKA, ANAND] and p["highlight"] == ANN, p
    # The panel and its rows: inspect reports them; rows sit inside the panel.
    panel = f.element(MENTION)
    assert panel["popover"]["highlighted"] == ANN, panel
    row = f.element(ANNIKA)
    assert row["popover_content"] == {"popover": MENTION, "item": True, "highlighted": False}, row
    rb = row["bounds"]
    assert b["x"] <= rb["x"] and rb["x"] + rb["width"] <= b["x"] + b["width"], (b, rb)

    f.control("key down")
    ev = f.events()
    assert ev == [{"id": "50", "kind": "Highlight", "item": str(ANNIKA), "reason": "None", "origin": "Local"}], ev
    # Typing goes on in the field; the highlight stays on Annika.
    f.control("text n")
    assert f.text() == "@ann"
    p = f.popover()
    assert [i["id"] for i in p["items"]] == [ANN, ANNIKA] and p["highlight"] == ANNIKA, p
    assert f.focus_role() == "message.field"
    f.control("key enter")
    ev = f.events()
    assert [e["kind"] for e in ev] == ["Accept"] and ev[0]["item"] == str(ANNIKA), ev
    assert f.text() == "@Annika Berg "
    assert not f.popover()["open"]
    sel = f.driver("raw", '{"op":"text-selection"}')
    assert sel.get("caret") == len("@Annika Berg "), sel

    # Escape closes the list until the next "@".
    f.control("text @b")
    assert f.popover()["open"]
    f.control("key escape")
    ev = f.events()
    assert [(e["kind"], e["reason"]) for e in ev] == [("Dismiss", "Escape")], ev
    assert not f.popover()["open"]
    f.control("text o")
    assert not f.popover()["open"]
    assert f.focus_role() == "message.field"
    # Tab accepts.
    f.control("text  @c")
    p = f.popover()
    assert p["open"] and p["highlight"] == CARL, p
    f.control("key tab")
    assert [e["kind"] for e in f.events()] == ["Accept"]
    assert f.text() == "@Annika Berg @bo @Carl Ortiz "
    assert f.focus_role() == "message.field"
    clear_field(f)


def case_pointer(f: Fixture) -> None:
    f.control("text @an")
    f.control(f"click {f.centre(ANAND)}")
    ev = f.events()
    assert [(e["kind"], e["item"], e["origin"]) for e in ev] == [("Accept", str(ANAND), "Local")], ev
    assert f.text() == "@Anand Rao "
    assert f.focus_role() == "message.field"
    # A click outside closes the list and does not reach the button under it.
    f.control("text @a")
    assert f.popover()["open"]
    f.control(f"click {f.profile}")
    ev = f.events()
    assert [(e["kind"], e["reason"]) for e in ev] == [("Dismiss", "Outside_Press")], ev
    assert not f.popover()["open"]
    assert not f.take("MESSAGE ") and f.focus_role() == "message.field"
    clear_field(f)


def case_driver(f: Fixture) -> None:
    f.control("text @an")
    r = f.popover_set(highlight="next")
    assert r["ok"] and r["highlight"] == ANNIKA, r
    r = f.popover_set(highlight=999)
    assert r == {"ok": False, "error": "No_Item"} or r.get("error") == "No_Item", r
    reply = f.driver("invoke", str(ANAND), "activate")
    assert reply.get("ok"), reply
    ev = f.events()
    assert [(e["kind"], e["item"], e["origin"]) for e in ev] == [("Highlight", str(ANNIKA), "Driver"), ("Accept", str(ANAND), "Driver")], ev
    assert f.text() == "@Anand Rao "
    f.control("text @an")
    r = f.popover_set(accept=True)
    assert r["ok"] and not r["open"], r
    assert f.text() == "@Anand Rao @Ann Lee "
    f.events()
    f.control("text @an")
    r = f.popover_set(dismiss=True)
    assert r["ok"] and not r["open"], r
    ev = f.events()
    assert [(e["kind"], e["reason"], e["origin"]) for e in ev] == [("Dismiss", "Driver", "Driver")], ev
    clear_field(f)


def case_focus(f: Fixture) -> None:
    f.control(f"click {f.profile}")
    p = f.popover()
    assert p["open"] and p["id"] == CARD and p["anchor"] == "element" and p["anchor_id"] == 3 and p["side"] == "above", p
    assert f.focus_role() == "card.message"
    f.control("key tab")
    assert f.focus_role() == "card.close"
    f.control("key tab")
    assert f.focus_role() == "card.message"
    f.control("key escape")
    assert [(e["kind"], e["reason"]) for e in f.events()] == [("Dismiss", "Escape")]
    assert not f.popover()["open"]
    assert f.focus_role() == "profile.button"
    # Close (an ordinary button inside the card) closes it too.
    f.control("key space")
    assert f.popover()["open"] and f.focus_role() == "card.message"
    f.control(f"click {f.centre(CARD + 3)}")
    assert not f.popover()["open"]
    assert f.focus_role() == "profile.button"


STEPS = [
    {"click": {"role": "message.field"}},
    {"text": "@an"},
    {"key": "down"},
    {"wait": {"role": "mention.popover", "drawn": {}}},
]


def px_range(lo: float, hi: float, scale: int) -> range:
    return range(math.ceil(lo * scale - 0.5), math.ceil(hi * scale - 0.5))


def capture(app: Path, tmp: Path, name: str, env: dict):
    out = tmp / name
    if out.exists():
        shutil.rmtree(out)
    script = tmp / "steps.json"
    script.write_text(json.dumps({"steps": STEPS}))
    run = subprocess.run([str(app), "--final-frame", str(out), "--script", str(script)],
                         env=dict(os.environ, **env), capture_output=True, text=True, timeout=90)
    if run.returncode != 0 or not (out / "frame.png").exists():
        return None, (run.stdout + run.stderr).strip()[-300:]
    return (decode_png_rgb(out / "frame.png"), json.loads((out / "tree.json").read_text())), ""


def pixel(img, x: int, y: int) -> tuple:
    w, _, buf = img
    off = (y * w + x) * 3
    return tuple(buf[off:off + 3])


def drawn(tree: dict, id_: int) -> dict:
    for el in tree["elements"]:
        if el["id"] == id_:
            return el["drawn"]
    raise AssertionError(f"{id_} not in tree")


def regions(tree: dict) -> list[tuple[float, float, float, float]]:
    """Logical rectangles only the panel and highlight paint (no glyphs)."""
    p, hi = drawn(tree, MENTION), drawn(tree, ANNIKA)
    return [
        (p["x"], p["y"], p["x"] + p["width"], p["y"] + 3),          # top border and fill
        (p["x"], p["y"], p["x"] + 3, p["y"] + p["height"]),         # left border and fill
        (hi["x"], hi["y"], hi["x"] + hi["width"], hi["y"] + 3),     # highlight above the text
    ]


def check_pixels(label: str, cap, scale: int, exact: bool) -> None:
    """The panel's border, fill and highlight row are where the tree says.
    exact: the built-in dark chrome colours (a desktop appearance, as under
    cocoa, may pick others and may draw no border; then the highlight must
    just differ from the fill)."""
    img, tree = cap
    assert tree["scale"] == {"x": scale, "y": scale}, (label, tree["scale"])
    p, hi, ann = drawn(tree, MENTION), drawn(tree, ANNIKA), drawn(tree, ANN)
    s = scale
    border = pixel(img, math.ceil(p["x"] * s - 0.5), math.floor((p["y"] + p["height"] / 2) * s))
    fill = pixel(img, math.floor((p["x"] + 2) * s), math.floor((p["y"] + 2) * s))
    lit = pixel(img, math.floor((hi["x"] + hi["width"] - 3) * s), math.floor((hi["y"] + 2) * s))
    plain = pixel(img, math.floor((ann["x"] + ann["width"] - 3) * s), math.floor((ann["y"] + 2) * s))
    if exact:
        assert (border, fill, lit, plain) == (POPUP_BORDER, POPUP_BG, HIGHLIGHT, POPUP_BG), (label, border, fill, lit, plain)
    else:
        assert plain == fill and lit != fill, (label, border, fill, lit, plain)


def compare(label: str, gpu, sw, scale: int) -> int:
    gi, si = gpu[0], sw[0]
    assert gi[:2] == si[:2], (label, gi[:2], si[:2])
    n = 0
    for x0, y0, x1, y1 in regions(sw[1]):
        for y in px_range(y0, y1, scale):
            for x in px_range(x0, x1, scale):
                assert pixel(gi, x, y) == pixel(si, x, y), f"{label} at ({x},{y}): {pixel(gi, x, y)} vs {pixel(si, x, y)}"
                n += 1
    return n


def case_pixels(app: Path, tmp: Path) -> list[str]:
    notes = []
    sw1, err = capture(app, tmp, "sw1", {"SDL_RENDER_DRIVER": "software"})
    assert sw1, err
    check_pixels("software 1x", sw1, 1, os.environ.get("SDL_VIDEODRIVER") in ("dummy", "offscreen"))
    if platform.system() == "Darwin":
        video, gpu = "cocoa", "metal"
    else:
        video, gpu = "offscreen", "opengl"
    checked = []
    for scale in (1, 2):
        base = {"SDL_VIDEODRIVER": video, "SDL_AUDIODRIVER": "dummy"}
        if scale == 2:
            if video != "cocoa":
                notes.append("2x needs a high-density window (popover_test.odin covers 2x on software)")
                continue
            base["DAGDA_SDL_HIGH_PIXEL_DENSITY"] = "1"
        ref, err = capture(app, tmp, f"ref{scale}", dict(base, SDL_RENDER_DRIVER="software"))
        if not ref or ref[1]["scale"]["x"] != scale:
            notes.append(f"{video} software {scale}x unavailable: {err or 'scale ' + str(ref[1]['scale'])}")
            continue
        check_pixels(f"{video} software {scale}x", ref, scale, video == "offscreen")
        cap, err = capture(app, tmp, f"gpu{scale}", dict(base, SDL_RENDER_DRIVER=gpu))
        if not cap:
            notes.append(f"{gpu} {scale}x unavailable: {err}")
            continue
        check_pixels(f"{gpu} {scale}x", cap, scale, video == "offscreen")
        checked.append(f"{scale}x ({compare(f'{gpu} {scale}x', cap, ref, scale)} px)")
    notes.append(f"exact {gpu} parity in panel regions at {', '.join(checked)}" if checked else f"no {gpu} parity on this host")
    return notes


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="dagda-popovers-e2e-") as td:
        tmp = Path(td)
        app, client = tmp / f"popovers{EXE}", tmp / f"dagda-client{EXE}"
        build("examples/popovers", app)
        build("examples/dagda-client", client)
        sock_dir = Path(tempfile.mkdtemp(prefix="dagda-pop-", dir="/tmp" if os.name != "nt" else None))
        try:
            f = Fixture(app, client, sock_dir)
            try:
                case_keyboard(f)
                case_pointer(f)
                case_driver(f)
                case_focus(f)
            finally:
                code = f.close()
            assert code == 0, f"app exit {code}"
        finally:
            shutil.rmtree(sock_dir, ignore_errors=True)
        notes = case_pixels(app, tmp)
        print("e2e_popovers: OK (" + "; ".join(notes) + ")")
    return 0


if __name__ == "__main__":
    sys.exit(main())
