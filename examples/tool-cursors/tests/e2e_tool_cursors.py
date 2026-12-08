#!/usr/bin/env python3
"""Tool cursors (#282): cursor transitions through the real app + driver.

On dummy/offscreen: Hand over the toolbar, Crosshair over the canvas
once the tool is armed (driver invoke), Hand for the brush, the text
I-beam over the notes field, and the host Default over the open menu —
each read back through the driver {"op":"cursor"} reply.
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


class Reader:
    def __init__(self, stream):
        self.q = queue.Queue()
        def pump():
            for raw in iter(stream.readline, b""):
                self.q.put(raw.decode("utf-8", "replace").strip())
            self.q.put(None)
        threading.Thread(target=pump, daemon=True).start()

    def until(self, pred, timeout=10):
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


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    compiler = env.get("ODIN", str(ROOT / "scripts/odin.sh"))
    with tempfile.TemporaryDirectory(prefix="dagda-cursors-") as tmp:
        tmp = Path(tmp)
        app, client_bin = tmp / "tool-cursors", tmp / "client"
        for package, out in (("examples/tool-cursors", app), ("examples/dagda-client", client_bin)):
            subprocess.run([compiler, "build", package, f"-collection:dagda={ROOT}", f"-out:{out}"],
                           cwd=ROOT, check=True)
        sock = str(tmp / "app.sock")
        proc = subprocess.Popen([str(app), "--socket", sock, "--control-stdin"],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
        reader = Reader(proc.stdout)

        def cursor():
            p = subprocess.run([str(client_bin), sock, "raw", '{"op":"cursor"}'],
                               capture_output=True, text=True, timeout=10)
            return json.loads(p.stdout)["shape"]

        def element(role):
            p = subprocess.run([str(client_bin), sock, "inspect", role],
                               capture_output=True, text=True, timeout=10)
            return json.loads(p.stdout)["elements"][0]

        def move(role):
            b = element(role)["bounds"]
            x, y = int(b["x"] + b["width"] / 2), int(b["y"] + b["height"] / 2)
            proc.stdin.write(f"move {x} {y}\n".encode())
            proc.stdin.flush()
            reader.until(lambda l: l.startswith("CONTROL_OK move"))

        def invoke(role):
            el = element(role)
            p = subprocess.run([str(client_bin), sock, "invoke", str(el["id"]), "activate"],
                               capture_output=True, text=True, timeout=10)
            assert json.loads(p.stdout)["ok"], p.stdout

        try:
            reader.until(lambda l: l == f"Listening {sock}")
            ids = {e["id"] for e in json.loads(subprocess.run(
                [str(client_bin), sock, "inspect"], capture_output=True, text=True).stdout)["elements"]}
            assert {10, 11, 20, 30, 40, 50} <= ids, ids
            move("tool.crosshair")
            assert cursor() == "hand", cursor()
            invoke("tool.crosshair")
            move("canvas")
            assert cursor() == "crosshair", cursor()
            invoke("tool.brush")
            move("canvas")
            assert cursor() == "hand", cursor()
            move("notes")
            assert cursor() == "text", cursor()
            # The open menu owns the pointer: host default again.
            proc.stdin.write(b"click 30 16\n")
            proc.stdin.flush()
            reader.until(lambda l: l.startswith("CONTROL_OK click"))
            move("canvas")
            assert cursor() == "default", cursor()
            print(f"PASS [{env['SDL_VIDEODRIVER']}] hand -> crosshair -> hand -> text -> menu default")
        finally:
            proc.stdin.write(b"quit\n")
            proc.stdin.flush()
            proc.wait(timeout=10)
    return 0


if __name__ == "__main__":
    sys.exit(main())
