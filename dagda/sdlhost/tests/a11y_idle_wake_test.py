#!/usr/bin/env python3
"""An idle Linux app with the accessibility bus connected sleeps, and wakes for it.

The AT-SPI adapter used to make the host loop poll the bus every 16 ms
whenever it was connected, which is whenever a desktop runs the AT-SPI
bus, so an idle window woke about 60 times a second. Now the driver waker
also waits on the bus socket. This starts the counter (no driver socket)
in an isolated dbus-run-session with its own at-spi2-registryd, and checks:

- idle: the loop waits fewer than IDLE_LIMIT times in IDLE_S seconds
  (a 16 ms poll waits about 190 times). A small LD_PRELOAD shim counts
  the loop's SDL_WaitEventTimeout calls; thread wakeups would not do,
  since SDL's dummy driver polls inside that call;
- awake for the bus: AT-SPI calls into the app are each answered within
  CALL_LIMIT_S, with a median under CALL_MEDIAN_S (a loop that slept
  through them would answer after its whole idle wait).

    python3 dagda/sdlhost/tests/a11y_idle_wake_test.py

Linux only. Needs dbus-run-session, at-spi2-registryd, python3-gi and a C
compiler (cc) for the shim.
"""
import os
import random
import runpy
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
A11Y = runpy.run_path(str(ROOT / "examples/accessibility/tests/acceptance_test.py"))

IDLE_S = 3.0
IDLE_LIMIT = 40
CALLS = 20
CALL_LIMIT_S = 0.25
CALL_MEDIAN_S = 0.05


# Appends one byte to $WAIT_COUNT_FILE per SDL_WaitEventTimeout call.
SHIM_C = r"""
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>
bool SDL_WaitEventTimeout(void *ev, int32_t ms) {
    static bool (*real)(void *, int32_t);
    static int fd = -2;
    if (!real) real = (bool (*)(void *, int32_t))dlsym(RTLD_NEXT, "SDL_WaitEventTimeout");
    if (fd == -2) {
        const char *p = getenv("WAIT_COUNT_FILE");
        fd = p ? open(p, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600) : -1;
    }
    if (fd >= 0) (void)!write(fd, "w", 1);
    return real(ev, ms);
}
"""


def build_shim(tmp):
    src, out = Path(tmp) / "wait_count.c", Path(tmp) / "wait_count.so"
    src.write_text(SHIM_C)
    subprocess.run(["cc", "-shared", "-fPIC", "-O2", "-o", str(out), str(src), "-ldl"], check=True)
    return out


def worker(bin_path, shim):
    from gi.repository import Gio, GLib

    reg = subprocess.Popen([A11Y["find_registryd"](), "--dbus-name=org.a11y.atspi.Registry"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    reg_err = A11Y["start_stderr_collector"](reg.stderr)
    proc = None
    try:
        A11Y["wait_for_registry"](reg, reg_err, timeout=8.0)
        bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)

        def call(name, path, iface, method, args, reply):
            return bus.call_sync(name, path, iface, method, args, GLib.VariantType(reply),
                                 Gio.DBusCallFlags.NONE, 5000, None).unpack()

        count_file = Path(tempfile.mkdtemp(prefix="dagda-a11y-waits-")) / "waits"
        env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy", DAGDA_CARET_BLINK="0",
                   LD_PRELOAD=str(shim), WAIT_COUNT_FILE=str(count_file))
        waits = lambda: count_file.stat().st_size if count_file.exists() else 0
        env.pop("NO_AT_BRIDGE", None)
        proc = subprocess.Popen([str(bin_path)], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        err = A11Y["start_stderr_collector"](proc.stderr)

        # The app appears among the registry's children once its adapter is up.
        app = None
        deadline = time.monotonic() + 15
        while app is None and time.monotonic() < deadline:
            if proc.poll() is not None:
                raise AssertionError(f"counter exited {proc.returncode}: {err}")
            (children,) = call("org.a11y.atspi.Registry", "/org/a11y/atspi/accessible/root",
                               "org.a11y.atspi.Accessible", "GetChildren", None, "(a(so))")
            app = next(iter(children), None)
            time.sleep(0.1)
        if app is None:
            raise AssertionError(f"counter never registered on the AT-SPI bus: {err}")
        name, path = app

        def get_name():
            t = time.monotonic()
            (value,) = call(name, path, "org.freedesktop.DBus.Properties", "Get",
                            GLib.Variant("(ss)", ("org.a11y.atspi.Accessible", "Name")), "(v)")
            return value, time.monotonic() - t

        app_name, _ = get_name()
        print(f"[a11y-idle] counter registered as {name} {path} ({app_name!r})")

        time.sleep(2.0)  # let the first frames and the registration settle
        if waits() == 0:
            raise AssertionError("the wait-count shim saw no SDL_WaitEventTimeout calls; is SDL linked dynamically?")
        before = waits()
        time.sleep(IDLE_S)
        woke = waits() - before
        print(f"[a11y-idle] the loop waited {woke} times in {IDLE_S:.0f} s idle")
        if woke >= IDLE_LIMIT:
            raise AssertionError(f"the idle loop waited {woke} times in {IDLE_S} s, want under {IDLE_LIMIT};"
                                 " it is polling the accessibility bus")

        times = []
        for _ in range(CALLS):
            time.sleep(random.uniform(0.05, 0.3))
            times.append(get_name()[1])
        median = statistics.median(times)
        print(f"[a11y-idle] {CALLS} AT-SPI calls while idle: median {median * 1000:.1f} ms,"
              f" max {max(times) * 1000:.1f} ms")
        if max(times) > CALL_LIMIT_S or median > CALL_MEDIAN_S:
            raise AssertionError(f"AT-SPI calls took median {median * 1000:.1f} ms, max {max(times) * 1000:.1f} ms;"
                                 f" want every call under {CALL_LIMIT_S * 1000:.0f} ms and the median under"
                                 f" {CALL_MEDIAN_S * 1000:.0f} ms: the bus did not wake the idle loop")

        proc.terminate()
        code = proc.wait(timeout=10)
        if code != 0:
            raise AssertionError(f"counter exit code {code}, want 0: {err}")
    finally:
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.wait()
        reg.terminate()
        try:
            reg.wait(timeout=5)
        except subprocess.TimeoutExpired:
            reg.kill()


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "--worker":
        worker(Path(sys.argv[2]), Path(sys.argv[3]))
        return 0
    if not sys.platform.startswith("linux"):
        print("[a11y-idle] skipped: the AT-SPI adapter is Linux only")
        return 0
    with tempfile.TemporaryDirectory(prefix="dagda-a11y-idle-") as tmp:
        bin_path = Path(tmp) / "counter"
        subprocess.run([ODIN, "build", str(ROOT / "examples" / "counter"), f"-collection:dagda={ROOT}",
                        f"-out:{bin_path}"], cwd=ROOT, check=True)
        shim = build_shim(tmp)
        subprocess.run(["dbus-run-session", "--", "bash", "-c",
                        'export AT_SPI_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS"; exec "$@"', "runner",
                        sys.executable, str(Path(__file__).resolve()), "--worker", str(bin_path), str(shim)],
                       check=True, cwd=ROOT, timeout=120)
    print("[a11y-idle] PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
