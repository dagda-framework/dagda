#!/usr/bin/env python3
"""Runs the example input scripts (issue #147) and a deliberate failure.

    python3 tests/scripts/run_scripts.py [--only counter,menu-bar] [evidence-dir]

Each app is built once and run as `app --script steps.json --trace run.jsonl`.
The app plays the steps itself and exits 0 when all pass, so this file only
builds, runs and checks the trace's shape. Then:

- it breaks one expectation on purpose (counter) and one driver edit
  (box-edit: a base revision made stale by the user's own IME commit) and
  checks that the failure names the step and the trace line that records it,
  and that the records before it explain the failure;
- it traces a live, unscripted box-edit session driven by --control-stdin
  and the driver socket together (not on Windows), and checks provenance,
  origins, causes, revisions, the IME callback order and redaction;
- a script with an unknown verb is refused before the window opens.

It also plays the portable tests (issue #166: `*.dtest`, the short language
compiled to the same steps) for counter, menu-bar, paragraph-interleaving and
file-shortcuts (file dialogs answered through the driver),
breaks one paragraph-interleaving expectation on purpose and checks that the
failure names the file, line and test, the expected and actual values, and a
PNG capture of the window; and checks that a compile error names its line.

SDL_VIDEODRIVER chooses the backend (dummy by default). Traces and snapshots
are kept in the evidence directory; binaries go in a temporary directory.
"""

import argparse
import json
import os
import subprocess
import sys
import re
import shutil
import socket
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
EXE = ".exe" if os.name == "nt" else ""

# app -> (build defines, scripts). undo-chord checks the Ctrl+Z label, so it
# is not run on macOS (Cmd+Z there).
APPS = {
    "counter": ([], ["examples/counter/tests/scripts/counter.json"]),
    "menu-bar": (["-define:MENUS=true"], [
        "examples/menu-bar/tests/scripts/escape.json",
        "examples/menu-bar/tests/scripts/typing-while-open.json",
        "examples/menu-bar/tests/scripts/down-enter.json",
    ]),
    "undo-chord": ([], ["examples/undo-chord/tests/scripts/undo-chord.json"]),
    "box-edit": ([], ["examples/box-edit/tests/scripts/box-edit.json"]),
    "file-shortcuts": ([], ["examples/file-shortcuts/tests/scripts/open-dialog.json"]),
    "paragraph-interleaving": ([], []),
    "stable-ids": ([], ["tests/scripts/stable-ids/stable-ids.json"]),
    # The in-window inspector (#184) in a development build of the same app.
    "paragraph-inspector": (["-define:DAGDA_INSPECTOR=true", "-define:DAGDA_SOURCE_LOCATIONS=true"],
                            ["examples/paragraph-interleaving/tests/inspector/inspector.json"]),
}


def check(name: str, ok: bool, detail="") -> None:
    print(f"{'PASS' if ok else 'FAIL'} {name}" + (f": {detail}" if detail and not ok else ""))
    if not ok:
        raise SystemExit(1)


# Portable tests (#166): one authored file per app, the same on every host.
PORTABLE = {
    "counter": "examples/counter/tests/portable/counter.dtest",
    "menu-bar": "examples/menu-bar/tests/portable/menu-bar.dtest",
    "paragraph-interleaving": "examples/paragraph-interleaving/tests/portable/paragraph-interleaving.dtest",
    "stable-ids": "tests/scripts/stable-ids/stable-ids.dtest",
    "file-shortcuts": "examples/file-shortcuts/tests/portable/file-dialogs.dtest",
}
# Apps that are not examples.
APP_DIR = {"stable-ids": "tests/scripts/stable-ids", "paragraph-inspector": "examples/paragraph-interleaving"}
# Extra arguments an app is started with (as its e2e test starts it).
APP_ARGS = {"paragraph-interleaving": ["--size", "640x400"], "paragraph-inspector": ["--size", "640x400"]}


def declaration_site(source: Path, marker: str) -> tuple[int, int]:
    """The 1-based line and column of the one line in source containing
    marker, at marker: where #caller_location puts a call that starts there."""
    found = [(n, line.index(marker) + 1) for n, line in enumerate(source.read_text(encoding="utf-8").splitlines(), 1) if marker in line]
    assert len(found) == 1, (source, marker, found)
    return found[0]


