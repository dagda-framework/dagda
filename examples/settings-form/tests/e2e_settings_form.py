"""End-to-end test for the settings form: an ordinary window built only from
stock controls with the default theme (no app styling).

1. --snap is deterministic in light and dark, and the two differ.
2. Every control is inside the window and reachable by role.
3. Live, through the driver and real input: the switch and checkbox toggle,
   typing into the Name field commits, the slider takes arrow keys, and Save
   reports "Saved" in the footer.
"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
ODIN = ROOT / "scripts/odin.sh"
APP = ROOT / "build/settings-form"
CLIENT = ROOT / "build/dagda-client"

ROLES = [
    "settings.title", "settings.name", "settings.author", "settings.speed",
    "settings.numbers", "settings.autosave", "settings.delete",
    "settings.cancel", "settings.save",
]


def ensure_built():
    (ROOT / "build").mkdir(exist_ok=True)
    if "--no-build" in sys.argv:
        return
    for src, out in (("examples/settings-form", APP), ("examples/dagda-client", CLIENT)):
        subprocess.run([str(ODIN), "build", src, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)


def center(b):
    return round(b["x"] + b["width"] / 2), round(b["y"] + b["height"] / 2)


def snapshots(folder: Path):
    for theme in ("light", "dark"):
        for n in (1, 2):
            subprocess.run([str(APP), "--theme", theme, "--snap", str(folder / f"{theme}-{n}.png"),
                            "--tree", str(folder / f"{theme}-{n}.json")], check=True)
        for ext in ("png", "json"):
            a = (folder / f"{theme}-1.{ext}").read_bytes()
            b = (folder / f"{theme}-2.{ext}").read_bytes()
            assert a == b and a, f"{theme} {ext} snapshot was not deterministic"
    assert (folder / "light-1.png").read_bytes() != (folder / "dark-1.png").read_bytes()


def live(folder: Path):
    sock = folder / "settings.sock"
    with subprocess.Popen([str(APP), "--socket", str(sock), "--control-stdin"],
                          stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True) as app:
        def call(op, **fields):
            out = subprocess.check_output([str(CLIENT), str(sock), "raw", json.dumps(dict(op=op, **fields))], timeout=5)
            reply = json.loads(out)
            assert reply["ok"], reply
            return reply

        def one(role):
            found = [e for e in call("inspect")["elements"] if e["role"] == role]
            assert len(found) == 1, f"{role}: {found}"
            return found[0]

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
            until(lambda: any(e["role"] == "settings.save" for e in call("inspect")["elements"]), "first frame")

            # Reachability: every control is on screen at the default size.
            win = {"width": 560, "height": 520}
            for role in ROLES:
                b = one(role)["bounds"]
                assert b["x"] >= 0 and b["y"] >= 0 and b["x"] + b["width"] <= win["width"] and b["y"] + b["height"] <= win["height"], (role, b)

            # The driver and a click reach the same handler.
            assert one("settings.autosave")["toggle"] == "on"
            call("invoke", id=one("settings.autosave")["id"], action="activate")
            until(lambda: one("settings.autosave")["toggle"] == "off", "autosave off by invoke")
            x, y = center(one("settings.numbers")["bounds"])
            control(f"click {x} {y}")
            until(lambda: one("settings.numbers")["toggle"] == "off", "slide numbers off by click")

            # Typing into the Name field commits on Return.
            x, y = center(one("settings.name")["bounds"])
            control(f"click {x} {y}", "key ctrl+a", "text Board update", "key return")
            until(lambda: one("settings.name")["text"] == "Board update", "name committed")

            # Tab reaches the slider (a click moves it but, like any button
            # here, does not take keyboard focus); then arrow keys move it.
            speed = one("settings.speed")["id"]

            def focused():
                out = subprocess.check_output([str(CLIENT), str(sock), "raw", '{"op":"focus"}'], timeout=5)
                path = json.loads(out).get("path") or []
                return path[0]["id"] if path else None

            for _ in range(12):
                if focused() == speed:
                    break
                control("key tab")
                time.sleep(0.1)
            assert focused() == speed, "Tab never reached the slider"
            v0 = one("slider.value")["text"]
            control("key right")
            until(lambda: one("slider.value")["text"] != v0, "slider moved by key")
            assert one("slider.value")["text"].endswith("%")

            # Save says so in the footer.
            assert one("settings.status")["text"] == ""
            x, y = center(one("settings.save")["bounds"])
            control(f"click {x} {y}")
            until(lambda: one("settings.status")["text"] == "Saved", "saved status")
        finally:
            control("quit")
            app.wait(timeout=10)
        assert app.returncode == 0, app.returncode


def main():
    ensure_built()
    with tempfile.TemporaryDirectory(prefix="settings-form-") as d:
        folder = Path(d)
        snapshots(folder)
        live(folder)
    print("settings-form e2e: ok")


if __name__ == "__main__":
    main()
