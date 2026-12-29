"""End-to-end test for a dialog made of fields (#518, #519).

Through the real host: the dialog opens with the caret in its Name field;
Return there presses Rename and Escape dismisses, with no keymap of the
app's own; Escape during an IME composition only cancels the composition;
Escape with the combobox's list open only closes the list; a driver invoke
of Cancel reaches the same handler as Escape.
"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
ODIN = ROOT / "scripts/odin.sh"
APP = ROOT / "build/dialog-form"
CLIENT = ROOT / "build/dagda-client"


def ensure_built():
    (ROOT / "build").mkdir(exist_ok=True)
    if "--no-build" in sys.argv:
        return
    for src, out in (("examples/dialog-form", APP), ("examples/dagda-client", CLIENT)):
        subprocess.run([str(ODIN), "build", src, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)


def center(bounds):
    return round(bounds["x"] + bounds["width"] / 2), round(bounds["y"] + bounds["height"] / 2)


def run(folder: Path):
    # 1. Deterministic snapshot of the open dialog, caret in Name.
    for n in (1, 2):
        subprocess.run(
            [str(APP), "--demo-dialog", "--snap", str(folder / f"open-{n}.png"), "--tree", str(folder / f"open-{n}.json")],
            check=True,
        )
    for ext in ("png", "json"):
        a = (folder / f"open-1.{ext}").read_bytes()
        b = (folder / f"open-2.{ext}").read_bytes()
        assert a == b and len(a) > 0, f"{ext} snapshot was not deterministic"

    # 2. Live walkthrough: driver + control-stdin.
    sock = folder / "form.sock"
    with subprocess.Popen([str(APP), "--socket", str(sock), "--control-stdin"], stdin=subprocess.PIPE, text=True) as app:
        def call(op, **fields):
            reply = json.loads(
                subprocess.check_output([str(CLIENT), str(sock), "raw", json.dumps(dict(op=op, **fields))], timeout=5)
            )
            assert reply["ok"], reply
            return reply

        def items(role):
            return [e for e in call("inspect")["elements"] if e["role"] == role]

        def status():
            return items("form.status")[0]["text"]

        def focus_role():
            path = call("focus").get("path") or []
            return path[0]["role"] if path else None

        def control(*commands):
            app.stdin.write("\n".join(commands) + "\n")
            app.stdin.flush()

        def wait(check, desc):
            until = time.monotonic() + 5.0
            while not check():
                assert app.poll() is None and time.monotonic() < until, f"timeout waiting for {desc}"
                time.sleep(0.01)

        def dialog_open():
            return len(items("form.dialog")) == 1

        def open_dialog():
            # The opener holds focus, so closing the dialog returns it there.
            opener = items("form.open")[0]
            call("focus-set", id=opener["id"])
            ox, oy = center(opener["bounds"])
            control(f"click {ox} {oy}")
            wait(dialog_open, "dialog open")
            # #518: focus, with the caret, is in Name, not on Rename.
            wait(lambda: focus_role() == "form.name", "caret in Name")
            sel = call("text-selection")
            assert sel["active"] and sel["id"] == items("form.name")[0]["id"], sel

        try:
            wait(sock.exists, "driver socket")
            assert not dialog_open()

            # Type straight into Name, then Return presses Rename (#519).
            open_dialog()
            control("key end", "text  v2", "key enter")
            wait(lambda: not dialog_open(), "Return in Name renamed")
            assert status() == "Renamed to Quarterly review.txt v2 in Documents", status()
            assert items("form.file")[0]["text"] == "Quarterly review.txt v2"
            wait(lambda: focus_role() == "form.open", "focus back on the opener")

            # Escape in Name dismisses the dialog through Cancel's event.
            open_dialog()
            control("text  draft", "key escape")
            wait(lambda: not dialog_open(), "Escape in Name dismissed")
            assert status() == "Cancelled", status()
            assert items("form.file")[0]["text"] == "Quarterly review.txt v2"
            wait(lambda: focus_role() == "form.open", "focus back after Escape")

            # Escape during an IME composition cancels the composition only.
            open_dialog()
            call("input", kind="preedit", text="ka")
            wait(lambda: call("text-selection")["composing"], "composition started")
            call("input", kind="key", key="escape")
            wait(lambda: not call("text-selection")["composing"], "composition cancelled")
            assert dialog_open(), "Escape during a composition must not dismiss"
            call("input", kind="key", key="escape")
            wait(lambda: not dialog_open(), "second Escape dismissed")
            assert status() == "Cancelled", status()

            # Escape with the combobox list open closes the list only.
            open_dialog()
            fx, fy = center(items("form.folder")[0]["bounds"])
            control(f"click {fx} {fy}")
            wait(lambda: len(items("combobox.popup")) == 1, "folder list open")
            control("key escape")
            wait(lambda: len(items("combobox.popup")) == 0, "Escape closed the list")
            assert dialog_open(), "Escape with the list open must leave the dialog open"
            control("key escape")
            wait(lambda: not dialog_open(), "next Escape dismissed")
            assert status() == "Cancelled", status()

            # A driver invoke of Cancel reaches the same handler.
            open_dialog()
            control("text  x")
            call("invoke", id=items("form.cancel")[0]["id"], action="activate")
            wait(lambda: not dialog_open(), "invoke Cancel dismissed")
            assert status() == "Cancelled", status()
            assert items("form.file")[0]["text"] == "Quarterly review.txt v2"
        finally:
            if app.poll() is None:
                control("quit")
            assert app.wait(timeout=10) == 0
    assert not sock.exists()


def main():
    ensure_built()
    with tempfile.TemporaryDirectory(prefix="dagda-dialog-form-") as tmp:
        run(Path(tmp))
    print("dialog-form end-to-end test passed")


if __name__ == "__main__":
    main()
