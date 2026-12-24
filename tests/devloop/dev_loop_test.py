#!/usr/bin/env python3
"""Acceptance test for `dagda new` and `dagda dev` (#152).

From an empty directory outside the repository: `new` makes an app,
`dev` builds and runs it, and the test then drives the real app:

1. moves and resizes the window and types a name into the field;
2. edits GREETING in src/main.odin: the app restarts with the new text,
   in the same place and size, with the name still in the field;
3. saves a syntax error: the build fails, the running app is untouched;
4. fixes it: the app restarts again;
5. saves a build that exits during startup: the saved state is kept;
6. fixes it: the next start restores the state the last good run saved;
7. saves a change while a (deliberately slowed) build runs, with no save
   after it: the newer content is built next, for a successful build and
   for a failed one whose error is fixed while it compiles;
8. moves part of the greeting into a package nested in src/ and edits only
   that package: the app restarts with the change;
9. stays idle for a while: dev's memory does not grow;
10. Ctrl+C (SIGINT to the process group): the app saves and dev exits 0;
11. runs dev again with the app on `--driver`: `dagda list` names it by its
    manifest name and `dagda inspect --app NAME` reaches it, before and
    after a restart (the executable keeps that name in both build slots).

The project is built against a stand-in Dagda root whose `dagda/` is the
real one and whose pinned "compiler" is a wrapper that waits while a
marker file exists before running the real compiler, so a build in flight
is deterministic.

Usage: dev_loop_test.py CLI DAGDA_CLIENT [PARENT_DIR]
  CLI is a binary whose `new` and `dev` commands are `dagda new` and
  `dagda dev` (build/dagda, or build/devloop-cli from tests/devloop/cli).
POSIX only (it signals a process group); SDL_VIDEODRIVER defaults to dummy.
"""

import atexit
import json
import os
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))


LIVE_DEVS = []


def stop_live_devs():
    """On any exit, Ctrl+C every dev this test started (its process group,
    so the app too), then kill what is left: a failed run leaves nothing."""
    for p in LIVE_DEVS:
        if p.poll() is None:
            try:
                os.killpg(p.pid, signal.SIGINT)
            except ProcessLookupError:
                pass
    for p in LIVE_DEVS:
        try:
            p.wait(20)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


atexit.register(stop_live_devs)


def fail(msg):
    print(f"FAIL: {msg}", flush=True)
    sys.exit(1)


class Dev:
    def __init__(self, cli, project, sock, extra_env=None, app_args=None):
        env = dict(os.environ)
        # The project names its Dagda root (the held-compiler stand-in) in
        # dagda.json; an inherited DAGDA_ROOT would win over it.
        env.pop("DAGDA_ROOT", None)
        env.update(extra_env or {})
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        self.proc = subprocess.Popen(
            [cli, "dev", project, "--poll", "100", "--"] + (app_args or ["--control-stdin", "--socket", sock]),
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, bufsize=1, env=env, start_new_session=True)
        LIVE_DEVS.append(self.proc)
        self.lines = queue.Queue()
        self.log = []
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:
            line = line.rstrip("\n")
            self.log.append(line)
            print(f"  | {line}", flush=True)
            self.lines.put(line)
        self.lines.put(None)

    def expect(self, pred, what, timeout=120):
        deadline = time.monotonic() + timeout
        while True:
            left = deadline - time.monotonic()
            if left <= 0:
                fail(f"timed out waiting for {what}")
            try:
                line = self.lines.get(timeout=left)
            except queue.Empty:
                fail(f"timed out waiting for {what}")
            if line is None:
                fail(f"dev exited while waiting for {what}")
            if pred(line):
                return line

    def send(self, cmd, reply):
        self.proc.stdin.write(cmd + "\n")
        self.proc.stdin.flush()
        return self.expect(lambda l: l.startswith("CONTROL_OK " + reply) or l.startswith("CONTROL_ERR"), f"reply to {cmd}", 30)


def client(cli, sock, *args):
    out = subprocess.run([cli, sock, *args], capture_output=True, text=True, timeout=30)
    if out.returncode != 0:
        fail(f"dagda-client {' '.join(args)}: {out.stderr or out.stdout}")
    return json.loads(out.stdout.strip().splitlines()[-1])