def render_script(script: Path, tmp: Path) -> Path:
    """Fills in @FIELD_LINE@ and @FIELD_COLUMN@ from the paragraph fields'
    actual declaration, so the inspector script follows edits to main.odin."""
    text = script.read_text(encoding="utf-8")
    if "@FIELD_" not in text:
        return script
    line, column = declaration_site(ROOT / "examples/paragraph-interleaving/main.odin",
                                    "dagda.annotate_canvas_element({info = {id = id, role = roles[i]}")
    for name, value in (("FIELD_LINE", line), ("FIELD_COLUMN", column)):
        text = text.replace(f'"@{name}@"', str(value)).replace(f"@{name}@", str(value))
    out = tmp / script.name
    out.write_text(text, encoding="utf-8")
    return out


def play(app: Path, script: Path, trace: Path, timeout=60) -> subprocess.CompletedProcess:
    """Plays script with the app's cwd in a fresh directory beside the trace,
    so relative snap/tree checkpoints land in the evidence directory and
    never depend on (or write into) the checkout."""
    cwd = trace.with_suffix("")
    shutil.rmtree(cwd, ignore_errors=True)
    cwd.mkdir(parents=True)
    return subprocess.run([str(app), *APP_ARGS.get(app.stem, []), "--script", str(script.resolve()), "--trace", str(trace)],
                          capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=timeout, cwd=cwd)


