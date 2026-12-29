#!/usr/bin/env python3
"""Time what an agent does to a running counter app: read the value, press the
button and see the new value, and read the whole UI. Emit one JSON record per line.

    python3 benchmarks/desktop-compare/agent.py --dagda "dist/Dagda Counter.app" \\
        --electron "path/Electron Counter.app" --samples 5 --iterations 200

Each app is launched as a person would launch it, with its automation switched
on, and driven over one persistent connection from this process:

- Dagda through its driver socket (`--socket`), newline-delimited JSON:
  `inspect` by role, then `invoke` on the button, the same handler a click runs.
- Electron through the Chrome DevTools Protocol (`--remote-debugging-port`), the
  connection agent tools such as Playwright use. Two ways to press:
  `script` calls the button's click() in the page, the shortest path to the
  same handler; `input` looks up the button's position and dispatches a mouse
  press and release, as Playwright's click does.

Each press is followed by reads until the value has changed, so a round trip
ends when the agent has seen its effect. Tauri is not included: WKWebView on
macOS has no remote automation protocol, and Tauri's WebDriver support does
not cover macOS.
"""
import argparse
import base64
from datetime import datetime, timezone
import http.client
import json
import os
from pathlib import Path
import platform
import re
import plistlib
import socket
import statistics
import struct
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CDP_PORT = 9333


def emit(out, **record):
    out.write(json.dumps(record, separators=(",", ":")) + "\n")
    out.flush()


def executable(bundle):
    info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    return os.path.realpath(bundle / "Contents/MacOS" / info["CFBundleExecutable"])


def pid_of(exe):
    # The command line carries the automation switch after the executable.
    pattern = "^" + re.escape(exe) + "( |$)"
    out = subprocess.run(["pgrep", "-f", pattern], capture_output=True, text=True).stdout.split()
    return int(out[0]) if out else None


def stop(probe, pid):
    subprocess.run([str(probe), "stop", str(pid)], capture_output=True, text=True, check=True)


class Driver:
    """One persistent connection to a Dagda driver socket."""

    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(10)
        self.sock.connect(path)
        self.file = self.sock.makefile("rb")
        self.bytes_in = 0

    def call(self, request):
        self.sock.sendall((json.dumps(request) + "\n").encode())
        line = self.file.readline()
        self.bytes_in = len(line)
        reply = json.loads(line)
        if not reply.get("ok"):
            raise RuntimeError(f"driver {request}: {reply}")
        return reply

    def read(self):
        return self.call({"op": "inspect", "role": "counter.value"})["elements"][0]["text"]

    def press(self, mode):
        self.call({"op": "invoke", "id": 2, "action": "activate"})

    def tree(self):
        self.call({"op": "inspect"})
        return self.bytes_in

    def close(self):
        self.sock.close()