class ClientError(Exception):
    pass


def element(cli, sock, role):
    out = subprocess.run([cli, sock, "inspect", role], capture_output=True, text=True, timeout=30)
    if out.returncode != 0:  # e.g. between a restart's close and the new app's socket
        raise ClientError(out.stderr or out.stdout)
    reply = json.loads(out.stdout.strip().splitlines()[-1])
    els = reply.get("elements") or []
    if len(els) != 1:
        fail(f"inspect {role}: {reply}")
    return els[0]


def wait_text(cli, sock, role, want, timeout=30):
    deadline = time.monotonic() + timeout
    got = None
    while time.monotonic() < deadline:
        if os.path.exists(sock):
            try:
                got = element(cli, sock, role)["text"]
                if got == want:
                    return
            except Exception:
                pass
        time.sleep(0.1)
    fail(f"{role} never showed {want!r} (last {got!r})")


def edit(path, old, new):
    with open(path) as f:
        src = f.read()
    if old not in src:
        fail(f"{old!r} not in {path}")
    with open(path, "w") as f:
        f.write(src.replace(old, new, 1))


def slow_root(work):
    """A Dagda root that is the real one, except that its pinned compiler,
    while $DAGDA_TEST_SLOW exists, compiles, touches $DAGDA_TEST_STARTED and
    then waits for the marker to go before reporting its result."""
    with open(os.path.join(REPO, "dagda.lock")) as f:
        lock = json.load(f)
    plat = {"linux": "linux-amd64", "darwin": "macos-arm64"}[sys.platform if sys.platform != "linux2" else "linux"]
    version = lock["platforms"][plat]["version"]
    real = os.path.join(REPO, ".tools", f"odin-{version}", "odin")
    root = os.path.join(work, "slow-dagda")
    os.makedirs(os.path.join(root, ".tools", f"odin-{version}"))
    shutil.copy(os.path.join(REPO, "dagda.lock"), root)
    # Everything but the compiler is the real checkout (dagda/, and examples/,
    # whose files sdlhost's tests #load).
    for name in os.listdir(REPO):
        if name not in (".tools", "dagda.lock", ".git", "build"):
            os.symlink(os.path.join(REPO, name), os.path.join(root, name))
    # sdlhost links the prebuilt image decoders from .tools/imgdec (#344).
    imgdec = os.path.join(REPO, ".tools", "imgdec")
    if os.path.isdir(imgdec):
        os.symlink(imgdec, os.path.join(root, ".tools", "imgdec"))
    wrapper = os.path.join(root, ".tools", f"odin-{version}", "odin")
    with open(wrapper, "w") as f:
        f.write(f"""#!/bin/sh
if [ "$1" = build ] && [ -n "$DAGDA_TEST_SLOW" ] && [ -e "$DAGDA_TEST_SLOW" ]; then
  # Compile what is on disk now, then hold the result until the test has
  # saved again: the save lands after the compiler read the sources.
  "{real}" "$@"; rc=$?
  : > "$DAGDA_TEST_STARTED"
  while [ -e "$DAGDA_TEST_SLOW" ]; do sleep 0.1; done
  exit $rc
fi
exec "{real}" "$@"
""")
    os.chmod(wrapper, 0o755)
    return root


def rss_kb(pid):
    if not os.path.exists(f"/proc/{pid}/status"):
        out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        return int(out) if out.isdigit() else None
    with open(f"/proc/{pid}/status") as f:
        for line in f:
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    return None


def change_during_build(dev, main_odin, slow, started, first, second, want_text, dc, sock, what):
    """Save `first`, wait until its build is in flight, save `second`, let the
    build finish, and expect `second` to be built without another save."""
    open(slow, "w").close()
    if os.path.exists(started):
        os.remove(started)
    first()
    deadline = time.monotonic() + 300  # the held build compiles first; slow on a loaded machine
    while not os.path.exists(started):
        if time.monotonic() > deadline:
            fail(f"{what}: the slowed build never started")
        time.sleep(0.05)
    second()   # saved while the build of `first` runs
    time.sleep(0.5)
    os.remove(slow)  # the build in flight (and later ones) now runs normally
    line = dev.expect(lambda l: "changed while" in l, f"{what}: change noticed after the build")
    wait_text(dc, sock, "loop_demo.greeting", want_text, timeout=180)
    return line


