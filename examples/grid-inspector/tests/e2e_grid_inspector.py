"""End-to-end test for the grid inspector: a spreadsheet's formula bar, grid
and property panel, driven headlessly (SDL_VIDEODRIVER=dummy).

1. --snap is deterministic in light and dark, the two differ, and a narrow
   window still builds every control.
2. Live, through real pointer and key input and through the driver:
   - clicking a cell shows its reference and raw content in the formula bar;
   - arrow keys (and Shift+arrows) move the selection;
   - typing in the formula bar and pressing Enter commits, Escape cancels,
     the commit button commits, and a driver edit sets a cell;
   - the name box jumps to a typed reference and refuses a bad one;
   - F2 on the grid edits in the formula bar, and so does typing (or an
     input method composition) with the grid focused;
   - number format (pointer, keyboard, driver), decimals (pointer, keyboard,
     driver) and alignment (pointer, keyboard, driver) change what the grid
     shows, as do bold, the fill colour (checked in the pixels) and
     collapsing a panel section.
"""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import time
import zlib

ROOT = Path(__file__).resolve().parents[3]
ODIN = ROOT / "scripts/odin.sh"
APP = ROOT / "build/grid-inspector"
CLIENT = ROOT / "build/dagda-client"

# Fixed IDs from examples/grid-inspector/main.odin.
TB_BOLD, NAME_BOX, FX_COMMIT, FORMULA = 2, 21, 23, 25
GRID, STATUS = 30, 91
SEC_FONT, FORMAT, DEC_MINUS, DEC_FIELD, DEC_PLUS = 112, 120, 121, 122, 123
ALIGN_AUTO, ALIGN_CENTER, ALIGN_RIGHT = 126, 128, 129
BOLD, FILL = 131, 134
FORMAT_OPT = {"General": 160, "Number": 161, "Currency": 162, "Percent": 163, "Date": 164}
FILL_LIGHT_YELLOW = 205  # FILL_SWATCH0 + 5: 0xFEF6D8


def cell(ref):
    """The ID of a cell such as "B3": 10000 + 100 * row + column."""
    return 10000 + 100 * (int(ref[1:]) - 1) + (ord(ref[0]) - ord("A"))


