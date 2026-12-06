#!/usr/bin/env python3
"""One `dagda dev` per project (#152).

Uses a stand-in Dagda root whose pinned "compiler" writes a tiny shell app
(it runs until dev asks it to stop), so no real build is needed:

1. dev on project A starts its app;
2. a second dev on A exits 1 with a clear message, before touching A's
   state, and A's first dev and app are untouched;
3. dev on project B runs at the same time;
4. after A's dev exits on Ctrl+C, a new dev on A starts;
5. after that dev is killed (a crash), a new dev on A starts again.

6. --json: `new` returns the created files, `--json new` on an existing
   project and `dev --json` without a project or with A already running
   return one structured error; `dev --json -- --json` passes --json to the
   app, keeps stdout for the result alone and returns it after Ctrl+C.

    python3 tests/devloop/dev_owner_test.py DAGDA_CLI [PARENT_DIR]

Everything is made in a new temporary directory (inside PARENT_DIR if
given), which is removed afterwards; nothing that already exists is deleted.
POSIX only (process groups and a shell-script compiler).
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

FAKE_ODIN = r'''#!/bin/sh
[ "$1" = build ] || exit 0
for a in "$@"; do case "$a" in -out:*) out="${a#-out:}";; esac; done
cat > "$out" <<'APP'
#!/bin/sh
echo "fake app $$ started: $*"
echo "fake app stdout line"
while [ ! -e "$DAGDA_DEV_STOP" ]; do sleep 0.1; done
echo "fake app $$ stopping"
APP
chmod +x "$out"
'''


def fail(msg):
    print(f"FAIL: {msg}", flush=True)
    sys.exit(1)


def fake_root(work):
    with open(os.path.join(REPO, "dagda.lock")) as f:
        lock = json.load(f)
    plat = "macos-arm64" if sys.platform == "darwin" else "linux-amd64"
    ver = lock["platforms"][plat]["version"]
    root = os.path.join(work, "fake-dagda")
    os.makedirs(os.path.join(root, ".tools", f"odin-{ver}"))
    os.makedirs(os.path.join(root, "dagda", "sdlhost"))
    shutil.copy(os.path.join(REPO, "dagda.lock"), root)
    odin = os.path.join(root, ".tools", f"odin-{ver}", "odin")
    with open(odin, "w") as f:
        f.write(FAKE_ODIN)
    os.chmod(odin, 0o755)
    return root


# The projects name the fake root in dagda.json; an inherited DAGDA_ROOT
# would win over it.
os.environ.pop("DAGDA_ROOT", None)


def start(cli, project, log):
    return subprocess.Popen([cli, "dev", project, "--poll", "50"], stdout=log, stderr=subprocess.STDOUT,
                            stdin=subprocess.DEVNULL, start_new_session=True)


def wait_for(path, text, timeout=30):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        with open(path) as f:
            if text in f.read():
                return
        time.sleep(0.05)
    with open(path) as f:
        fail(f"{text!r} never appeared in {path}:\n{f.read()}")


def app_pids(project):
    r = subprocess.run(["pgrep", "-f", os.path.join(project, ".dagda", "dev", "slot-")], capture_output=True, text=True)
    return sorted(int(p) for p in r.stdout.split())


def main():
    if len(sys.argv) not in (2, 3):
        print(__doc__)
        return 2
    cli = os.path.abspath(sys.argv[1])
    parent = os.path.abspath(sys.argv[2]) if len(sys.argv) == 3 else None
    with tempfile.TemporaryDirectory(prefix="dagda-owner-", dir=parent) as work:
        return run(cli, work)


def envelope(r, ok, command):
    lines = r.stdout.splitlines()
    if len(lines) != 1:
        fail(f"expected one JSON line on stdout, got {r.stdout!r}")
    doc = json.loads(lines[0])
    if doc.get("ok") is not ok or doc.get("command") != command:
        fail(f"unexpected envelope {doc}")
    return doc


def json_checks(cli, work, root, a):
    print("== --json", flush=True)
    c = os.path.join(work, "proj-c")
    r = subprocess.run([cli, "new", "--json", c, "--dagda", root], capture_output=True, text=True, timeout=30)
    doc = envelope(r, True, "new")
    if r.returncode != 0 or doc["result"]["name"] != "proj-c" or "src/main.odin" not in doc["result"]["files"]:
        fail(f"new --json: {r.returncode} {doc}")
    r = subprocess.run([cli, "--json", "new", c, "--dagda", root], capture_output=True, text=True, timeout=30)
    doc = envelope(r, False, "new")
    if r.returncode != 1 or doc["error"]["code"] != "Project_Exists":
        fail(f"--json new on an existing project: {r.returncode} {doc}")
    r = subprocess.run([cli, "new", "--json", os.path.join(work, "Bad_Name")], capture_output=True, text=True, timeout=30)
    doc = envelope(r, False, "new")
    if r.returncode != 2 or doc["error"]["code"] != "Bad_Arguments":
        fail(f"new --json with a bad name: {r.returncode} {doc}")
    empty = os.path.join(work, "empty")
    os.makedirs(empty)
    r = subprocess.run([cli, "dev", "--json", empty], capture_output=True, text=True, timeout=30)
    doc = envelope(r, False, "dev")
    if r.returncode != 1 or doc["error"]["code"] != "No_Project":
        fail(f"dev --json without a project: {r.returncode} {doc}")
    r = subprocess.run([cli, "--json", "dev", a], capture_output=True, text=True, timeout=30)
    doc = envelope(r, False, "dev")
    if r.returncode != 1 or doc["error"]["code"] != "Already_Running":
        fail(f"--json dev while A runs: {r.returncode} {doc}")
    out, err = os.path.join(work, "c.out"), os.path.join(work, "c.err")
    with open(out, "w") as fo, open(err, "w") as fe:
        d = subprocess.Popen([cli, "--json", "dev", c, "--poll", "50", "--", "--json", "x y"], stdout=fo, stderr=fe,
                             stdin=subprocess.DEVNULL, start_new_session=True)
    try:
        wait_for(err, "fake app")
        wait_for(err, "started: --json x y")
        os.killpg(d.pid, signal.SIGINT)
        code = d.wait(30)
    finally:
        if d.poll() is None:
            os.killpg(d.pid, signal.SIGKILL)
    with open(out) as f:
        r = subprocess.CompletedProcess([], code, f.read(), "")
    doc = envelope(r, True, "dev")
    res = doc["result"]
    if code != 0 or res["stopped"] != "interrupt" or res["builds"] != 1 or res["starts"] != 1 or not res["fingerprint"].startswith("fnv1a64:"):
        fail(f"dev --json result: exit {code} {doc}")
    with open(err) as f:
        if "fake app stdout line" not in f.read():
            fail("the app's stdout did not go to stderr under --json")


def run(cli, work):
    root = fake_root(work)
    a = os.path.join(work, "proj-a")
    b = os.path.join(work, "proj-b")
    for p in (a, b):
        subprocess.run([cli, "new", p, "--dagda", root], check=True, stdout=subprocess.DEVNULL)
    procs = []
    try:
        print("== dev on A", flush=True)
        log1 = os.path.join(work, "a1.log")
        d1 = start(cli, a, open(log1, "w"))
        procs.append(d1)
        wait_for(log1, "fake app")
        first_apps = app_pids(a)
        if len(first_apps) != 1:
            fail(f"expected one app for A, got {first_apps}")
        state_before = os.listdir(os.path.join(a, ".dagda", "dev"))

        print("== a second dev on A is refused", flush=True)
        r = subprocess.run([cli, "dev", a], capture_output=True, text=True, timeout=30)
        print(r.stdout + r.stderr, end="", flush=True)
        if r.returncode != 1 or f"pid {d1.pid}" not in r.stdout + r.stderr:
            fail(f"second dev: exit {r.returncode}, expected 1 naming pid {d1.pid}")
        if d1.poll() is not None or app_pids(a) != first_apps:
            fail("the first dev or its app was disturbed")
        if sorted(os.listdir(os.path.join(a, ".dagda", "dev"))) != sorted(state_before):
            fail("the refused dev touched A's dev directory")

        print("== dev on B runs alongside", flush=True)
        logb = os.path.join(work, "b.log")
        db = start(cli, b, open(logb, "w"))
        procs.append(db)
        wait_for(logb, "fake app")

        print("== after Ctrl+C, A can be run again", flush=True)
        os.killpg(d1.pid, signal.SIGINT)
        if d1.wait(30) != 0:
            fail("A's dev did not exit 0")
        log2 = os.path.join(work, "a2.log")
        d2 = start(cli, a, open(log2, "w"))
        procs.append(d2)
        wait_for(log2, "fake app")

        print("== after a crash (SIGKILL), A can be run again", flush=True)
        os.kill(d2.pid, signal.SIGKILL)
        d2.wait(10)
        for pid in app_pids(a):  # the crashed dev's orphaned app
            os.kill(pid, signal.SIGTERM)
        log3 = os.path.join(work, "a3.log")
        d3 = start(cli, a, open(log3, "w"))
        procs.append(d3)
        wait_for(log3, "fake app")
        if db.poll() is not None:
            fail("B's dev stopped")
        json_checks(cli, work, root, a)
    finally:
        for p in procs:
            if p.poll() is None:
                os.killpg(p.pid, signal.SIGINT)
        for p in procs:
            try:
                p.wait(15)
            except subprocess.TimeoutExpired:
                os.killpg(p.pid, signal.SIGKILL)
    print("DEV OWNER: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
