"""End-to-end test for the compact inspector: density, disabled controls and
a stepper built from the controls package's public widget procs.

1. --snap is deterministic, compact and comfortable differ, and compact
   controls are 26 points tall where comfortable ones are 32.
2. Disabled controls resolve with no actions: Undo before any change, Blur
   while there is no shadow, the Justify segment always, and the narrower
   button at the minimum width.
3. Live, through the driver and real input: the stepper's own buttons and
   its field change the width; checking Drop shadow turns Blur on; Lock
   layer turns every control below it off, and invoking one is refused;
   the Compact toolbar toggle changes density without a restart.
"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
ODIN = ROOT / "scripts/odin.sh"
APP = ROOT / "build/compact-controls"
CLIENT = ROOT / "build/dagda-client"

LOCKED = [
    "inspector.width.down", "inspector.width.up", "inspector.opacity",
    "inspector.shadow", "inspector.blur", "inspector.align.left",
    "inspector.align.center", "inspector.align.right",
]


def ensure_built():
    (ROOT / "build").mkdir(exist_ok=True)
    if "--no-build" in sys.argv:
        return
    for src, out in (("examples/compact-controls", APP), ("examples/dagda-client", CLIENT)):
        subprocess.run([str(ODIN), "build", src, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)


def center(b):
    return round(b["x"] + b["width"] / 2), round(b["y"] + b["height"] / 2)


def by_role(tree, role):
    found = [e for e in tree["elements"] if e["role"] == role]
    assert len(found) == 1, f"{role}: {found}"
    return found[0]


def snapshots(folder: Path):
    trees = {}
    for density in ("compact", "comfortable"):
        for n in (1, 2):
            subprocess.run([str(APP), "--theme", "light", "--density", density,
                            "--snap", str(folder / f"{density}-{n}.png"),
                            "--tree", str(folder / f"{density}-{n}.json")], check=True)
        for ext in ("png", "json"):
            a = (folder / f"{density}-1.{ext}").read_bytes()
            b = (folder / f"{density}-2.{ext}").read_bytes()
            assert a == b and a, f"{density} {ext} snapshot was not deterministic"
        trees[density] = json.loads((folder / f"{density}-1.json").read_text())
    assert (folder / "compact-1.png").read_bytes() != (folder / "comfortable-1.png").read_bytes()

    # A switch row is one control high: 26 compact, 32 comfortable.
    assert by_role(trees["compact"], "inspector.lock")["bounds"]["height"] == 26
    assert by_role(trees["comfortable"], "inspector.lock")["bounds"]["height"] == 32

    tree = trees["compact"]
    for role in ("inspector.undo", "inspector.blur", "inspector.align.justify"):
        e = by_role(tree, role)
        assert e.get("disabled") and e["actions"] == [], (role, e)
    for role in ("inspector.opacity", "inspector.shadow", "inspector.width.down", "inspector.width.up"):
        e = by_role(tree, role)
        assert not e.get("disabled") and e["actions"] == ["activate"], (role, e)


def live(folder: Path):
    sock = folder / "inspector.sock"
    with subprocess.Popen([str(APP), "--socket", str(sock), "--control-stdin"],
                          stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True) as app:
        def call(op, ok=True, **fields):
            # dagda-client exits 1 when the app refuses the request.
            run = subprocess.run([str(CLIENT), str(sock), "raw", json.dumps(dict(op=op, **fields))],
                                 capture_output=True, timeout=5)
            reply = json.loads(run.stdout)
            if ok:
                assert reply["ok"] and run.returncode == 0, reply
            return reply

        def one(role):
            return by_role(call("inspect"), role)

        def control(*lines):
            app.stdin.write("\n".join(lines) + "\n")
            app.stdin.flush()

        def until(check, what, timeout=5.0):
            end = time.monotonic() + timeout
            while time.monotonic() < end:
                if check():
                    return
                time.sleep(0.05)
            raise AssertionError(f"timed out waiting for {what}")

        try:
            until(sock.exists, "driver socket")
            until(lambda: any(e["role"] == "inspector.lock" for e in call("inspect")["elements"]), "first frame")

            # The stepper: a click on its plus button, a driver invoke on its
            # minus button, and a commit in its field all reach the app.
            assert one("inspector.width")["text"] == "120"
            x, y = center(one("inspector.width.up")["bounds"])
            control(f"click {x} {y}")
            until(lambda: one("inspector.width")["text"] == "130", "wider by click")
            assert not one("inspector.undo").get("disabled"), "a change makes Undo available"
            call("invoke", id=one("inspector.width.down")["id"], action="activate")
            until(lambda: one("inspector.width")["text"] == "120", "narrower by invoke")
            x, y = center(one("inspector.width")["bounds"])
            control(f"click {x} {y}", "key ctrl+a", "text 20", "key return")
            until(lambda: one("inspector.width")["text"] == "20", "width committed")
            # At the minimum the narrower button is off.
            down = one("inspector.width.down")
            assert down.get("disabled") and down["actions"] == [], down

            # Blur applies only with a shadow.
            assert one("inspector.blur").get("disabled")
            call("invoke", id=one("inspector.shadow")["id"], action="activate")
            until(lambda: not one("inspector.blur").get("disabled"), "blur on with a shadow")

            # Locking turns off everything below the lock, and the driver is
            # refused like a click would be.
            call("invoke", id=one("inspector.lock")["id"], action="activate")
            until(lambda: one("inspector.opacity").get("disabled"), "controls off when locked")
            for role in LOCKED:
                e = one(role)
                assert e.get("disabled") and e["actions"] == [], (role, e)
            assert "inspector.width" not in [e["role"] for e in call("inspect")["elements"] if e.get("editable")]
            refused = call("invoke", ok=False, id=one("inspector.shadow")["id"], action="activate")
            assert not refused["ok"], refused
            assert one("inspector.shadow")["toggle"] == "on", "a refused invoke changed nothing"
            subprocess.run([str(CLIENT), str(sock), "capture", "--out", str(folder / "locked.png")], check=True, timeout=5,
                           stdout=subprocess.DEVNULL)
            assert (folder / "locked.png").stat().st_size > 0

            # Density changes live from the toolbar.
            assert one("inspector.lock")["bounds"]["height"] == 26
            call("invoke", id=one("inspector.compact")["id"], action="activate")
            until(lambda: one("inspector.lock")["bounds"]["height"] == 32, "comfortable density")
            assert one("inspector.compact")["toggle"] == "off"
        finally:
            control("quit")
            app.wait(timeout=10)
        assert app.returncode == 0, app.returncode


def main():
    ensure_built()
    with tempfile.TemporaryDirectory(prefix="compact-controls-") as d:
        folder = Path(d)
        if "--keep" in sys.argv:
            folder = ROOT / "build/compact-controls-e2e"
            folder.mkdir(parents=True, exist_ok=True)
        snapshots(folder)
        live(folder)
    print("compact-controls e2e: ok")


if __name__ == "__main__":
    main()