def ensure_built():
    (ROOT / "build").mkdir(exist_ok=True)
    if "--no-build" in sys.argv:
        return
    for src, out in (("examples/grid-inspector", APP), ("examples/dagda-client", CLIENT)):
        subprocess.run([str(ODIN), "build", src, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT, check=True)


def center(b):
    return round(b["x"] + b["width"] / 2), round(b["y"] + b["height"] / 2)


def read_png_rgba(path: Path):
    data = path.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"{path}: not a PNG"
    pos, idat = 8, bytearray()
    width = height = bit_depth = color_type = 0
    while pos < len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        ctype, chunk = data[pos + 4:pos + 8], data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height, bit_depth, color_type = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    assert bit_depth == 8 and color_type in (2, 6), (bit_depth, color_type)
    bpp = 4 if color_type == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = width * bpp
    out, prev, idx = bytearray(), bytearray(stride), 0
    for _ in range(height):
        filt = raw[idx]
        idx += 1
        row = bytearray(raw[idx:idx + stride])
        idx += stride
        for i in range(stride):
            a = row[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            if filt == 1:
                row[i] = (row[i] + a) & 0xFF
            elif filt == 2:
                row[i] = (row[i] + b) & 0xFF
            elif filt == 3:
                row[i] = (row[i] + ((a + b) >> 1)) & 0xFF
            elif filt == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                row[i] = (row[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 0xFF
        for x in range(width):
            px = row[x * bpp:x * bpp + bpp]
            out.extend(px if bpp == 4 else px + b"\xff")
        prev = row
    return width, height, bytes(out)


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
    subprocess.run([str(APP), "--size", "760x520", "--select", "B2:E7", "--snap", str(folder / "narrow.png"),
                    "--tree", str(folder / "narrow.json")], check=True)
    tree = (folder / "narrow.json").read_text()
    for role in ("sheet.name-box", "formula.field", "inspector.format", "inspector.column-width"):
        assert f'"role":"{role}"' in tree, f"{role} missing from the narrow window"


def live(folder: Path):
    sock = folder / "grid.sock"
    with subprocess.Popen([str(APP), "--socket", str(sock), "--control-stdin"],
                          stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True) as app:
        def call(op, **fields):
            out = subprocess.check_output([str(CLIENT), str(sock), "raw", json.dumps(dict(op=op, **fields))], timeout=5)
            reply = json.loads(out)
            assert reply["ok"], reply
            return reply

        def elements():
            return call("inspect")["elements"]

        def el(id_):
            found = [e for e in elements() if e["id"] == id_]
            assert len(found) == 1, f"{id_}: {found}"
            return found[0]

        def text(id_):
            return el(id_)["text"]

        def cell_label(ref):
            """The label painting a cell's text (inside the cell's bounds)."""
            b = el(cell(ref))["bounds"]
            for e in elements():
                if e["role"] == "sheet.cell.text":
                    x, y = center(e["bounds"])
                    if b["x"] <= x < b["x"] + b["width"] and b["y"] <= y < b["y"] + b["height"]:
                        return e
            raise AssertionError(f"no text label in {ref}")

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

        def focused():
            path = call("focus").get("path") or []
            return path[0]["id"] if path else None

        def click(id_):
            x, y = center(el(id_)["bounds"])
            control(f"click {x} {y}")

        def invoke(id_):
            call("invoke", id=id_, action="activate")

        def selected(ref, raw):
            return text(NAME_BOX) == ref and text(FORMULA) == raw

        try:
            until(sock.exists, "driver socket")
            until(lambda: any(e["id"] == GRID for e in elements()), "first frame")
            assert selected("B2", "18250")

            # A click shows the cell's reference and raw content.
            click(cell("D4"))
            until(lambda: selected("D4", "21880"), "D4 selected by click")
            until(lambda: focused() == GRID, "grid focused after a click")
            click(cell("F3"))
            until(lambda: selected("F3", "=SUM(B3:E3)"), "a formula's raw text in the formula bar")

            # Arrow keys move the active cell; Shift+arrows extend a range.
            control("key left", "key down", "key down")
            until(lambda: selected("E5", "19050"), "E5 by arrow keys")
            control("key shift+down", "key shift+right")
            until(lambda: text(NAME_BOX) == "E5:F6", "range by Shift+arrows")
            until(lambda: "Count 4" in text(92), "status bar counts the range")
            control("key up")
            until(lambda: selected("F5", "=SUM(B5:E5)"), "an arrow collapses the range")
            control("key left")
            until(lambda: selected("E5", "19050"), "back on E5")

            # Typing in the formula bar and Enter commits and moves down.
            click(FORMULA)
            until(lambda: focused() == FORMULA, "formula field focused")
            control("key ctrl+a", "text 12345", "key return")
            until(lambda: text(cell("E5")) == "$12,345", "E5 committed by Enter")
            until(lambda: selected("E6", "11975"), "Enter moved down to E6")
            assert focused() == GRID, "Enter returns the keyboard to the grid"
            assert text(cell("F5")) == "$65,095", "the row total recalculates"

            # Escape cancels: the cell and the formula bar keep their value.
            click(FORMULA)
            control("key ctrl+a", "text 999")
            until(lambda: text(FORMULA) == "999", "draft typed")
            control("key escape")
            until(lambda: text(FORMULA) == "11975", "Escape restores the formula bar")
            assert text(cell("E6")) == "$11,975"
            until(lambda: focused() == GRID, "Escape returns to the grid")

            # The commit button (by the driver) enters what was typed.
            click(cell("H20"))
            until(lambda: selected("H20", ""), "H20 selected")
            click(FORMULA)
            control("key ctrl+a", "text =SUM(B2:B4)")
            until(lambda: text(FORMULA) == "=SUM(B2:B4)", "formula typed")
            invoke(FX_COMMIT)
            until(lambda: text(cell("H20")) == "53850", "H20 entered by the commit button")

            # A driver edit sets a cell through the same model.
            rev = call("edits", id=cell("H19"))["revision"]
            call("commit", id=cell("H19"), edit="set_value", base_revision=rev,
                 argument={"kind": "text", "text": "=H20*2"})
            until(lambda: text(cell("H19")) == "107700", "H19 set by a driver edit")

            # The name box jumps to a reference; a bad one is refused.
            click(NAME_BOX)
            control("key ctrl+a", "text g9", "key return")
            until(lambda: selected("G9", "=SUM(G2:G7)"), "jumped to G9")
            until(lambda: focused() == GRID, "the jump returns to the grid")
            click(NAME_BOX)
            control("key ctrl+a", "text Z99", "key return")
            until(lambda: "not a cell reference" in text(STATUS), "bad reference refused")
            control("key escape")
            until(lambda: text(NAME_BOX) == "G9", "Escape restores the name box")
            click(NAME_BOX)
            control("key ctrl+a", "text B2:C3", "key return")
            until(lambda: selected("B2:C3", "18250"), "jumped to a range")

            # F2 on the grid edits the active cell in the formula bar.
            invoke(cell("B2"))
            control("key f2")
            until(lambda: focused() == FORMULA, "F2 edits in the formula bar")
            control("key escape")
            until(lambda: focused() == GRID, "Escape leaves the edit")

            # Typing with the grid focused starts editing the active cell
            # with the typed character (#305); Enter enters it.
            invoke(cell("H17"))
            until(lambda: selected("H17", "") and focused() == GRID, "H17 selected")
            control("text 7")
            until(lambda: focused() == FORMULA and text(FORMULA) == "7", "typing on the grid edits the cell")
            control("text 5", "key return")
            until(lambda: text(cell("H17")) == "75", "the typed value entered")
            until(lambda: selected("H18", "") and focused() == GRID, "Enter moved down to H18")
            # The typed character replaces what the cell held; Escape cancels.
            invoke(cell("H17"))
            until(lambda: selected("H17", "75"), "H17 again")
            control("text 4")
            until(lambda: text(FORMULA) == "4", "the cell's content replaced")
            control("key escape")
            until(lambda: selected("H17", "75") and focused() == GRID, "Escape restores the cell")
            # An input method composition carries on into the formula bar.
            invoke(cell("H16"))
            until(lambda: selected("H16", "") and focused() == GRID, "H16 selected")
            control("preedit に")
            until(lambda: focused() == FORMULA, "a composition starts the edit")
            control("preedit にほ", "text 日本", "key return")
            until(lambda: text(cell("H16")) == "日本", "the composed text entered")
            invoke(cell("B2"))
            until(lambda: selected("B2", "18250"), "back on B2")

            # Number format: driver, keyboard, pointer.
            assert text(cell("B2")) == "$18,250" and text(FORMAT) == "Currency"
            invoke(FORMAT_OPT["Number"])
            until(lambda: text(cell("B2")) == "18,250" and text(FORMAT) == "Number", "Number by the driver")
            click(FORMAT)
            until(lambda: el(FORMAT)["dropdown"]["expanded"], "format list open")
            control("key down", "key return")
            until(lambda: text(FORMAT) == "Currency", "Currency by keyboard")
            until(lambda: text(cell("B2")) == "$18,250.00", "Currency shows two decimals")
            click(FORMAT)
            until(lambda: el(FORMAT_OPT["Percent"])["bounds"]["width"] > 0, "options shown")
            click(FORMAT_OPT["Percent"])
            until(lambda: text(cell("B2")) == "1,825,000.00%", "Percent by pointer")
            invoke(FORMAT_OPT["Currency"])
            until(lambda: text(cell("B2")) == "$18,250.00", "back to Currency")

            # Decimals: pointer, keyboard (Up/Down and typing in the field), driver.
            click(DEC_PLUS)
            until(lambda: text(cell("B2")) == "$18,250.000", "a decimal place by pointer")
            click(DEC_FIELD)
            until(lambda: focused() == DEC_FIELD, "decimals field focused")
            control("key down", "key down")
            until(lambda: text(cell("B2")) == "$18,250.0", "Down in the decimals field")
            control("key ctrl+a", "text 4", "key return")
            until(lambda: text(cell("B2")) == "$18,250.0000", "decimals typed")
            invoke(DEC_MINUS)
            until(lambda: text(cell("B2")) == "$18,250.000" and text(DEC_FIELD) == "3", "a decimal place by the driver")

            # Alignment: pointer, keyboard, driver. The grid's text follows.
            assert cell_label("B2")["style"]["align"] == "right", "numbers align right by default"
            click(ALIGN_CENTER)
            until(lambda: el(ALIGN_CENTER).get("toggle") == "on", "Center by pointer")
            until(lambda: cell_label("B2")["style"]["align"] == "center", "B2 centred")
            control("key right")
            until(lambda: el(ALIGN_RIGHT).get("toggle") == "on", "Right by the arrow key")
            invoke(ALIGN_AUTO)
            until(lambda: el(ALIGN_AUTO).get("toggle") == "on", "Auto by the driver")
            control("key left")  # still focused on the strip: Auto is first, nothing moves
            assert el(ALIGN_AUTO).get("toggle") == "on"
            invoke(cell("A3"))
            until(lambda: selected("A3", "South"), "A3")
            invoke(ALIGN_RIGHT)
            until(lambda: cell_label("A3")["style"]["align"] == "right", "text aligned right")

            # Bold from the toolbar is the same state as the panel's toggle.
            assert el(BOLD).get("toggle") == "off"
            click(TB_BOLD)
            until(lambda: el(BOLD).get("toggle") == "on" and el(TB_BOLD).get("toggle") == "on", "bold on")

            # Fill: the swatch's colour is in the cell's pixels.
            png = folder / "a3.png"
            invoke(FILL_LIGHT_YELLOW)
            until(lambda: text(FILL) == "Light yellow", "fill chosen")
            b = el(cell("A3"))["bounds"]
            subprocess.run([str(CLIENT), str(sock), "capture", "--out", str(png)], check=True, stdout=subprocess.DEVNULL)
            w, _, rgba = read_png_rgba(png)
            x, y = b["x"] + 4, b["y"] + b["height"] // 2 - 6
            assert tuple(rgba[(y * w + x) * 4:(y * w + x) * 4 + 3]) == (0xFE, 0xF6, 0xD8), "A3 is not filled"

            # A collapsed section takes its controls out; expanding restores them.
            invoke(SEC_FONT)
            until(lambda: not any(e["id"] == BOLD for e in elements()), "Font collapsed")
            invoke(SEC_FONT)
            until(lambda: any(e["id"] == BOLD for e in elements()), "Font expanded")
        finally:
            control("quit")
            app.wait(timeout=10)
        assert app.returncode == 0, app.returncode


def main():
    ensure_built()
    with tempfile.TemporaryDirectory(prefix="grid-inspector-") as d:
        folder = Path(d)
        snapshots(folder)
        live(folder)
    print("grid-inspector e2e: ok")


if __name__ == "__main__":
    main()