def stable_ids(app: Path, out: Path, tmp: Path) -> None:
    """Object IDs are exact over the whole u64 range: adjacent IDs above 2^53
    (one f64), around 2^63 (the end of i64), and the host's generated menu
    title (max(u64)-1) in the same frame as the app's own IDs, in steps,
    results, driver requests and callbacks."""
    low_value, low_button, top = 9007199254740992, 9007199254740993, 9223372036854775807
    big_value, big_button, ping, title = 2**63, 2**63 + 1, 2**63 + 2, 2**64 - 2
    records = read_trace(out / "stable-ids-portable.jsonl")  # played above
    first = steps_of(records)[0]
    check("stable IDs: the trace records the exact ID the role resolved to", first.get("id") == low_button, first)
    handled = [r["id"] for r in records if r["event"] == "callback" and r["callback"] == "handle"]
    check("stable IDs: every action reached the intended element, never a neighbour",
          set(handled) == {low_button, top, big_button, ping} and low_value not in handled and big_value not in handled, handled)
    clicked = [r for r in steps_of(records) if r["verb"] == "click" and r.get("id") == title]
    step_args = [r["arg"] for r in records if r["event"] == "step"]
    requests = [r["request"]["id"] for r in records if r["event"] == "driver_request"]
    check("stable IDs: the generated menu title is tapped by its literal ID and traced exactly",
          len(clicked) == 2 and {"id": title} in step_args, (clicked, step_args))  # by role, then by literal
    check("stable IDs: driver requests above i64 are traced exactly",
          big_button in requests and ping in requests and all(isinstance(i, int) and i >= 0 for i in requests), requests)

    # Text that begins with the runner's internal ID tag stays text, beside
    # the full-width ID max(u64), in steps, names and driver requests.
    marker = "\x00u64:18446744073709551614"
    jrec = read_trace(out / "stable-ids-stable-ids.jsonl")
    args = {r["name"]: r["arg"] for r in jrec if r["event"] == "step" and "name" in r}
    check("stable IDs: text shaped like the ID tag round-trips as text beside ID max(u64)",
          args.get("\x00u64:1 text that looks like a tag, at max(u64)") == {"id": 2**64 - 1, "role": "marker.text", "text": marker}
          and args.get("a string ID is not the number") == {"id": "\x00u64:18446744073709551615", "missing": True}
          and args.get("a number is not the text") == {"text": 18446744073709551614, "missing": True}, args)
    notes = [r["request"] for r in jrec if r["event"] == "driver_request" and "note" in r["request"]]
    check("stable IDs: a driver request carrying that text is traced as written",
          notes == [{"op": "edits", "id": 2**64 - 1, "note": "\x00u64:5"}], notes)

    def run(name, text):
        path = tmp / name
        path.write_text(text, encoding="utf-8")
        return play(app, path, out / f"stable-ids-{path.stem}.jsonl")

    proc = run("text-mismatch.dtest", f'test "an ID with another element\'s text"\n  invoke #{low_value} with text "Low"\n')
    check("stable IDs: #id with text must match both, or nothing is invoked",
          proc.returncode == 1 and "no element matches" in proc.stderr and "ACTIVATE" not in proc.stdout, (proc.returncode, proc.stderr))
    proc = run("marker-diag.json", json.dumps({"steps": [{"expect": {"id": 2**64 - 1, "text": "\x00u64:1"}}]}))
    check("stable IDs: a failure prints tag-shaped text as the string it is",
          proc.returncode == 1 and '"text":"\\u0000u64:1"' in proc.stderr and 'text is "\\u0000u64:18446744073709551614"' in proc.stderr, proc.stderr)
    for field, step in (("text", {"text": 9223372036854775809}), ("key", {"key": 18446744073709551615}),
                        ("preedit", {"preedit": 9223372036854775808}), ("snap", {"snap": 9223372036854775808}),
                        ("tree", {"tree": 9223372036854775808}), ("text", {"text": 7})):
        proc = run(f"typed-{field}.json", json.dumps({"steps": [step]}))
        check(f"stable IDs: {field} with a number ({list(step.values())[0]}) is refused, however large",
              proc.returncode == 2 and f'"{field}" takes a string' in proc.stderr, (proc.returncode, proc.stderr))
    for field in ("name", "action"):
        proc = run(f"typed-{field}.json", json.dumps({"steps": [{"invoke": {"role": "low.increment"}, field: 9223372036854775809}]}))
        check(f"stable IDs: \"{field}\" with a number above i64 is refused",
              proc.returncode == 2 and f'"{field}" must be a string' in proc.stderr and "ACTIVATE" not in proc.stdout, (proc.returncode, proc.stderr))
    proc = run("typed-nul.json", json.dumps({"steps": [{"invoke": {"role": "low.increment"}, "name": "\x00u64:9 a real name"},
                                                    {"expect": {"role": "low.value", "text": "1"}}]}))
    check("stable IDs: a real string shaped like the tag is still accepted as a name",
          proc.returncode == 0, (proc.returncode, proc.stderr))
    proc = run("over-literal.dtest", 'test "too big"\n  invoke #18446744073709551616\n')
    check("stable IDs: a literal ID above max(u64) is refused at its line",
          proc.returncode == 2 and "over-literal.dtest:2: object ID #18446744073709551616 is above 18446744073709551615" in proc.stderr, proc.stderr)
    proc = run("over-literal.json", '{"steps": [{"invoke": {"id": 18446744073709551616}}]}')
    check("stable IDs: a JSON script number outside i64 and u64 is refused before it runs",
          proc.returncode == 2 and "the number 18446744073709551616 is outside" in proc.stderr, proc.stderr)


def read_trace(trace: Path) -> list[dict]:
    records = [json.loads(line) for line in trace.read_text(encoding="utf-8").splitlines()]
    for n, rec in enumerate(records, 1):
        assert rec["line"] == n, rec
    assert records[0]["event"] == "start", records[0]
    return records


def steps_of(records: list[dict]) -> list[dict]:
    return [r for r in records if r["event"] == "step_result"]


