#!/usr/bin/env python3
"""Native macOS accessibility acceptance for the Dagda Cocoa adapter (#150).

Runs the accessibility fixture in a real Cocoa window and inspects it from a
separate process with macos_ax_client, which uses the AXUIElement API that
VoiceOver and Accessibility Inspector use. It checks:

  1. the tree: window, heading (level 1), editable paragraph, button, with
     platform roles, names, values, frames and the app's driver roles as
     AXIdentifier;
  2. AX focus moves keyboard focus into the paragraph, and the application's
     AXFocusedUIElement follows;
  3. AXSelectedTextRange round-trips in UTF-16 units, including an astral
     character (a surrogate pair);
  4. setting AXValue commits through the app's on_commit, and AXValueChanged
     carries the typing-feedback user info VoiceOver reads;
  5. AXPress activates the button once through the host thread (the app logs
     the action and its origin), and AXTitleChanged follows the new label;
  6. hit-testing the button's centre returns the button;
  7. SIGTERM shuts the window down with exit 0, the adapter's teardown line
     reports every element released, and clients see the elements destroyed.

    python3 tests/accessibility/macos_ax_acceptance.py [--evidence DIR]

Requires macOS, SDL3 with the Cocoa video driver, a pinned Odin (ODIN), clang,
and accessibility permission for the process tree running this script
(System Settings > Privacy & Security > Accessibility). Without permission it
exits 3 with the reason; pass --allow-untrusted to exit 0 instead.
"""
import argparse
import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
HEADING = "doc.heading"
PARAGRAPH = "doc.paragraph"
BUTTON = "doc.action"


class Failure(Exception):
    pass


class LineReader:
    def __init__(self, stream, name):
        self.lines = []
        self.name = name
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, args=(stream,), daemon=True).start()

    def _pump(self, stream):
        for raw in iter(stream.readline, b""):
            line = raw.decode(errors="replace").rstrip("\r\n")
            with self.cond:
                self.lines.append(line)
                self.cond.notify_all()

    def wait_for(self, predicate, timeout, what):
        deadline = time.monotonic() + timeout
        with self.cond:
            while True:
                for line in self.lines:
                    if predicate(line):
                        return line
                left = deadline - time.monotonic()
                if left <= 0:
                    raise Failure(f"timed out after {timeout}s waiting for {what}; {self.name} so far: {self.lines[-20:]}")
                self.cond.wait(left)


def build(evidence):
    out = evidence / "bin"
    out.mkdir(parents=True, exist_ok=True)
    app = out / "accessibility-fixture"
    client = out / "macos_ax_client"
    subprocess.run([ODIN, "build", str(ROOT / "examples" / "accessibility"), "-collection:dagda=" + str(ROOT), "-out:" + str(app)], check=True)
    subprocess.run(
        ["clang", "-Wall", "-Wextra", "-Werror", "-O1", str(Path(__file__).with_name("macos_ax_client.c")),
         "-framework", "ApplicationServices", "-framework", "CoreFoundation", "-o", str(client)],
        check=True,
    )
    return app, client


class Client:
    def __init__(self, path, pid, log):
        self.path = str(path)
        self.pid = str(pid)
        self.log = log

    def run(self, *args, expect_ok=True):
        argv = [self.path, args[0]] + ([self.pid] if args[0] != "trusted" else []) + [str(a) for a in args[1:]]
        p = subprocess.run(argv, capture_output=True, timeout=20)
        text = p.stdout.decode(errors="replace").strip()
        self.log.append({"argv": argv[1:], "exit": p.returncode, "stdout": text[:4000]})
        try:
            doc = json.loads(text.splitlines()[-1]) if text else {}
        except json.JSONDecodeError:
            doc = {"raw": text}
        if expect_ok and (p.returncode != 0 or not doc.get("ok")):
            raise Failure(f"macos_ax_client {' '.join(argv[1:])} failed ({p.returncode}): {text} {p.stderr.decode(errors='replace')}")
        return p.returncode, doc

    def element(self, ident):
        _, doc = self.run("get", ident)
        return doc["element"]

    def poll(self, what, fn, timeout=5.0):
        deadline = time.monotonic() + timeout
        last = None
        while time.monotonic() < deadline:
            try:
                last = fn()
                if last is not None and last is not False:
                    return last
            except Failure as e:
                last = str(e)
            time.sleep(0.1)
        raise Failure(f"timed out waiting for {what}; last: {last}")


def walk(node):
    yield node
    for child in node.get("children", []):
        yield from walk(child)


