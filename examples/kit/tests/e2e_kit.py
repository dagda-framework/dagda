"""End-to-end test for the component kit showcase (#437)."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
ODIN = ROOT / "scripts/odin.sh"
APP = ROOT / "build/kit"
CLIENT = ROOT / "build/dagda-client"


def ensure_built():
    (ROOT / "build").mkdir(exist_ok=True)
    if "--no-build" in sys.argv:
        return
    subprocess.run(
        [str(ODIN), "build", "examples/kit", "-collection:dagda=.", f"-out:{APP}"],
        cwd=ROOT,
        check=True,
    )
    subprocess.run(
        [str(ODIN), "build", "examples/dagda-client", "-collection:dagda=.", f"-out:{CLIENT}"],
        cwd=ROOT,
        check=True,
    )


def center(bounds):
    return round(bounds["x"] + bounds["width"] / 2), round(bounds["y"] + bounds["height"] / 2)


def run(folder: Path):
    # 1. Deterministic --snap in Light and Dark modes.
    for theme in ("light", "dark"):
        for n in (1, 2):
            subprocess.run(
                [
                    str(APP),
                    "--theme",
                    theme,
                    "--demo-toast",
                    "--snap",
                    str(folder / f"{theme}-{n}.png"),
                    "--tree",
                    str(folder / f"{theme}-{n}.json"),
                ],
                check=True,
            )
        for ext in ("png", "json"):
            a = (folder / f"{theme}-1.{ext}").read_bytes()
            b = (folder / f"{theme}-2.{ext}").read_bytes()
            assert a == b and len(a) > 0, f"{theme} {ext} snapshot was not deterministic"
    assert (folder / "light-1.png").read_bytes() != (folder / "dark-1.png").read_bytes()

    # 2. Accessibility roles verified via --final-frame audit.json.
    base_audit = folder / "a11y-base"
    subprocess.run([str(APP), "--demo-toast", "--final-frame", str(base_audit)], check=True)
    base_els = json.loads((base_audit / "audit.json").read_text())["elements"]
    role_map = {}
    for el in base_els:
        role_map.setdefault(el["role"], set()).add(el["a11y"]["role"])
    assert role_map["kit.sidebar"] == {"navigation"}, role_map
    assert role_map["sidebar.section.components"] == {"button"}, role_map
    assert role_map["sidebar.row.overview"] == {"list_item"}, role_map
    assert role_map["kit.split"] == {"splitter"}, role_map
    assert role_map["kit.select"] == {"combo_box"}, role_map
    assert role_map["kit.combobox"] == {"combo_box"}, role_map
    assert role_map["toast.item"] == {"status", "alert"}, role_map

    modal_audit = folder / "a11y-modal"
    subprocess.run([str(APP), "--demo-modal", "--final-frame", str(modal_audit)], check=True)
    modal_els = json.loads((modal_audit / "audit.json").read_text())["elements"]
    modal_roles = {e["a11y"]["role"] for e in modal_els if e["role"] == "kit.dialog.modal"}
    assert modal_roles == {"dialog"}, modal_roles

    # 3. Live driver + control-stdin + driven-clock interactive walkthrough.
    sock = folder / "kit.sock"
    with subprocess.Popen(
        [str(APP), "--socket", str(sock), "--control-stdin", "--clock", "driven"],
        stdin=subprocess.PIPE,
        text=True,
    ) as app:
        def call(op, **fields):
            reply = json.loads(
                subprocess.check_output(
                    [str(CLIENT), str(sock), "raw", json.dumps(dict(op=op, **fields))],
                    timeout=5,
                )
            )
            assert reply["ok"], reply
            return reply

        def items(role):
            return [e for e in call("inspect")["elements"] if e["role"] == role]

        def status_text():
            return items("kit.status")[0]["text"]

        def control(*commands):
            app.stdin.write("\n".join(commands) + "\n")
            app.stdin.flush()

        def wait(check, desc=""):
            until = time.monotonic() + 5.0
            while not check():
                assert app.poll() is None and time.monotonic() < until, f"timeout waiting for {desc}"
                time.sleep(0.01)

        try:
            wait(sock.exists, "driver socket")

            # --- Dialog (modal Return + Escape + focus return, plus non-modal) ---
            modal_btn = items("kit.open_modal")[0]
            call("focus-set", id=modal_btn["id"])
            assert call("focus")["path"][0]["role"] == "kit.open_modal"

            mx, my = center(modal_btn["bounds"])
            control(f"click {mx} {my}")
            wait(lambda: len(items("kit.dialog.modal")) == 1, "modal dialog open")
            assert len(items("dialog.scrim")) == 1
            assert call("focus")["path"][0]["role"] == "kit.dialog.modal.confirm"

            # Return confirms default button and returns focus to opener.
            control("key enter")
            wait(lambda: len(items("kit.dialog.modal")) == 0, "modal dialog confirmed")
            assert status_text() == "Modal dialog confirmed.", status_text()
            assert call("focus")["path"][0]["role"] == "kit.open_modal", call("focus")

            # Re-open modal and press Escape -> dismisses and returns focus.
            control(f"click {mx} {my}")
            wait(lambda: len(items("kit.dialog.modal")) == 1, "modal dialog reopen")
            control("key escape")
            wait(lambda: len(items("kit.dialog.modal")) == 0, "modal dialog escaped")
            assert status_text() == "Modal dialog cancelled.", status_text()
            assert call("focus")["path"][0]["role"] == "kit.open_modal", call("focus")

            # Non-modal dialog: no scrim, Escape closes and returns focus.
            nonmodal_btn = items("kit.open_nonmodal")[0]
            call("focus-set", id=nonmodal_btn["id"])
            nmx, nmy = center(nonmodal_btn["bounds"])
            control(f"click {nmx} {nmy}")
            wait(lambda: len(items("kit.dialog.nonmodal")) == 1, "non-modal open")
            assert len(items("dialog.scrim")) == 0
            control("key escape")
            wait(lambda: len(items("kit.dialog.nonmodal")) == 0, "non-modal closed")
            assert call("focus")["path"][0]["role"] == "kit.open_nonmodal", call("focus")

            # --- Select (open, keyboard navigate, pick) ---
            sel_btn = items("kit.select")[0]
            sx, sy = center(sel_btn["bounds"])
            control(f"click {sx} {sy}")
            wait(lambda: len(items("select.popup")) == 1, "select popup open")
            control("key down", "key enter")
            wait(lambda: len(items("select.popup")) == 0, "select picked")
            assert items("kit.select")[0]["text"] == "Staging (EU-West)", items("kit.select")[0]
            assert call("focus")["path"][0]["role"] == "kit.select", call("focus")

            # --- Combobox (virtualized 1,200 options + fuzzy filter + pick) ---
            combo_el = items("kit.combobox")[0]
            cx, cy = center(combo_el["bounds"])
            control(f"click {cx} {cy}")
            wait(lambda: len(items("combobox.popup")) == 1, "combobox popup open")
            visible_opts = items("combobox.option")
            assert 4 <= len(visible_opts) <= 12, f"expected virtualized slice, got {len(visible_opts)}"
            containers = call("scroll")["containers"]
            assert any(c["role"] == "combobox.scroll" and c["virtual_list"]["row_count"] == 1200 for c in containers), containers

            # Fuzzy filter with "zq" -> picks "0420 — Zephyr Quantum".
            control("text zq")
            wait(
                lambda: len(items("combobox.option")) >= 1
                and items("combobox.option")[0]["text"] == "0420 — Zephyr Quantum",
                "fuzzy match 0420 — Zephyr Quantum",
            )
            control("key enter")
            wait(lambda: len(items("combobox.popup")) == 0, "combobox accepted")
            assert status_text() == "Picked service: 0420 — Zephyr Quantum.", status_text()
            assert items("kit.combobox")[0]["text"] == "0420 — Zephyr Quantum"

            # --- Toast (stacking + hover pause + deterministic driven clock timeout) ---
            push_ok = items("kit.push_success")[0]
            push_warn = items("kit.toolbar.toast_warn")[0]
            px1, py1 = center(push_ok["bounds"])
            px2, py2 = center(push_warn["bounds"])
            control(f"click {px1} {py1}", f"click {px2} {py2}")
            wait(lambda: len(items("toast.item")) == 2, "two stacked toasts")
            t1_id = items("toast.item")[0]["id"]
            t2_id = items("toast.item")[1]["id"]

            # Advance 1500 ms: both still visible (3000 ms & 4000 ms durations).
            call("clock-advance", ms=1500)
            assert len(items("toast.item")) == 2

            # Hover first toast to pause its timer (1500 ms remaining).
            call("hover-set", id=t1_id)

            # Advance 3000 ms: unhovered second toast (4000 ms total, 4500 ms elapsed) expires,
            # while hovered first toast remains paused and visible!
            call("clock-advance", ms=3000)
            remaining = items("toast.item")
            assert len(remaining) == 1 and remaining[0]["id"] == t1_id, remaining

            # Unhover first toast -> resumes with 1500 ms remaining.
            call("hover-set", clear=True)
            call("clock-advance", ms=1000)
            assert len(items("toast.item")) == 1
            call("clock-advance", ms=600)
            assert len(items("toast.item")) == 0

            # --- Split view (drag + min/max clamp) ---
            assert round(items("kit.sidebar")[0]["bounds"]["width"]) == 240
            div = items("kit.split")[0]["bounds"]
            dx, dy = center(div)
            control(f"down {dx} {dy}", f"move {dx + 60} {dy}", f"up {dx + 60} {dy}")
            wait(lambda: round(items("kit.sidebar")[0]["bounds"]["width"]) == 300, "split dragged to 300")

            div = items("kit.split")[0]["bounds"]
            dx, dy = center(div)
            control(f"down {dx} {dy}", f"move 700 {dy}", f"up 700 {dy}")
            wait(lambda: round(items("kit.sidebar")[0]["bounds"]["width"]) == 360, "split clamped to max 360")

            div = items("kit.split")[0]["bounds"]
            dx, dy = center(div)
            control(f"down {dx} {dy}", f"move 20 {dy}", f"up 20 {dy}")
            wait(lambda: round(items("kit.sidebar")[0]["bounds"]["width"]) == 180, "split clamped to min 180")

            # --- Sidebar (collapse/expand section + select row) ---
            assert len(items("sidebar.row.themes")) == 1
            sec_ws = items("sidebar.section.workspace")[0]
            assert sec_ws["toggle"] == "on"
            wx, wy = center(sec_ws["bounds"])
            control(f"click {wx} {wy}")
            wait(lambda: len(items("sidebar.row.themes")) == 0, "workspace section collapsed")
            assert items("sidebar.section.workspace")[0]["toggle"] == "off"

            control(f"click {wx} {wy}")
            wait(lambda: len(items("sidebar.row.themes")) == 1, "workspace section expanded")
            assert items("sidebar.section.workspace")[0]["toggle"] == "on"

            pickers_row = items("sidebar.row.pickers")[0]
            rx, ry = center(pickers_row["bounds"])
            control(f"click {rx} {ry}")
            wait(lambda: items("kit.heading")[0]["text"] == "Select & Combobox", "sidebar row selected")
            assert status_text() == "Selected sidebar item: Select & Combobox.", status_text()
        finally:
            if app.poll() is None:
                control("quit")
            assert app.wait(timeout=5) == 0


if __name__ == "__main__":
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    ensure_built()
    with tempfile.TemporaryDirectory(dir="/tmp") as d:
        run(Path(d))
    print("e2e_kit passed")