def check_broken(name, proc, trace, step, verb, error_part) -> list[dict]:
    """The run failed at step, said so, and pointed at the trace line that
    records it; returns the trace records."""
    print(proc.stderr.strip())
    check(f"{name}: exits 1", proc.returncode == 1, proc.returncode)
    check(f"{name}: names the failing step", f"step {step} ({verb}" in proc.stderr and "failed" in proc.stderr, proc.stderr)
    check(f"{name}: shows what was found", error_part in proc.stderr, proc.stderr)
    records = read_trace(trace)
    m = re.search(r"trace (.+) line (\d+) \(the step starts at line (\d+)\)", proc.stderr)
    check(f"{name}: points at a trace line", m is not None and Path(m.group(1)) == trace, proc.stderr)
    result, start = records[int(m.group(2)) - 1], records[int(m.group(3)) - 1]
    check(f"{name}: that line is step {step}'s failed result",
          result["event"] == "step_result" and result["step"] == step and result["ok"] is False and error_part in result["error"], result)
    check(f"{name}: the step it names starts there",
          start["event"] == "step" and start["step"] == step and result["step_line"] == start["line"], start)
    check(f"{name}: earlier steps passed and none ran after it",
          all(r["ok"] for r in steps_of(records)[:-1]) and len(steps_of(records)) == step
          and records[-1]["event"] == "exit" and records[-1]["exit_code"] == 1, records[-1])
    return records