def expect(cond, message):
    if not cond:
        raise Failure(message)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--evidence", default=str(ROOT / "build" / "macos-ax"))
    ap.add_argument("--allow-untrusted", action="store_true")
    args = ap.parse_args()
    if sys.platform != "darwin":
        print("macOS only")
        return 2
    evidence = Path(args.evidence)
    evidence.mkdir(parents=True, exist_ok=True)
    app_path, client_path = build(evidence)
    log = []
    summary = {"steps": []}

    def step(name, **data):
        summary["steps"].append({"step": name, **data})
        print(f"PASS {name}" + (f" {json.dumps(data, ensure_ascii=False)}" if data else ""), flush=True)

    trusted = Client(client_path, 0, log).run("trusted", expect_ok=False)[1]
    print(f"AXIsProcessTrusted: {trusted.get('trusted')}", flush=True)
    if not trusted.get("trusted"):
        print("SKIP: this process is not trusted for accessibility; a native AX client cannot read other apps.")
        return 0 if args.allow_untrusted else 3

    env = dict(os.environ)
    env.pop("SDL_VIDEODRIVER", None)  # the real Cocoa driver
    env["DAGDA_ACCESSIBILITY_TRACE"] = "1"
    proc = subprocess.Popen([str(app_path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    out = LineReader(proc.stdout, "stdout")
    err = LineReader(proc.stderr, "stderr")
    observer = None
    code = 1
    try:
        out.wait_for(lambda l: l == "READY", 15, "READY")
        active = err.wait_for(lambda l: l.startswith("a11y-macos: active"), 5, "adapter start line")
        step("adapter-active", line=active)
        c = Client(client_path, proc.pid, log)

        # 1. Tree.
        def find_tree():
            _, doc = c.run("tree")
            nodes = {n.get("AXIdentifier"): n for n in walk(doc["tree"]) if n.get("AXIdentifier")}
            return (doc["tree"], nodes) if {HEADING, PARAGRAPH, BUTTON} <= nodes.keys() else None
        tree, nodes = c.poll("the fixture's elements in the AX tree", find_tree, timeout=10)
        (evidence / "tree.json").write_text(json.dumps(tree, indent=2, ensure_ascii=False))
        windows = [n for n in tree.get("children", []) if n.get("AXRole") == "AXWindow"]
        expect(windows, f"no AXWindow under the application: {[n.get('AXRole') for n in tree.get('children', [])]}")
        win_ids = {n.get("AXIdentifier") for n in walk(windows[0])}
        expect({HEADING, PARAGRAPH, BUTTON} <= win_ids, f"elements are not inside the AXWindow: {win_ids}")
        h, p, b = nodes[HEADING], nodes[PARAGRAPH], nodes[BUTTON]
        expect(h.get("AXRole") == "AXHeading" and h.get("AXValue") == 1, f"heading: {h}")
        expect(h.get("AXDescription") == "Dagda Accessibility Prototype", f"heading name: {h}")
        expect(h.get("AXRoleDescription") == "heading", f"heading role description: {h}")
        expect(p.get("AXRole") == "AXTextArea" and p.get("AXValue") == "Hello café", f"paragraph: {p}")
        expect(p.get("AXDescription") == "Document paragraph", f"paragraph name: {p}")
        expect(p.get("AXNumberOfCharacters") == 10, f"paragraph length (UTF-16): {p}")
        expect({"AXValue", "AXSelectedTextRange", "AXFocused"} <= set(p.get("settable", [])), f"paragraph settable: {p}")
        expect(b.get("AXRole") == "AXButton" and b.get("AXDescription") == "Submit (0)", f"button: {b}")
        expect("AXPress" in b.get("actions", []), f"button actions: {b}")
        expect("AXPress" not in h.get("actions", []) and "AXValue" not in h.get("settable", []), f"heading is read-only: {h}")
        for n in (h, p, b):
            f = n.get("AXFrame") or {}
            expect(f.get("w", 0) > 0 and f.get("h", 0) > 0, f"frame: {n}")
        expect(abs(b["AXFrame"]["y"] - h["AXFrame"]["y"] - (316 - 24)) < 1.5, f"frames keep layout offsets: {h['AXFrame']} {b['AXFrame']}")
        step("tree", heading=h["AXFrame"], paragraph=p["AXFrame"], button=b["AXFrame"])

        observer = subprocess.Popen([str(client_path), "observe", str(proc.pid), "30", PARAGRAPH, BUTTON, HEADING], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        notes = LineReader(observer.stdout, "observer")
        notes.wait_for(lambda l: '"observing"' in l, 10, "observer start")

        # 2. Focus.
        c.run("focus", PARAGRAPH)
        c.poll("paragraph AXFocused", lambda: c.element(PARAGRAPH).get("AXFocused") is True)
        focused = c.poll("application AXFocusedUIElement", lambda: (lambda d: d["focused"] if d["focused"].get("AXIdentifier") == PARAGRAPH else None)(c.run("focused")[1]))
        notes.wait_for(lambda l: "AXFocusedUIElementChanged" in l and PARAGRAPH in l, 5, "AXFocusedUIElementChanged for the paragraph")
        step("focus", focused_role=focused.get("AXRole"))

        # 3. Selection in UTF-16 units.
        c.run("set-range", PARAGRAPH, 6, 4)
        sel = c.poll("selection café", lambda: (lambda e: e if e.get("AXSelectedText") == "café" else None)(c.element(PARAGRAPH)))
        expect(sel["AXSelectedTextRange"] == {"location": 6, "length": 4}, f"range: {sel}")
        notes.wait_for(lambda l: "AXSelectedTextChanged" in l, 5, "AXSelectedTextChanged")
        step("selection", range=sel["AXSelectedTextRange"], text=sel["AXSelectedText"])

        # 4. Value -> on_commit, with typing feedback.
        c.run("set-value", PARAGRAPH, "Hello café!")
        commit = out.wait_for(lambda l: l.startswith("COMMIT id=2"), 5, "COMMIT from on_commit")
        expect(commit == "COMMIT id=2 rev=1 text=Hello café!", f"commit line: {commit}")
        typed = notes.wait_for(lambda l: "AXValueChanged" in l and PARAGRAPH in l and "AXTextChangeValues" in l, 5, "AXValueChanged with AXTextChangeValues")
        typed_doc = json.loads(typed)
        change = typed_doc["info"]["AXTextChangeValues"][0]
        expect(change == {"AXTextEditType": 3, "AXTextChangeValue": "!"} or change == {"AXTextChangeValue": "!", "AXTextEditType": 3}, f"typing change: {typed_doc}")
        c.poll("AXValue after commit", lambda: c.element(PARAGRAPH).get("AXValue") == "Hello café!")
        step("value-commit", commit=commit, notification=typed_doc["info"])

        # Astral character: 😀 is two UTF-16 units.
        c.run("set-value", PARAGRAPH, "Hi 😀 there")
        out.wait_for(lambda l: l == "COMMIT id=2 rev=2 text=Hi 😀 there", 5, "astral COMMIT")
        c.run("set-range", PARAGRAPH, 3, 2)
        astral = c.poll("selection of the astral character", lambda: (lambda e: e if e.get("AXSelectedText") == "😀" else None)(c.element(PARAGRAPH)))
        expect(astral["AXNumberOfCharacters"] == 11 and astral["AXSelectedTextRange"] == {"location": 3, "length": 2}, f"astral: {astral}")
        # A range that splits the surrogate pair widens to the whole character.
        c.run("set-range", PARAGRAPH, 4, 0)
        split = c.poll("caret inside a surrogate pair rounds down", lambda: (lambda e: e if e["AXSelectedTextRange"] == {"location": 3, "length": 0} else None)(c.element(PARAGRAPH)))
        step("utf16", astral=astral["AXSelectedTextRange"], split_caret=split["AXSelectedTextRange"])

        # 5. Press.
        c.run("press", BUTTON)
        action = out.wait_for(lambda l: l.startswith("ACTION id=3"), 5, "ACTION from the button")
        expect(action == "ACTION id=3 count=1 origin=Local", f"action line: {action}")
        c.poll("button label after press", lambda: c.element(BUTTON).get("AXDescription") == "Submit (1)")
        notes.wait_for(lambda l: "AXTitleChanged" in l and BUTTON in l, 5, "AXTitleChanged for the button")
        time.sleep(0.3)
        expect(len([l for l in out.lines if l.startswith("ACTION")]) == 1, f"one action only: {out.lines}")
        step("press", action=action)

        # 6. Hit test.
        _, hit = c.run("hit", BUTTON)
        expect(hit["hit"].get("AXIdentifier") == BUTTON, f"hit test: {hit}")
        step("hit-test", role=hit["hit"].get("AXRole"))

        # 7. Teardown.
        proc.send_signal(signal.SIGTERM)
        code = proc.wait(timeout=10)
        expect(code == 0, f"fixture exit code {code}; stderr: {err.lines[-20:]}")
        teardown = err.wait_for(lambda l: l.startswith("a11y-macos: teardown"), 2, "teardown line")
        expect("released=3" in teardown and "pending_actions=0" in teardown, f"teardown: {teardown}")
        _, after = c.run("get", BUTTON, expect_ok=False)
        expect(not after.get("ok"), f"elements still reachable after exit: {after}")
        time.sleep(0.5)
        destroyed = [json.loads(l).get("identifier") for l in notes.lines if "AXUIElementDestroyed" in l]
        step("teardown", exit=code, line=teardown, destroyed_notifications=destroyed)
        return 0
    except Failure as e:
        print(f"FAIL {e}", flush=True)
        return 1
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        if observer is not None:
            if observer.poll() is None:
                observer.terminate()
                try:
                    observer.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    observer.kill()
            (evidence / "notifications.jsonl").write_text("\n".join(notes.lines) + "\n")
        (evidence / "client-log.json").write_text(json.dumps(log, indent=2, ensure_ascii=False))
        (evidence / "fixture-stdout.txt").write_text("\n".join(out.lines) + "\n")
        (evidence / "fixture-stderr.txt").write_text("\n".join(err.lines) + "\n")
        (evidence / "summary.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    sys.exit(main())