def window_info(dev):
    line = dev.send("window-info", "window-info")
    fields = dict(p.split("=", 1) for p in line.split()[2:] if "=" in p)
    return fields


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(2)
    cli = os.path.abspath(sys.argv[1])
    dc = os.path.abspath(sys.argv[2])
    # Always a new directory (inside the optional PARENT_DIR): nothing that
    # already exists is deleted.
    work = tempfile.mkdtemp(prefix="dagda-devloop-", dir=os.path.abspath(sys.argv[3]) if len(sys.argv) > 3 else None)
    os.makedirs(work, exist_ok=True)
    project = os.path.join(work, "loop-demo")
    sock = os.path.join(work, "app.sock")
    root = slow_root(work)
    slow = os.path.join(work, "slow-marker")
    started = os.path.join(work, "build-started")
    main_odin = os.path.join(project, "src", "main.odin")
    state_file = os.path.join(project, ".dagda", "dev", "state.json")

    print("== dagda new loop-demo (outside the repository)", flush=True)
    r = subprocess.run([cli, "new", project, "--dagda", root], capture_output=True, text=True)
    print(r.stdout + r.stderr, flush=True)
    if r.returncode != 0:
        fail("dagda new failed")
    for rel in ("dagda.json", "src/main.odin", "src/app_test.odin", ".github/workflows/ci.yml", "README.md"):
        if not os.path.isfile(os.path.join(project, rel)):
            fail(f"dagda new did not write {rel}")
    r = subprocess.run([cli, "new", project], capture_output=True, text=True)
    if r.returncode != 1 or "nothing was written" not in r.stderr:
        fail(f"dagda new over an existing project: exit {r.returncode} {r.stderr}")
    r = subprocess.run([cli, "new", os.path.join(work, "Bad_Name")], capture_output=True, text=True)
    if r.returncode != 2:
        fail(f"dagda new Bad_Name: exit {r.returncode}")
    r = subprocess.run([cli, "dev", "--json", "--no-such-option", project], capture_output=True, text=True, timeout=30)
    if r.returncode != 2 or json.loads(r.stdout)["error"]["code"] != "Bad_Arguments":
        fail(f"dagda dev --json with a bad option: exit {r.returncode} {r.stdout}")

    print("== dagda dev: first build and start", flush=True)
    dev = Dev(cli, project, sock, {"DAGDA_TEST_SLOW": slow, "DAGDA_TEST_STARTED": started})
    dev.expect(lambda l: "dagda dev: built in" in l and "started" in l, "first start", 300)
    dev.expect(lambda l: l == f"Listening {sock}", "app socket")
    wait_text(dc, sock, "loop_demo.greeting", "Hello, world!")

    print("== move and resize the window, type a name", flush=True)
    dev.send("move-window 140 90", "move-window")
    dev.send("resize 700x420", "resize")
    before = window_info(dev)
    print(f"window before restart: pos={before.get('pos')} win={before.get('win')} driver={before.get('driver')}", flush=True)
    field = element(dc, sock, "loop_demo.name")
    b = field["bounds"]
    dev.send(f"click {b['x'] + b['width'] / 2} {b['y'] + b['height'] / 2}", "click")
    dev.send("text Ada", "text")
    dev.send("key enter", "key")
    wait_text(dc, sock, "loop_demo.greeting", "Hello, Ada!")

    print("== edit GREETING and save: restart with the new text, same window, same name", flush=True)
    t0 = time.monotonic()
    edit(main_odin, 'GREETING :: "Hello"', 'GREETING :: "Howdy"')
    line = dev.expect(lambda l: "restarted in" in l, "restart")
    swap = float(line.rsplit("restarted in ", 1)[1].rstrip("s"))
    if swap > 5:
        fail(f"closing the old app and starting the new build took {swap}s")
    dev.expect(lambda l: l == f"Listening {sock}", "app socket after restart")
    wait_text(dc, sock, "loop_demo.greeting", "Howdy, Ada!")
    took = time.monotonic() - t0
    after = window_info(dev)
    print(f"save -> new text on screen: {took:.1f}s; window after: pos={after.get('pos')} win={after.get('win')}", flush=True)
    if after.get("win") != before.get("win"):
        fail(f"window size changed across the restart: {before.get('win')} -> {after.get('win')}")
    if before.get("pos") and after.get("pos") != before.get("pos"):
        fail(f"window position changed across the restart: {before.get('pos')} -> {after.get('pos')}")
    # took includes the build, which a loaded machine slows; the swap itself
    # ("restarted in") is checked below.
    if took > 300:
        fail(f"restart took {took:.1f}s")

    print("== save a syntax error: the build fails, the running app is untouched", flush=True)
    edit(main_odin, 'GREETING :: "Howdy"', 'GREETING :: "Oops" +')
    dev.expect(lambda l: "main.odin(" in l and "Error:" in l, "compiler diagnostic with source location")
    dev.expect(lambda l: "build failed" in l and "running app is unchanged" in l, "failed build")
    wait_text(dc, sock, "loop_demo.greeting", "Howdy, Ada!")
    if window_info(dev).get("win") != before.get("win"):
        fail("the running app changed during the failed build")

    print("== fix it: restart again", flush=True)
    edit(main_odin, 'GREETING :: "Oops" +', 'GREETING :: "Hi"')
    dev.expect(lambda l: "restarted in" in l, "restart after the fix")
    dev.expect(lambda l: l == f"Listening {sock}", "app socket after the fix")
    wait_text(dc, sock, "loop_demo.greeting", "Hi, Ada!")
    with open(state_file) as f:
        good = f.read()

    print("== a build that exits during startup keeps the saved state", flush=True)
    edit(main_odin, "\tstate := new(App)\n\tapp_init(state)\n", "\tstate := new(App)\n\tapp_init(state)\n\tif true { os.exit(4) }\n")
    dev.expect(lambda l: "exited during startup (exit 4)" in l, "startup exit")
    with open(state_file) as f:
        kept = json.load(f)
    saved_good = json.loads(good)
    # The previous app saved its state on the way out; the failed start
    # must not have replaced it.
    if kept["app_state"] == "" or kept["window"]["width"] != saved_good["window"]["width"]:
        fail(f"state after a failed startup: {kept}")
    edit(main_odin, "\tif true { os.exit(4) }\n", "")
    dev.expect(lambda l: "started" in l, "start after the startup failure")
    dev.expect(lambda l: l == f"Listening {sock}", "app socket after the startup failure")
    wait_text(dc, sock, "loop_demo.greeting", "Hi, Ada!")
    final = window_info(dev)
    if final.get("win") != before.get("win"):
        fail(f"window size not restored after the startup failure: {final.get('win')}")

    print("== a save while a build runs is built next, with no further save", flush=True)
    change_during_build(dev, main_odin, slow, started,
        lambda: edit(main_odin, 'GREETING :: "Hi"', 'GREETING :: "Mid"'),
        lambda: edit(main_odin, 'GREETING :: "Mid"', 'GREETING :: "Final"'),
        "Final, Ada!", dc, sock, "successful build")
    print("== a failed build fixed while it compiles is built next", flush=True)
    failed_line = change_during_build(dev, main_odin, slow, started,
        lambda: edit(main_odin, 'GREETING :: "Final"', 'GREETING :: "Broken" +'),
        lambda: edit(main_odin, 'GREETING :: "Broken" +', 'GREETING :: "Mended"'),
        "Mended, Ada!", dc, sock, "failed build")
    if "build failed" not in failed_line:
        fail(f"the in-flight build should have failed: {failed_line}")

    print("== an edit to an app-owned package nested in src/ restarts the app", flush=True)
    model_dir = os.path.join(project, "src", "model")
    os.makedirs(model_dir)
    with open(os.path.join(model_dir, "model.odin"), "w") as f:
        f.write('package model\n\nPUNCT :: "!"\n')
    with open(main_odin) as f:
        src = f.read()
    src = src.replace('import "core:fmt"\n', 'import "core:fmt"\nimport "model"\n', 1)
    src = src.replace('"%s, %s!", GREETING, who', '"%s, %s%s", GREETING, who, model.PUNCT', 1)
    with open(main_odin, "w") as f:
        f.write(src)
    dev.expect(lambda l: "restarted in" in l, "restart after importing the nested package")
    dev.expect(lambda l: l == f"Listening {sock}", "app socket after importing the nested package")
    wait_text(dc, sock, "loop_demo.greeting", "Mended, Ada!")
    edit(os.path.join(model_dir, "model.odin"), 'PUNCT :: "!"', 'PUNCT :: "?"')
    dev.expect(lambda l: "restarted in" in l, "restart after editing only the nested package")
    wait_text(dc, sock, "loop_demo.greeting", "Mended, Ada?")

    print("== idle: dev's memory does not grow", flush=True)
    time.sleep(3)
    r0 = rss_kb(dev.proc.pid)
    time.sleep(20)   # about 200 polls at --poll 100
    r1 = rss_kb(dev.proc.pid)
    print(f"dev RSS {r0} kB -> {r1} kB over 20 s idle", flush=True)
    if r0 is not None and r1 is not None and r1 - r0 > 256:
        fail(f"dev grew {r1 - r0} kB while idle")

    print("== Ctrl+C: the app saves and dev exits 0", flush=True)
    os.killpg(dev.proc.pid, signal.SIGINT)
    dev.expect(lambda l: "dagda dev: stopped" in l, "dev stop", 30)
    code = dev.proc.wait(timeout=30)
    if code != 0:
        fail(f"dev exited {code}")
    if os.path.exists(sock):
        fail("app socket left behind")
    with open(state_file) as f:
        st = json.load(f)
    print(f"final state file: window={st['window']} app_state={st['app_state']!r}", flush=True)
    print("== --driver: list and --app find the same app across a restart", flush=True)
    rt = os.path.join(work, "runtime")
    os.makedirs(rt, mode=0o700)
    os.chmod(rt, 0o700)
    denv = dict(os.environ, DAGDA_RUNTIME_DIR=rt)

    def dagda(*args):
        return subprocess.run([cli, *args], capture_output=True, text=True, env=denv, timeout=180)

    def listed():
        r = dagda("list", "--json")
        if r.returncode != 0:
            fail(f"dagda list failed: {r.stdout}{r.stderr}")
        return json.loads(r.stdout)["result"]["apps"]

    def app_with_text(text):
        r = dagda("wait", "--app", "loop-demo", "--wait", "120", "--role", "loop_demo.greeting", "--text-is", text, "--json")
        if r.returncode != 0:
            fail(f"dagda wait --app loop-demo --text-is {text!r}: {r.stdout}{r.stderr}")
        apps = listed()
        print(f"dagda list: {[(a['pid'], a['app']) for a in apps]}", flush=True)
        if [a["app"] for a in apps] != ["loop-demo"]:
            fail(f"expected one app named loop-demo, got {apps}")
        r = dagda("inspect", "--app", "loop-demo", "--role", "loop_demo.greeting", "--json")
        if r.returncode != 0 or text not in r.stdout:
            fail(f"dagda inspect --app loop-demo: {r.stdout}{r.stderr}")
        return apps[0]["pid"]

    dev = Dev(cli, project, None, denv, app_args=["--driver"])
    before = app_with_text("Mended, Ada?")
    edit(main_odin, 'GREETING :: "Mended"', 'GREETING :: "Again"')
    dev.expect(lambda l: "restarted in" in l, "restart with --driver", timeout=180)
    after = app_with_text("Again, Ada?")
    if after == before:
        fail("the app was not restarted (same pid)")
    os.killpg(dev.proc.pid, signal.SIGINT)
    if dev.proc.wait(60) != 0:
        fail("dev did not exit 0 after Ctrl+C (--driver run)")
    if listed():
        fail("the app's registry record is left after it exited")

    print("DEV LOOP: PASS", flush=True)


if __name__ == "__main__":
    main()
