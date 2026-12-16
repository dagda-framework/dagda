"""Drive the built 100,000-file example with real input and dagda-client."""
import json
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
APP = ROOT / "build/data-table"
CLIENT = ROOT / "build/dagda-client"


def run(folder):
    for n in (1, 2):
        subprocess.run([APP, "--snap", folder / f"{n}.png", "--tree", folder / f"{n}.json"], check=True)
    for ext in ("png", "json"):
        assert (folder / f"1.{ext}").read_bytes() == (folder / f"2.{ext}").read_bytes()
    evidence = folder / "accessibility"
    subprocess.run([APP, "--final-frame", evidence], check=True)
    elements = json.loads((evidence / "audit.json").read_text())["elements"]
    for role, expected in (("files.table", "table"), ("table.header", "column_header"),
                           ("table.row", "row"), ("table.cell", "cell")):
        assert {e["a11y"]["role"] for e in elements if e["role"] == role} == {expected}
    sock = folder / "app.sock"
    with subprocess.Popen([APP, "--socket", sock, "--control-stdin"], stdin=subprocess.PIPE, text=True) as app:
        def call(op, **fields):
            reply = json.loads(subprocess.check_output(
                [CLIENT, sock, "raw", json.dumps(dict(op=op, **fields))], timeout=5))
            assert reply["ok"], reply
            return reply

        def items(role):
            return call("inspect", role=role)["elements"]

        def editors():
            return [e for e in call("inspect")["elements"] if e["role"] == "table.editor"]

        def state():
            return items("files.table")[0]["table"]

        def control(*commands):
            app.stdin.write("\n".join(commands) + "\n")
            app.stdin.flush()

        def wait(check):
            until = time.monotonic() + 4
            while not check():
                assert app.poll() is None and time.monotonic() < until, state()
                time.sleep(0.01)

        try:
            wait(sock.exists)
            assert state()["row_count"] == 100_000 and state()["column_count"] == 3
            assert 8 < len(items("table.row")) < 20
            assert items("table.row")[0]["id"] == 1_099_999
            control("click 80 60")
            wait(lambda: state()["sort"] == "Ascending")
            assert state()["sort_column"] == 11 and items("table.row")[0]["id"] == 1_000_000
            divider = items("table.divider")[0]["bounds"]
            old = items("table.header")[0]["bounds"]["width"]
            x = round(divider["x"] + divider["width"] / 2)
            control(f"down {x} 62", f"move {x + 80} 62", f"up {x + 80} 62")
            wait(lambda: items("table.header")[0]["bounds"]["width"] == old + 80)
            sc = call("scroll")["containers"][0]["id"]
            call("scroll-set", id=sc, x=40)
            assert items("table.header")[0]["bounds"]["x"] == items("table.cell")[0]["bounds"]["x"] == -24
            call("scroll-set", id=sc, x=0)
            control(f"double-click {x + 80} 62")
            wait(lambda: items("table.header")[0]["bounds"]["width"] < old)
            control("click 40 96", "key shift+down", "key shift+down")
            wait(lambda: state()["selected"] == [1_000_000, 1_000_001, 1_000_002])
            control("key enter")
            wait(lambda: items("files.status")[0]["text"] == "Opened Archive-000002")
            primary = "cmd" if sys.platform == "darwin" else "ctrl"
            control(f"{primary}+click 40 128")
            wait(lambda: state()["selected"] == [1_000_000, 1_000_002])
            control("shift+click 40 192")
            wait(lambda: state()["selected"] == [1_000_001, 1_000_002, 1_000_003])
            control("key end")
            wait(lambda: state()["selected"] == [1_099_999])
            assert items("table.row")[-1]["id"] == 1_099_999
            control("key home")
            wait(lambda: state()["selected"] == [1_000_000])
            control("key pagedown")
            wait(lambda: state()["selected"] == [1_000_010])
            control("key pageup")
            wait(lambda: state()["selected"] == [1_000_000])
            cell = items("table.cell")[2]
            cx = int(cell["bounds"]["x"]) + 12
            control(f"double-click {cx} 96")
            wait(lambda: len(editors()) == 1)
            control("text review", "text ed", "key enter")
            wait(lambda: items("table.cell")[2]["text"] == "reviewed" and not editors())
            call("invoke", id=11, action="activate")
            assert state()["sort"] == "Descending" and state()["selected"] == [1_000_000]
            first = items("table.cell")[0]
            call("invoke", id=first["id"], action="activate")
            assert state()["selected"] == [1_099_999]
            call("invoke", id=1_099_999, action="activate")
            assert items("files.status")[0]["text"] == "Opened Archive-099999"
            header = items("table.header")[0]["bounds"]
            sc = call("scroll")["containers"][0]["id"]
            for row in range(40_000, 40_300, 15):
                call("scroll-set", id=sc, y=row * 32)
            assert items("table.header")[0]["bounds"] == header
            assert len(items("table.row")) < 20
            frames = [f for f in call("perf", limit=16)["frames"] if not f["paint_only"]]
            assert len(frames) >= 5
            cost = median(f["total_us"] for f in frames)
            print(f"Median scroll frame {cost:.0f} µs")
            assert cost < 16_667, frames
        finally:
            if app.poll() is None:
                control("quit")
            assert app.wait(timeout=5) == 0


if __name__ == "__main__":
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    with tempfile.TemporaryDirectory(dir="/tmp") as d:
        run(Path(d))
