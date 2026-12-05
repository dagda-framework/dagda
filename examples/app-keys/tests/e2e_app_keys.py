"""Inspect the counter and edited text after keys pass through the SDL event loop."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/composition-conflict/tests"))
from e2e_composition_conflict import DeadlineLineReader, send_control, stop_process, wait_for_role_text


def exercise(app, client, tmp):
    sock = tmp / "window.sock"
    proc = subprocess.Popen([app, "--socket", sock, "--control-stdin"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    try:
        reader = DeadlineLineReader(proc.stdout)
        assert reader.read_line("startup") == f"Listening {sock}"

        def control(command):
            return send_control(proc, reader, command)

        def inspect(role, text):
            return wait_for_role_text(client, sock, role, text)["elements"][0]

        def count(n):
            inspect("keys.count", str(n))

        count(0)
        for key, expected in [("right", 1), ("right", 2), ("left", 1), ("escape", 0), ("right", 1)]:
            control(f"key {key}")
            count(expected)

        # F10 opens the menu. Its item gains bounds while open. Escape closes
        # it, and must leave the counter at 1.
        control("key f10")
        for key in ("right", "left"):
            control(f"key {key}")
            item = inspect("keys.reset", "Reset")
            assert item["bounds"]["width"] > 0, item
            count(1)
        control("key escape")
        control("window-info")
        item = inspect("keys.reset", "Reset")
        assert item["bounds"]["width"] == 0, item
        count(1)

        field = inspect("keys.field", "abcd")["bounds"]
        control(f"click {field['x'] + 5} {field['y'] + field['height'] / 2}")
        for key in ("home", "right", "right", "right", "left", "escape"):
            control(f"key {key}")
        control("text X")
        inspect("keys.field", "abXcd")
        count(1)

        # Navigation during preedit leaves the insertion point intact. Escape
        # cancels the second preedit while an ordinary key can still insert.
        control("preedit 하")
        control("key left")
        count(1)
        control("key right")
        count(1)
        control("text 한")
        inspect("keys.field", "abX한cd")
        control("preedit 나")
        control("key escape")
        control("text !")
        inspect("keys.field", "abX한!cd")
        count(1)
        control("quit")
        assert proc.wait(timeout=5) == 0
    finally:
        stop_process(proc)




def exercise_deck(app, client, tmp):
    """Six-slide deck starting on slide 3: presentation keys,
    boundary stops, and the button/field/menu/IME precedence."""
    import re

    sock = tmp / "deck.sock"
    proc = subprocess.Popen([app, "--socket", sock, "--control-stdin"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    try:
        reader = DeadlineLineReader(proc.stdout)
        assert reader.read_line("startup") == f"Listening {sock}"

        def control(command):
            return send_control(proc, reader, command)

        def inspect(role, text):
            return wait_for_role_text(client, sock, role, text)["elements"][0]

        def deck():
            # Read the deck status directly (no expected text to wait for).
            import json as _json
            out = subprocess.run([client, sock, "inspect", "keys.deck"], capture_output=True, check=True).stdout.decode()
            el = _json.loads(out)["elements"][0]
            m = re.fullmatch(r"slide=(\d+) selected=(\d+) keys=(\d+) builds=(\d+)", el["text"])
            assert m, el
            return tuple(int(v) for v in m.groups())  # slide, selected, keys, builds

        def expect_deck(want):
            deadline = __import__("time").monotonic() + 3
            last = None
            while __import__("time").monotonic() < deadline:
                last = deck()
                if last == want:
                    return last
                __import__("time").sleep(0.01)
            raise AssertionError(f"deck {last} != {want}")

        assert deck() == (3, 3, 0, deck()[3])
        base_builds = deck()[3]
        # (key, slide after, keys delta, builds delta)
        steps = [
            ("space", 4, 1, 1), ("pagedown", 5, 1, 1), ("pageup", 4, 1, 1),
            ("home", 1, 1, 1), ("end", 6, 1, 1),
            ("space", 6, 1, 1), ("pagedown", 6, 1, 1),  # stops at the end (rebuild, no move)
            ("pageup", 5, 1, 1), ("escape", 3, 0, 1),    # back to selected
            ("home", 1, 1, 1), ("pageup", 1, 1, 1),     # stops at the start (rebuild, no move)
        ]
        keys_so_far = 0
        for key, want_slide, kdelta, bdelta in steps:
            before = deck()
            control(f"key {key}")
            control("window-info")
            keys_so_far += kdelta
            after = expect_deck((want_slide, 3, keys_so_far, before[3] + bdelta)) if bdelta else deck()
            assert after == (want_slide, 3, keys_so_far, before[3] + bdelta), (key, before, after)
        print(f"[deck] start=3 space/pagedown/pageup/home/end with boundary stops and escape-to-selected passed (builds={deck()[3]})")

        # Focused button: Space arms and activates on the host's
        # side; the app must not also advance the slide.
        control("key right")  # counter 0 -> 1 (existing Left/Right behavior)
        inspect("keys.count", "1")
        field = inspect("keys.field", "abcd")["bounds"]
        control(f"click {field['x'] + 5} {field['y'] + field['height'] / 2}")
        control("key tab")  # field -> Reset button
        before = deck()
        control("key space")
        inspect("keys.count", "0")  # button activated and reset the counter
        after = deck()
        assert after[0] == before[0] and after[2] == before[2], (before, after)
        print("[deck] focused-button Space activated without advancing the slide")

        # Focused editable field: Home/End move the caret and do
        # not reach the app; typing proves the caret position.
        control(f"click {field['x'] + 5} {field['y'] + field['height'] / 2}")
        before = deck()
        control("key end")
        control("text !")
        inspect("keys.field", "abcd!")
        control("key home")
        control("text @")
        inspect("keys.field", "@abcd!")
        after = deck()
        assert after[2] == before[2], (before, after)
        print("[deck] editable-field Home/End kept the keys and moved the caret")

        # Open menu retains precedence over presentation keys.
        before = deck()
        control("key f10")
        control("key pagedown")
        control("key space")
        control("key escape")
        after = deck()
        assert after[0] == before[0] and after[2] == before[2], (before, after)
        print("[deck] open menu kept PageDown/Space from the app")

        # IME composition retains precedence too.
        control(f"click {field['x'] + 5} {field['y'] + field['height'] / 2}")
        control("key end")
        before = deck()
        control("preedit \u314e")
        control("key pagedown")
        control("key space")
        after = deck()
        assert after[2] == before[2], (before, after)
        control("text \ud55c")
        inspect("keys.field", "@abcd!\ud55c")
        after = deck()
        assert after[2] == before[2], (before, after)
        print("[deck] IME composition kept PageDown/Space from the app and committed once")

        control("quit")
        assert proc.wait(timeout=5) == 0
    finally:
        stop_process(proc)


if __name__ == "__main__":
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-keys-") as directory:
        tmp = Path(directory)
        for name in ("app-keys", "dagda-client"):
            subprocess.run([ROOT / "scripts/odin.sh", "build", f"examples/{name}",
                            "-collection:dagda=.", f"-out:{tmp / name}"], cwd=ROOT, check=True)
        exercise(tmp / "app-keys", tmp / "dagda-client", tmp)
        exercise_deck(tmp / "app-keys", tmp / "dagda-client", tmp)
    print("Application keys, menus, caret and IME checks passed.")
