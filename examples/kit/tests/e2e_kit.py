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

            # --- Dialog (modal Return + Escape + modal Select click + focus return, plus non-modal) ---
            modal_btn = items("kit.open_modal")[0]
            call("focus-set", id=modal_btn["id"])
            assert call("focus")["path"][0]["role"] == "kit.open_modal"

            mx, my = center(modal_btn["bounds"])
            control(f"click {mx} {my}")
            wait(lambda: len(items("kit.dialog.modal")) == 1, "modal dialog open")
            assert len(items("dialog.scrim")) == 1
            assert call("focus")["path"][0]["role"] == "kit.dialog.modal.confirm"

            # Select inside a modal dialog: open, click an option inside the modal popup,
            # verify selection updates and popup closes while modal remains open.
            msel = items("kit.dialog.modal.select")[0]
            assert msel["text"] == "Immediate", msel
            msx, msy = center(msel["bounds"])
            control(f"click {msx} {msy}")
            wait(lambda: len(items("select.popup")) == 1, "modal select popup open")
            canary_opt = [e for e in items("select.option") if e["text"] == "Canary 10%"][0]
            cox, coy = center(canary_opt["bounds"])
            control(f"click {cox} {coy}")
            wait(lambda: len(items("select.popup")) == 0, "modal select option picked")
            assert items("kit.dialog.modal.select")[0]["text"] == "Canary 10%"
            assert len(items("kit.dialog.modal")) == 1

            # Focus back on modal confirm button and press Return -> confirms and restores focus to opener.
            call("focus-set", id=items("kit.dialog.modal.confirm")[0]["id"])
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

            # Non-modal dialog + Select Escape order: first Escape closes Select popup,
            # leaving non-modal dialog open; second Escape closes non-modal dialog.
            nonmodal_btn = items("kit.open_nonmodal")[0]
            call("focus-set", id=nonmodal_btn["id"])
            nmx, nmy = center(nonmodal_btn["bounds"])
            control(f"click {nmx} {nmy}")
            wait(lambda: len(items("kit.dialog.nonmodal")) == 1, "non-modal open")
            assert len(items("dialog.scrim")) == 0

            sel_btn = items("kit.select")[0]
            sx, sy = center(sel_btn["bounds"])
            control(f"click {sx} {sy}")
            wait(lambda: len(items("select.popup")) == 1, "select popup open with non-modal")
            control("key escape")
            wait(lambda: len(items("select.popup")) == 0, "first escape closed select popup")
            assert len(items("kit.dialog.nonmodal")) == 1, "non-modal dialog must stay open after popup escape"
            control("key escape")
            wait(lambda: len(items("kit.dialog.nonmodal")) == 0, "second escape closed non-modal")
            assert call("focus")["path"][0]["role"] == "kit.open_nonmodal", call("focus")

            # Non-modal dialog + Combobox closed Enter/Escape forwarding:
            # 1) open non-modal, focus combobox -> 1st Escape closes popup, 2nd Escape closes dialog.
            control(f"click {nmx} {nmy}")
            wait(lambda: len(items("kit.dialog.nonmodal")) == 1, "non-modal open for combo escape")
            combo_el = items("kit.combobox")[0]
            cx, cy = center(combo_el["bounds"])
            control(f"click {cx} {cy}")
            wait(lambda: len(items("combobox.popup")) == 1, "combobox popup open with non-modal")
            control("key escape")
            wait(lambda: len(items("combobox.popup")) == 0, "1st escape closed combobox popup")
            assert len(items("kit.dialog.nonmodal")) == 1, "dialog stays open after 1st escape"
            control("key escape")
            wait(lambda: len(items("kit.dialog.nonmodal")) == 0, "2nd escape closed non-modal dialog")

            # 2) open non-modal, focus combobox, Escape closes popup, Enter activates dialog Apply.
            control(f"click {nmx} {nmy}")
            wait(lambda: len(items("kit.dialog.nonmodal")) == 1, "non-modal open for combo enter")
            control(f"click {cx} {cy}")
            wait(lambda: len(items("combobox.popup")) == 1, "combobox popup open for enter test")
            control("key escape")
            wait(lambda: len(items("combobox.popup")) == 0, "combobox popup closed before enter")
            control("key enter")
            wait(lambda: len(items("kit.dialog.nonmodal")) == 0, "enter activated non-modal Apply")
            assert status_text() == "Non-modal dialog applied.", status_text()

            # 3) Non-modal dialog stays completely unobstructed when 3 toasts are stacked:
            # hit-test on Apply and Close hits the dialog buttons (not a toast) and clicking Apply works.
            info_btn = items("kit.toolbar.toast_info")[0]
            warn_btn = items("kit.toolbar.toast_warn")[0]
            ok_btn = items("kit.push_success")[0]
            ix, iy = center(info_btn["bounds"])
            wx_t, wy_t = center(warn_btn["bounds"])
            ox, oy = center(ok_btn["bounds"])
            control(f"click {ix} {iy}", f"click {wx_t} {wy_t}", f"click {ox} {oy}")
            wait(lambda: len(items("toast.item")) == 3, "3 stacked toasts")
            control(f"click {nmx} {nmy}")
            wait(lambda: len(items("kit.dialog.nonmodal")) == 1, "non-modal open with 3 toasts")

            nd_bounds = items("kit.dialog.nonmodal")[0]["bounds"]
            for t_el in items("toast.item"):
                tb = t_el["bounds"]
                disjoint = (
                    nd_bounds["x"] + nd_bounds["width"] <= tb["x"]
                    or tb["x"] + tb["width"] <= nd_bounds["x"]
                    or nd_bounds["y"] + nd_bounds["height"] <= tb["y"]
                    or tb["y"] + tb["height"] <= nd_bounds["y"]
                )
                assert disjoint, f"non-modal dialog {nd_bounds} overlaps toast {tb}"

            apply_btn = items("kit.dialog.nonmodal.apply")[0]
            close_btn = items("kit.dialog.nonmodal.close")[0]
            ax, ay = center(apply_btn["bounds"])
            clx, cly = center(close_btn["bounds"])
            hit_apply = call("hit-test", x=ax, y=ay)
            hit_close = call("hit-test", x=clx, y=cly)
            assert hit_apply["id"] == apply_btn["id"], hit_apply
            assert hit_close["id"] == close_btn["id"], hit_close

            control(f"click {ax} {ay}")
            wait(lambda: len(items("kit.dialog.nonmodal")) == 0, "non-modal Apply clicked with 3 toasts up")
            assert status_text() == "Non-modal dialog applied.", status_text()

            # Let the 3 toasts expire cleanly on the driven clock before continuing.
            call("clock-advance", ms=6000)
            wait(lambda: len(items("toast.item")) == 0, "3 toasts expired")

            # --- Select (reopen scrolls highlighted row into view, keyboard navigate, pick) ---
            control(f"click {sx} {sy}")
            wait(lambda: len(items("select.popup")) == 1, "select popup open")
            # Press End to scroll to the last item, then Escape to close, then reopen:
            # the highlighted selected item (row 0, "Production (US-East)") must be
            # materialized and scrolled back into view at the top!
            control("key end")
            wait(
                lambda: any(e["text"] == "Edge PoP — Tokyo" for e in items("select.option")),
                "select scrolled to bottom on End",
            )
            control("key escape")
            wait(lambda: len(items("select.popup")) == 0, "select closed after End")
            control(f"click {sx} {sy}")
            wait(lambda: len(items("select.popup")) == 1, "select reopened")
            reopen_opts = items("select.option")
            assert any(e["text"] == "Production (US-East)" for e in reopen_opts), reopen_opts
            sel_sc = [c for c in call("scroll")["containers"] if c["role"] == "select.scroll"][0]
            assert sel_sc["offset"]["y"] == 0, sel_sc

            control("key down", "key enter")
            wait(lambda: len(items("select.popup")) == 0, "select picked")
            assert items("kit.select")[0]["text"] == "Staging (EU-West)", items("kit.select")[0]
            assert call("focus")["path"][0]["role"] == "kit.select", call("focus")

            # --- Combobox (virtualized 1,200 options + fuzzy filter + pick + reopen browses all) ---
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
            # Escape then reopen while "zq" is still typed must preserve the filter!
            control("key escape")
            wait(lambda: len(items("combobox.popup")) == 0, "combobox closed with typed query")
            assert items("kit.combobox")[0]["text"] == "zq"
            control("key down")
            wait(lambda: len(items("combobox.popup")) == 1, "combobox reopened with typed query")
            cb_sc_filtered = [c for c in call("scroll")["containers"] if c["role"] == "combobox.scroll"][0]
            assert cb_sc_filtered["virtual_list"]["row_count"] < 1200, cb_sc_filtered
            assert items("combobox.option")[0]["text"] == "0420 — Zephyr Quantum", items("combobox.option")

            control("key enter")
            wait(lambda: len(items("combobox.popup")) == 0, "combobox accepted")
            assert status_text() == "Picked service: 0420 — Zephyr Quantum.", status_text()
            assert items("kit.combobox")[0]["text"] == "0420 — Zephyr Quantum"

            # Reopen combobox via Down -> shows all 1,200 options with picked row scrolled into view!
            control("key down")
            wait(lambda: len(items("combobox.popup")) == 1, "combobox reopened after pick")
            containers = call("scroll")["containers"]
            cb_sc = [c for c in containers if c["role"] == "combobox.scroll"][0]
            assert cb_sc["virtual_list"]["row_count"] == 1200, cb_sc
            assert any(e["text"] == "0420 — Zephyr Quantum" for e in items("combobox.option")), items("combobox.option")
            control("key escape")
            wait(lambda: len(items("combobox.popup")) == 0, "combobox closed after browse")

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

            # Toast eviction while its dismiss button has keyboard focus moves focus
            # to the next surviving toast's dismiss button instead of stranding focus.
            info_btn = items("kit.toolbar.toast_info")[0]
            for n in range(1, 5):
                call("invoke", id=info_btn["id"], action="activate")
                wait(lambda n=n: len(items("toast.item")) == n, f"toast {n} pushed")
            dismiss_btns = items("toast.dismiss")
            assert len(dismiss_btns) == 4, dismiss_btns
            first_dismiss_id = dismiss_btns[0]["id"]
            second_dismiss_id = dismiss_btns[1]["id"]
            call("focus-set", id=first_dismiss_id)
            assert call("focus")["path"][0]["id"] == first_dismiss_id, call("focus")

            # Push a 5th toast -> evicts toast 0 while its dismiss button holds focus.
            call("invoke", id=info_btn["id"], action="activate")
            wait(
                lambda: all(b["id"] != first_dismiss_id for b in items("toast.dismiss")),
                "oldest toast evicted",
            )
            focus_after_evict = call("focus")
            assert len(focus_after_evict["path"]) > 0, focus_after_evict
            assert focus_after_evict["path"][0]["id"] == second_dismiss_id, focus_after_evict

            # Expire remaining toasts before timer-expiry focus test.
            call("clock-advance", ms=6000)
            wait(lambda: len(items("toast.item")) == 0, "eviction test toasts expired")

            # Live check: when a focused toast expires via host timer, focus
            # returns to the previously focused button (kit.open_modal) instead
            # of dropping to None.
            open_modal_id = items("kit.open_modal")[0]["id"]
            call("focus-set", id=open_modal_id)
            assert call("focus")["path"][0]["id"] == open_modal_id, call("focus")
            call("invoke", id=push_ok["id"], action="activate")
            wait(lambda: len(items("toast.item")) == 1, "single toast for expiry focus check")
            exp_dismiss_id = items("toast.dismiss")[0]["id"]
            call("focus-set", id=exp_dismiss_id)
            assert call("focus")["path"][0]["id"] == exp_dismiss_id, call("focus")
            call("clock-advance", ms=3500)
            wait(lambda: len(items("toast.item")) == 0, "focused toast expired")
            focus_after_expire = call("focus")
            assert len(focus_after_expire["path"]) > 0, focus_after_expire
            assert focus_after_expire["path"][0]["id"] == open_modal_id, focus_after_expire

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
            assert "toggle" not in sec_ws, sec_ws
            wx, wy = center(sec_ws["bounds"])
            control(f"click {wx} {wy}")
            wait(lambda: len(items("sidebar.row.themes")) == 0, "workspace section collapsed")

            control(f"click {wx} {wy}")
            wait(lambda: len(items("sidebar.row.themes")) == 1, "workspace section expanded")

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
