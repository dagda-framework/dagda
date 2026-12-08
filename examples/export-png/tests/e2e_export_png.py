#!/usr/bin/env python3
"""Export PNG (#288): off-screen export beside a live editor.

Windowless first: DAGDA_EXPORT_ONLY=1 with an unusable SDL_VIDEODRIVER
still writes a 960x600 PNG (no video subsystem needed). Then the live
app on dummy/offscreen: focus the notes field and set the slide cursor,
invoke Export, and the file appears at 2x while focus, notes text and
the pointer shape are exactly as before — including after a failing
export (EXPORT_SCALE=-1 in a second run).
"""
import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
EXE = ".exe" if sys.platform == "win32" else ""


def run_client(client, sock, *args):
    p = subprocess.run([str(client), sock, *args], capture_output=True, text=True, timeout=10)
    return json.loads(p.stdout)


class Reader:
    def __init__(self, stream):
        self.q = queue.Queue()
        def pump():
            for raw in iter(stream.readline, b""):
                self.q.put(raw.decode("utf-8", "replace").strip())
            self.q.put(None)
        threading.Thread(target=pump, daemon=True).start()

    def until(self, pred, timeout=15):
        deadline = time.monotonic() + timeout
        seen = []
        while time.monotonic() < deadline:
            try:
                line = self.q.get(timeout=0.2)
            except queue.Empty:
                continue
            if line is None:
                break
            seen.append(line)
            if pred(line):
                return seen
        raise AssertionError(f"no matching line; saw {seen}")


def png_size(path):
    data = Path(path).read_bytes()
    assert data[:8] == bytes([137, 80, 78, 71, 13, 10, 26, 10]), "not a PNG"
    return int.from_bytes(data[16:20], "big"), int.from_bytes(data[20:24], "big")


def live_phase(app, client_bin, env, tmp, expect_status):
    tmp.mkdir(parents=True, exist_ok=True)
    sock = str(tmp / "app.sock")
    out = tmp / "live.png"
    env = dict(env, EXPORT_PNG_PATH=str(out))
    proc = subprocess.Popen([str(app), "--socket", sock, "--control-stdin"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
    reader = Reader(proc.stdout)

    def send(cmd):
        proc.stdin.write((cmd + "\n").encode())
        proc.stdin.flush()
        reader.until(lambda l: l.startswith(f"CONTROL_OK {cmd.split()[0]}"))

    def window_cursor():
        proc.stdin.write(b"window-info\n")
        proc.stdin.flush()
        lines = reader.until(lambda l: l.startswith("CONTROL_OK window-info"))
        import re as _re
        for line in lines:
            m = _re.search(r"cursor=(\S+)", line)
            if m:
                return m.group(1)
        raise AssertionError(f"no cursor in {lines}")

    def element(role):
        return run_client(client_bin, sock, "inspect", role)["elements"][0]

    try:
        reader.until(lambda l: l == f"Listening {sock}")
        b = element("notes")["bounds"]
        # Click far to the right of the notes text (but inside the
        # field): the hit position clamps the caret to the end of the
        # text on every OS. No platform-specific End key.
        send(f"click {int(b['x'] + b['width'] - 8)} {int(b['y'] + 18)}")
        send("text !")
        focus = run_client(client_bin, sock, "raw", '{"op":"focus"}')
        assert [e["role"] for e in focus["path"]] == ["notes"], focus
        # Move to chart FIRST and wait until the chart hover shape is
        # observed window-side, then record it exactly there.
        b = element("slide.chart")["bounds"]
        send(f"move {int(b['x'] + 40)} {int(b['y'] + 40)}")
        # Wait until the chart hover shape is observed, then record it.
        shape = None
        for _ in range(100):
            shape = window_cursor()
            if shape == "Move":
                break
            time.sleep(0.05)
        assert shape == "Move", f"chart hover shape never observed: {shape!r}"
        assert element("notes")["text"] == "Speaker notes!", element("notes")
        el = element("export")
        run_client(client_bin, sock, "invoke", str(el["id"]), "activate")
        status = ""
        for _ in range(100):
            status = element("status")["text"]
            if status != "Ready":
                break
            time.sleep(0.1)
        assert status == expect_status, status
        if expect_status.startswith("Exported"):
            assert out.exists() and png_size(out) == (960, 600), out
        else:
            assert not out.exists()
        focus2 = run_client(client_bin, sock, "raw", '{"op":"focus"}')
        assert [e["role"] for e in focus2["path"]] == ["notes"], focus2
        assert element("notes")["text"] == "Speaker notes!", element("notes")
        # Query the shape WITHOUT any further move (a new move would
        # re-resolve and could mask a reset by the export).
        assert window_cursor() == shape, (window_cursor(), shape)
    finally:
        proc.stdin.write(b"quit\n")
        proc.stdin.flush()
        proc.wait(timeout=10)


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    compiler = env.get("ODIN", str(ROOT / "scripts/odin.sh"))
    with tempfile.TemporaryDirectory(prefix="dagda-export-") as tmp:
        tmp = Path(tmp)
        app, client_bin = tmp / f"export-png{EXE}", tmp / f"client{EXE}"
        for package, out in (("examples/export-png", app), ("examples/dagda-client", client_bin)):
            subprocess.run([compiler, "build", package, f"-collection:dagda={ROOT}", f"-out:{out}"],
                           cwd=ROOT, check=True)
        # Windowless with an unusable video driver.
        wout = tmp / "windowless.png"
        r = subprocess.run([str(app)], env=dict(env, DAGDA_EXPORT_ONLY="1",
                                                EXPORT_PNG_PATH=str(wout),
                                                SDL_VIDEODRIVER="bogus123"),
                           capture_output=True, timeout=60)
        assert r.returncode == 0, r.stderr.decode()
        assert png_size(wout) == (960, 600)
        print("PASS windowless export with unusable video driver")

        live_phase(app, client_bin, env, tmp / "good", "Exported 960x600")
        print(f"PASS [{env['SDL_VIDEODRIVER']}] live export preserved focus/cursor/text")
        live_phase(app, client_bin, dict(env, EXPORT_SCALE="-1"), tmp / "bad", "Export failed")
        print(f"PASS [{env['SDL_VIDEODRIVER']}] failing export preserved focus/cursor/text")
    return 0


if __name__ == "__main__":
    sys.exit(main())