class CDP:
    """One persistent websocket to the page target, no third-party modules."""

    def __init__(self, port):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        conn.request("GET", "/json/list")
        targets = json.loads(conn.getresponse().read())
        page = next(t for t in targets if t["type"] == "page")
        url = page["webSocketDebuggerUrl"]
        path = url.split(f":{port}", 1)[1]
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=10)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\n"
                           f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n"
                           "Sec-WebSocket-Version: 13\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise RuntimeError("websocket handshake closed")
            head += chunk
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise RuntimeError(f"websocket handshake: {head[:200]!r}")
        self.buf = head.split(b"\r\n\r\n", 1)[1]
        self.next_id = 0
        self.bytes_in = 0
        self.rect = None

    def _recv_exact(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise RuntimeError("websocket closed")
            self.buf += chunk
        data, self.buf = self.buf[:n], self.buf[n:]
        return data

    def _recv_message(self):
        message = b""
        while True:
            b0, b1 = self._recv_exact(2)
            n = b1 & 0x7F
            if n == 126:
                n = struct.unpack(">H", self._recv_exact(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self._recv_exact(8))[0]
            payload = self._recv_exact(n)
            if b0 & 0x0F in (0x1, 0x0):
                message += payload
                if b0 & 0x80:
                    return message
            # Ping, pong and close frames are not expected from DevTools here.

    def call(self, method, **params):
        self.next_id += 1
        payload = json.dumps({"id": self.next_id, "method": method, "params": params}).encode()
        mask = os.urandom(4)
        n = len(payload)
        header = bytes([0x81]) + (bytes([0x80 | n]) if n < 126 else
                                  bytes([0x80 | 126]) + struct.pack(">H", n) if n < 65536 else
                                  bytes([0x80 | 127]) + struct.pack(">Q", n))
        self.sock.sendall(header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))
        while True:
            raw = self._recv_message()
            reply = json.loads(raw)
            if reply.get("id") == self.next_id:
                self.bytes_in = len(raw)
                if "error" in reply:
                    raise RuntimeError(f"{method}: {reply['error']}")
                return reply["result"]

    def eval(self, expression):
        return self.call("Runtime.evaluate", expression=expression, returnByValue=True)["result"].get("value")

    def read(self):
        return self.eval("document.getElementById('value').textContent")

    def press(self, mode):
        if mode == "script":
            self.eval("document.getElementById('increment').click()")
            return
        # Locate, then press and release at the centre, as Playwright's click does.
        r = self.eval("(() => { const b = document.getElementById('increment').getBoundingClientRect();"
                      " return [b.x + b.width / 2, b.y + b.height / 2]; })()")
        for kind in ("mousePressed", "mouseReleased"):
            self.call("Input.dispatchMouseEvent", type=kind, x=r[0], y=r[1], button="left", clickCount=1)

    def tree(self):
        self.call("Accessibility.getFullAXTree")
        return self.bytes_in

    def close(self):
        self.sock.close()


class MacLauncher:
    """Apps are .app bundles: open -n, then find the process; probe.swift stops it."""

    def __init__(self, build_dir):
        build_dir.mkdir(parents=True, exist_ok=True)
        self.probe = build_dir / "desktop-compare-probe"
        subprocess.run(["swiftc", "-O", str(HERE / "probe.swift"), "-o", str(self.probe)], check=True)

    def check(self, bundle):
        return (bundle / "Contents/Info.plist").is_file()

    def start(self, bundle, args):
        exe = executable(bundle)
        if pid_of(exe):
            raise RuntimeError(f"{exe} is already running")
        subprocess.run(["open", "-n", str(bundle), "--args", *args], check=True)
        return exe

    def pid(self, handle):
        return pid_of(handle)

    def stop(self, handle, pid):
        if pid is not None:
            stop(self.probe, pid)

    def host(self):
        return dict(macos=platform.mac_ver()[0])

    def close(self):
        pass


class LinuxLauncher:
    """Apps are executables, each in its own scope in a private headless sway."""

    def __init__(self, build_dir):
        import linux_probe
        self.lp = linux_probe
        self.sway = linux_probe.Sway()

    def check(self, exe):
        return exe.is_file() and os.access(exe, os.X_OK)

    def start(self, exe, args):
        return self.lp.App(self.sway, exe, args=args)

    def pid(self, handle):
        return handle.pid if handle.pids() else None

    def stop(self, handle, pid):
        handle.stop()

    def host(self):
        return self.lp.host(self.sway)

    def close(self):
        self.sway.close()


def connect(launcher, kind, bundle, timeout):
    """Launch and return (client, pid, seconds until the first successful read)."""
    tmp = None
    start = time.perf_counter()
    if kind == "dagda":
        tmp = tempfile.mkdtemp(prefix="dagda-agent.")
        path = os.path.join(tmp, "app.sock")
        handle = launcher.start(bundle, ["--socket", path])
    else:
        handle = launcher.start(bundle, [f"--remote-debugging-port={CDP_PORT}"])
    client = None
    while time.perf_counter() - start < timeout:
        try:
            client = Driver(path) if kind == "dagda" else CDP(CDP_PORT)
            value = client.read()
            if value is not None:
                break
        except (OSError, RuntimeError, StopIteration, json.JSONDecodeError, KeyError, IndexError):
            if client:
                client.close()
            client = None
        time.sleep(0.005)
    ready = time.perf_counter() - start
    pid = launcher.pid(handle)
    if client is None or pid is None:
        launcher.stop(handle, pid)
        raise RuntimeError(f"{bundle}: no answer within {timeout} s (pid {pid})")
    return client, (handle, pid), ready, tmp


def timed(fn, n):
    out = []
    for _ in range(n):
        t = time.perf_counter()
        fn()
        out.append(time.perf_counter() - t)
    return out


def round_trip(client, mode):
    before = client.read()
    client.press(mode)
    reads = 1
    while True:
        value = client.read()
        if value != before:
            return reads
        reads += 1
        if reads > 1000:
            raise RuntimeError(f"value stayed {before} after a press")


def sample(launcher, label, kind, mode, bundle, iterations, timeout):
    client, (handle, pid), ready, tmp = connect(launcher, kind, bundle, timeout)
    try:
        for _ in range(10):
            round_trip(client, mode)
        reads = timed(client.read, iterations)
        extra_reads = []
        trips = timed(lambda: extra_reads.append(round_trip(client, mode)), iterations)
        tree_bytes = client.tree()
        trees = timed(client.tree, max(iterations // 10, 5))
        final = client.read()
    finally:
        client.close()
        launcher.stop(handle, pid)
        if tmp:
            for name in os.listdir(tmp):
                os.unlink(os.path.join(tmp, name))
            os.rmdir(tmp)
    ms = lambda xs: dict(median=round(statistics.median(xs) * 1000, 3),
                         p95=round(sorted(xs)[int(len(xs) * 0.95) - 1] * 1000, 3))
    return dict(app=label, protocol="driver" if kind == "dagda" else "cdp", press=mode,
                ready_s=round(ready, 4), read_ms=ms(reads), round_trip_ms=ms(trips),
                reads_after_press=statistics.mean(extra_reads), tree_ms=ms(trees), tree_bytes=tree_bytes,
                final_value=final)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dagda", action="append", default=[], metavar="[LABEL=]PATH.app",
                        help="an examples/counter bundle (Linux: executable); repeat with labels to compare builds")
    parser.add_argument("--electron", type=Path, help="the apps/electron bundle (Linux: executable)")
    parser.add_argument("--samples", type=int, default=5)
    parser.add_argument("--iterations", type=int, default=200)
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--settle", type=float, default=2.0)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build")
    args = parser.parse_args()
    linux = sys.platform.startswith("linux")
    if sys.platform != "darwin" and not linux:
        parser.error("this harness drives macOS app bundles or Linux executables")
    runs = []
    for spec in args.dagda:
        label, _, path = spec.rpartition("=") if "=" in spec else ("dagda", "", spec)
        runs.append((label, "dagda", "invoke", Path(path).resolve()))
    if args.electron:
        runs.append(("electron-script", "electron", "script", args.electron.resolve()))
        runs.append(("electron-input", "electron", "input", args.electron.resolve()))
    if not runs:
        parser.error("pass --dagda and/or --electron")

    launcher = (LinuxLauncher if linux else MacLauncher)(args.build_dir)
    try:
        for _, _, _, bundle in runs:
            if not launcher.check(bundle):
                parser.error(f"{bundle}: expected " + ("an executable" if linux else "an .app bundle"))
        drive(args, runs, launcher)
    finally:
        launcher.close()


def drive(args, runs, launcher):
    out = sys.stdout
    rev = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    emit(out, type="start", time=datetime.now(timezone.utc).isoformat(), dagda_revision=rev,
         host=launcher.host(), iterations=args.iterations, samples=args.samples)
    records = []
    for i in range(args.samples):
        order = runs[i % len(runs):] + runs[: i % len(runs)]
        for label, kind, mode, bundle in order:
            r = sample(launcher, label, kind, mode, bundle, args.iterations, args.timeout)
            r.update(type="sample", index=i)
            emit(out, **r)
            records.append(r)
            time.sleep(args.settle)
    emit(out, type="end", time=datetime.now(timezone.utc).isoformat())

    print("\nMedians over samples of each sample's median, in ms (ready in ms from open)", file=sys.stderr)
    print(f"{'app':<16} {'ready':>8} {'read':>8} {'press+see':>10} {'p95':>8} {'tree':>8} {'tree KB':>8}", file=sys.stderr)
    for label, *_ in runs:
        rs = [r for r in records if r["app"] == label]
        med = lambda f: statistics.median(f(r) for r in rs)
        print(f"{label:<16} {med(lambda r: r['ready_s']) * 1000:>8.0f} {med(lambda r: r['read_ms']['median']):>8.2f}"
              f" {med(lambda r: r['round_trip_ms']['median']):>10.2f} {med(lambda r: r['round_trip_ms']['p95']):>8.2f}"
              f" {med(lambda r: r['tree_ms']['median']):>8.2f} {med(lambda r: r['tree_bytes']) / 1024:>8.1f}",
              file=sys.stderr)


if __name__ == "__main__":
    main()