def live_session(app: Path, out: Path) -> None:
    """A real session with no script: --control-stdin input and driver socket
    requests interleaved, traced."""
    trace = out / "box-edit-live.jsonl"
    with tempfile.TemporaryDirectory(prefix="dagda-live.") as tmp:
        sock_path = os.path.join(tmp, "s")
        proc = subprocess.Popen([str(app), "--socket", sock_path, "--control-stdin", "--trace", str(trace)],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, encoding="utf-8", errors="replace", cwd=ROOT)
        try:
            deadline = time.monotonic() + 10
            while not os.path.exists(sock_path):
                assert proc.poll() is None and time.monotonic() < deadline, "app did not start"
                time.sleep(0.02)
            conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            conn.settimeout(5)
            conn.connect(sock_path)
            reader = conn.makefile("r", encoding="utf-8")

            def driver(req: dict) -> dict:
                conn.sendall((json.dumps(req) + "\n").encode())
                return json.loads(reader.readline())

            def stdin(line: str) -> None:
                proc.stdin.write(line + "\n")
                proc.stdin.flush()

            def wait_revision(want: int) -> None:
                end = time.monotonic() + 5
                while driver({"op": "edits", "id": 7})["revision"] != want:
                    assert time.monotonic() < end, f"revision never reached {want}"
                    time.sleep(0.02)

            box = driver({"op": "inspect", "id": 7})["elements"][0]["bounds"]
            stdin(f"click {box['x'] + box['width'] / 2} {box['y'] + box['height'] / 2}")
            stdin("key end")
            stdin("text X")
            wait_revision(1)
            stdin("preedit か")
            stdin("text か")
            wait_revision(2)
            reply = driver({"op": "commit", "id": 7, "edit": "set_rect", "base_revision": 2,
                            "argument": {"kind": "rect", "rect": {"x": 120, "y": 90, "width": 300, "height": 150}},
                            "session": {"authorization": "Bearer live-secret"}})
            check("live: the driver edit applies", reply.get("ok") is True and reply.get("revision") == 3, reply)
            conn.close()
            stdin("quit")
            proc.wait(timeout=10)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    text = trace.read_text(encoding="utf-8")
    check("live: credentials are not in the trace", "live-secret" not in text and "Bearer" not in text)
    records = read_trace(trace)
    check("live: start and exit records", records[0]["script"] is None and records[0]["socket"] and records[0]["control_stdin"]
          and records[0]["revisions"] and records[-1]["event"] == "exit" and records[-1]["exit_code"] == 0, (records[0], records[-1]))
    by_line = {r["line"]: r for r in records}
    inputs = [r for r in records if r["event"] == "input"]
    check("live: stdin input is local, from control_stdin",
          inputs and all(r["origin"] == "local" and r["source"] == "control_stdin" for r in inputs), {r["source"] for r in inputs})
    calls = [r for r in records if r["event"] == "callback"]
    commits = [r for r in calls if r["callback"] == "commit"]
    check("live: typing commits locally, caused by the text input, with the new revision",
          len(commits) == 2 and all(c["origin"] == "local" and by_line[c["cause"]]["kind"] == "text" for c in commits)
          and [c["revision"] for c in commits] == [1, 2], commits)
    ime = [(r["callback"], r.get("phase")) for r in calls if r["callback"] in ("commit", "composition")][1:]
    check("live: IME order is start, commit, end", ime == [("composition", "start"), ("commit", None), ("composition", "end")], ime)
    edits = [r for r in calls if r["callback"] == "edit"]
    check("live: the driver edit callback has driver origin and its request as cause",
          len(edits) == 1 and edits[0]["origin"] == "driver" and edits[0]["action_origin"] == "none" and edits[0]["revision"] == 3
          and by_line[edits[0]["cause"]]["event"] == "driver_request"
          and by_line[edits[0]["cause"]]["source"] == "socket", edits)
    req = by_line[edits[0]["cause"]]["request"]
    check("live: the traced request is redacted, not dropped", req["session"] == "[redacted]" and req["base_revision"] == 2, req)
    replies = [r for r in records if r["event"] == "driver_reply"]
    check("live: every driver reply names its request line",
          replies and all(by_line[r["request_line"]]["event"] == "driver_request" for r in replies))
    print(f"live session trace: {trace}")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--only", help="comma-separated apps to run")
    parser.add_argument("out", nargs="?", help="evidence directory (default build/scripts-<driver>)")
    parser.add_argument("--out", dest="out_flag", help="same as the positional evidence directory")
    opts = parser.parse_args()
    opts.out = opts.out_flag or opts.out
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    driver = os.environ["SDL_VIDEODRIVER"]
    out = Path(opts.out or ROOT / "build" / f"scripts-{driver}").resolve()
    out.mkdir(parents=True, exist_ok=True)
    chosen = opts.only.split(",") if opts.only else list(APPS)

    with tempfile.TemporaryDirectory(prefix="dagda-scripts-bin.") as tmp:
        bins = {}
        for name in chosen:
            defines, _ = APPS[name]
            bins[name] = Path(tmp) / f"{name}{EXE}"
            subprocess.check_call([ODIN, "build", APP_DIR.get(name, f"examples/{name}"), "-collection:dagda=.", *defines, f"-out:{bins[name]}"], cwd=ROOT)

        for name in chosen:
            for script in APPS[name][1]:
                stem = Path(script).stem
                trace = out / f"{name}-{stem}.jsonl"
                proc = play(bins[name], render_script(ROOT / script, Path(tmp)), trace)
                check(f"{name} {stem}: exits 0", proc.returncode == 0, proc.stderr.strip())
                steps = len(json.loads((ROOT / script).read_text(encoding="utf-8"))["steps"])
                records = read_trace(trace)
                results = steps_of(records)
                check(f"{name} {stem}: a passing result per step, then exit 0",
                      len(results) == steps and all(r["ok"] for r in results)
                      and records[-1]["event"] == "exit" and records[-1]["exit_code"] == 0, (len(results), steps))
                sources = {r["source"] for r in records if r["event"] == "input"}
                # stable-ids.json is driver requests only: it has no input.
                check(f"{name} {stem}: its input is tagged as the script's",
                      sources == {"script"} or (name == "stable-ids" and not sources), sources)
                if name == "counter":
                    snap = trace.with_suffix("") / "checkpoints" / "counter.png"
                    check("counter: the snap checkpoint made its directory in the run directory",
                          snap.read_bytes()[:8] == b"\x89PNG\r\n\x1a\n", snap)

        for name in chosen:
            if name not in PORTABLE:
                continue
            test = ROOT / PORTABLE[name]
            trace = out / f"{name}-portable.jsonl"
            proc = play(bins[name], test, trace)
            check(f"{name} portable: exits 0", proc.returncode == 0, proc.stderr.strip())
            m = re.search(r"test .*: (\d+) tests \((\d+) steps\) passed", proc.stdout)
            check(f"{name} portable: reports its tests and steps", m is not None, proc.stdout)
            records = read_trace(trace)
            results = steps_of(records)
            check(f"{name} portable: a passing result per compiled step, then exit 0",
                  len(results) == int(m.group(2)) and all(r["ok"] for r in results)
                  and records[-1]["event"] == "exit" and records[-1]["exit_code"] == 0, (len(results), m.group(2)))
            sources = {r["source"] for r in records if r["event"] == "input"}
            check(f"{name} portable: its input is tagged as the script's", sources == {"script"}, sources)

        if "paragraph-interleaving" in chosen:
            # Break one expectation: after the agent's commit the heading is
            # at revision 1; the broken copy expects 2.
            good = (ROOT / PORTABLE["paragraph-interleaving"]).read_text(encoding="utf-8").splitlines()
            line = good.index('  expect revision "heading" == 1') + 1
            bad = list(good)
            bad[line - 1] = '  expect revision "heading" == 2'
            bad_path = Path(tmp) / "broken-paragraph.dtest"
            bad_path.write_text("\n".join(bad) + "\n", encoding="utf-8")
            trace = out / "paragraph-broken.jsonl"
            proc = play(bins["paragraph-interleaving"], bad_path, trace)
            head = f"broken-paragraph.dtest:{line} failed (test \"a composition in B survives a remote paragraph and a heading commit\""
            check("broken portable test: exits 1 naming the file, line and test",
                  proc.returncode == 1 and head in proc.stderr, (proc.returncode, proc.stderr))
            check("broken portable test: prints the step, expected and actual",
                  'expect revision "heading" == 2' in proc.stderr
                  and 'expected reply {"ok":true,"revision":2}' in proc.stderr and '"revision":1' in proc.stderr, proc.stderr)
            capture = trace.with_suffix("") / "broken-paragraph.failure.png"
            check("broken portable test: prints and writes a PNG capture of the window",
                  f"capture {capture.resolve()}" in proc.stderr
                  and capture.read_bytes()[:8] == b"\x89PNG\r\n\x1a\n", capture)
            records = read_trace(trace)
            failed = [r for r in steps_of(records) if not r["ok"]]
            check("broken portable test: the trace ends with that step failing",
                  len(failed) == 1 and records[-1]["event"] == "exit" and records[-1]["exit_code"] == 1, failed)

            # The same failure without --trace: the report and the capture do
            # not depend on a trace file.
            cwd = out / "paragraph-broken-notrace"
            shutil.rmtree(cwd, ignore_errors=True)
            cwd.mkdir(parents=True)
            proc = subprocess.run([str(bins["paragraph-interleaving"]), *APP_ARGS["paragraph-interleaving"], "--script", str(bad_path)],
                                  capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=60, cwd=cwd)
            capture = cwd / "broken-paragraph.failure.png"
            check("broken portable test without --trace: the same report, expected and actual, and a capture",
                  proc.returncode == 1 and head in proc.stderr and 'expected reply {"ok":true,"revision":2}' in proc.stderr
                  and '"revision":1' in proc.stderr and str(capture.resolve()) in proc.stderr and " trace " not in proc.stderr
                  and capture.read_bytes()[:8] == b"\x89PNG\r\n\x1a\n", proc.stderr)

            typo = Path(tmp) / "typo.dtest"
            typo.write_text('test "typo"\n  tap "status"\n  press "status"\n', encoding="utf-8")
            proc = play(bins["paragraph-interleaving"], typo, out / "paragraph-typo.jsonl")
            check("a portable test that does not compile is refused at its line",
                  proc.returncode == 2 and 'typo.dtest:3: unknown step "press"' in proc.stderr, (proc.returncode, proc.stderr))

        if "file-shortcuts" in chosen:
            # A dialog answer with no dialog pending fails at its line once
            # the wait for one times out (#520).
            nodlg = Path(tmp) / "no-dialog.dtest"
            nodlg.write_text('test "Save asks nothing"\n  key primary+s\n  answer dialog "out.txt"\n', encoding="utf-8")
            proc = play(bins["file-shortcuts"], nodlg, out / "file-shortcuts-no-dialog.jsonl")
            check("an answer with no dialog pending fails at its line after the timeout",
                  proc.returncode == 1 and 'no-dialog.dtest:3 failed (test "Save asks nothing", step 2): answer dialog "out.txt"' in proc.stderr
                  and 'timed out after 3000 ms: expected reply {"ok":true,"pending":true}, got {"ok":true,"pending":false' in proc.stderr,
                  (proc.returncode, proc.stderr))
            # A script run starts file dialogs in automated mode.
            mode = Path(tmp) / "dialog-mode.json"
            mode.write_text('{"steps":[{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":false,"automated":true}}]}', encoding="utf-8")
            proc = play(bins["file-shortcuts"], mode, out / "file-shortcuts-dialog-mode.jsonl")
            check("a script run starts file dialogs in automated mode", proc.returncode == 0, proc.stderr.strip())

        if "stable-ids" in chosen:
            stable_ids(bins["stable-ids"], out, Path(tmp))

        # A deliberately broken expectation: counter step 8 expects "4",
        # the window shows "3".
        if "counter" in chosen:
            good = json.loads((ROOT / "examples/counter/tests/scripts/counter.json").read_text(encoding="utf-8"))
            bad = json.loads(json.dumps(good))
            assert bad["steps"][7] == {"expect": {"role": "counter.value", "text": "3"}}
            bad["steps"][7]["expect"]["text"] = "4"
            bad_path = Path(tmp) / "broken-counter.json"
            bad_path.write_text(json.dumps(bad), encoding="utf-8")
            trace = out / "counter-broken.jsonl"
            proc = play(bins["counter"], bad_path, trace)
            check_broken("broken counter", proc, trace, 8, "expect", 'text is "3"')

            if Path("/dev/full").exists():
                full = subprocess.run([str(bins["counter"]), "--script", str((ROOT / APPS["counter"][1][0]).resolve()), "--trace", "/dev/full"],
                                      capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=60, cwd=tmp)
                check("a script whose trace cannot be written fails with a diagnostic",
                      full.returncode == 1 and "/dev/full: write failed" in full.stderr and "stopped at step" in full.stderr,
                      (full.returncode, full.stderr))
                live = subprocess.run([str(bins["counter"]), "--control-stdin", "--trace", "/dev/full"], input="quit\n",
                                      capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=60, cwd=tmp)
                check("a live run whose trace cannot be written exits non-zero with a diagnostic",
                      live.returncode == 1 and "/dev/full: write failed" in live.stderr, (live.returncode, live.stderr))

            bad_verb = Path(tmp) / "bad-verb.json"
            bad_verb.write_text(json.dumps({"steps": [{"expect": {"id": 1}}, {"tap": {"id": 2}}]}), encoding="utf-8")
            proc = play(bins["counter"], bad_verb, out / "counter-bad-verb.jsonl")
            check("a script with an unknown verb is refused before it runs",
                  proc.returncode == 2 and 'step 2: unknown key "tap"' in proc.stderr, (proc.returncode, proc.stderr))
        if "box-edit" in chosen:
            # The driver edit is written against revision 1, but the user's
            # own IME commit (step 7) moved the box to revision 2.
            good = json.loads((ROOT / "examples/box-edit/tests/scripts/box-edit.json").read_text(encoding="utf-8"))
            bad = json.loads(json.dumps(good))
            assert bad["steps"][8]["driver"]["base_revision"] == 2
            bad["steps"][8]["driver"]["base_revision"] = 1
            bad["steps"][8]["name"] = "a driver edit written against revision 1"
            bad_path = Path(tmp) / "broken-box-edit.json"
            bad_path.write_text(json.dumps(bad, ensure_ascii=False), encoding="utf-8")
            trace = out / "box-edit-broken.jsonl"
            proc = play(bins["box-edit"], bad_path, trace)
            records = check_broken("broken box-edit", proc, trace, 9, "driver", "Stale_Revision")
            before = records[: next(i for i, r in enumerate(records) if r["event"] == "step" and r["step"] == 9)]
            last_commit = [r for r in before if r["event"] == "callback" and r["callback"] == "commit"][-1]
            check("broken box-edit: the trace shows the local IME commit that made revision 2",
                  last_commit["origin"] == "local" and last_commit["revision"] == 2
                  and records[last_commit["cause"] - 1]["source"] == "script", last_commit)
            check("broken box-edit: and the refused driver request, redacted",
                  any(r["event"] == "driver_request" and r["request"].get("auth") == "[redacted]" for r in records)
                  and "never-in-the-trace" not in trace.read_text(encoding="utf-8"))
            if os.name != "nt":
                live_session(bins["box-edit"], out)

    print(f"All script checks passed. Evidence: {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
