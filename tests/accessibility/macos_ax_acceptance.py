#!/usr/bin/env python3
"""Native macOS accessibility acceptance for the Dagda Cocoa adapter (#150).

Two phases, each reported on its own:

native-ax (primary). Runs examples/accessibility in a real Cocoa window and
checks it from a separate process with macos_ax_client, which uses the
AXUIElement API that VoiceOver and Accessibility Inspector use:
  tree      window > heading (level 1), text area, text field, button, toggle,
            menu-bar items; names, values, frames; driver roles as AXIdentifier
  contract  settable attributes and actions per node
  writes    the read-only heading's writes (AXValue, AXFocused,
            AXSelectedTextRange) change nothing in the app (no rebuild, text,
            commit or focus) and return what AppKit returns for its own
            read-only label (macos_stock_controls.m, the platform baseline);
            writes an editable field rejects (a line break into the
            single-line title, a range past the end) return an AX error
  focus     AXFocused moves keyboard focus; AXFocusedUIElement follows
  text      UTF-16 selection incl. a surrogate pair; AXValue commits through
            on_commit; AXValueChanged carries the typing-feedback user info
  actions   AXPress on a button and a toggle, once each, origin Local
  hit test  the button's centre returns the button
  menus     AXPress on File opens AXMenu > AXMenuItem from the driver overlay;
            the highlighted item is focused; a disabled item refuses AXPress;
            New dispatches and closes; View > Word Wrap shows its check mark
  teardown  SIGTERM exits 0 and the adapter releases every element
Needs the process tree to be trusted for accessibility (TCC). Without it the
phase reports tcc-skip.

in-process-appkit. Runs the fixture built with
-define:DAGDA_A11Y_APPKIT_SELFTEST=true, which walks AppKit's own
accessibility API from NSApp inside the app (independent of the adapter's
model) through the same checks, and needs no TCC grant.

    python3 tests/accessibility/macos_ax_acceptance.py [--evidence DIR] [--allow-tcc-skip]

Exit 0 when in-process-appkit passes and native-ax passes (or reports
tcc-skip with --allow-tcc-skip); 3 for a tcc-skip without that flag; 1 on any
failure. result.json in the evidence directory records both outcomes.
"""
import argparse
import json
import os
import signal
import socket
import tempfile
import subprocess
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
HEADING, BODY, TITLE, SUBMIT, BOLD = "canvas.heading", "canvas.body", "canvas.title", "canvas.submit", "toolbar.bold"
GH = os.environ.get("GITHUB_ACTIONS") == "true"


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
            with self.cond:
                self.lines.append(raw.decode(errors="replace").rstrip("\r\n"))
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
                    raise Failure(f"timed out after {timeout}s waiting for {what}; {self.name}: {self.lines[-20:]}")
                self.cond.wait(left)

    def count(self, prefix):
        with self.cond:
            return len([l for l in self.lines if l.startswith(prefix)])


def build(out, selftest):
    out.mkdir(parents=True, exist_ok=True)
    app = out / ("accessibility-selftest" if selftest else "accessibility")
    cmd = [ODIN, "build", str(ROOT / "examples" / "accessibility"), "-collection:dagda=" + str(ROOT), "-out:" + str(app)]
    if selftest:
        cmd.append("-define:DAGDA_A11Y_APPKIT_SELFTEST=true")
    subprocess.run(cmd, check=True)
    return app


def build_client(out):
    client = out / "macos_ax_client"
    subprocess.run(
        ["clang", "-Wall", "-Wextra", "-Werror", "-O1", str(Path(__file__).with_name("macos_ax_client.c")),
         "-framework", "ApplicationServices", "-framework", "CoreFoundation", "-o", str(client)],
        check=True,
    )
    return client


def build_stock(out):
    stock = out / "macos_stock_controls"
    subprocess.run(
        ["clang", "-fobjc-arc", "-Wall", "-O1", str(Path(__file__).with_name("macos_stock_controls.m")),
         "-framework", "AppKit", "-o", str(stock)],
        check=True,
    )
    return stock


class Client:
    def __init__(self, path, pid, log):
        self.path, self.pid, self.log = str(path), str(pid), log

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
        return self.run("get", ident)[1]["element"]

    def poll(self, what, fn, timeout=5.0):
        deadline = time.monotonic() + timeout
        last = None
        while time.monotonic() < deadline:
            try:
                last = fn()
                if last:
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


def launch(app, extra_env=None, args=()):
    env = dict(os.environ)
    env.pop("SDL_VIDEODRIVER", None)  # the real Cocoa driver
    env["DAGDA_ACCESSIBILITY_TRACE"] = "1"
    env.update(extra_env or {})
    proc = subprocess.Popen([str(app), *map(str, args)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    return proc, LineReader(proc.stdout, "stdout"), LineReader(proc.stderr, "stderr")


def driver_tree(sock_path):
    """The app's own view of where each element is painted (driver "tree",
    logical window points), independent of the accessibility adapter."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as c:
        c.settimeout(10)
        c.connect(str(sock_path))
        c.sendall(b'{"op":"tree"}\n')
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = c.recv(65536)
            if not chunk:
                break
            buf += chunk
    doc = json.loads(buf)
    expect(doc.get("ok") is not False and "elements" in doc, f"driver tree: {str(doc)[:400]}")
    return doc


def check_geometry(ax_nodes, window, tree, menu_titles):
    """Every canvas element's and menu-bar title's AX frame is its painted
    rectangle in window points, offset by one content-area origin shared by
    all of them; that origin is the window's left edge and the bottom of its
    title bar (AX window height minus the app's logical height)."""
    painted = {el["role"]: el.get("drawn") or el["bounds"] for el in tree["elements"]}
    for el in tree["elements"]:
        if el["role"] == "menu.title":
            painted["title:" + el["text"]] = el.get("drawn") or el["bounds"]
    targets = [(r, ax_nodes.get(r)) for r in (HEADING, BODY, TITLE, SUBMIT, BOLD)]
    targets += [("title:" + t, n) for t, n in menu_titles.items()]
    expect(len(menu_titles) >= 2, f"menu-bar titles in the AX tree: {list(menu_titles)}")
    rows, offsets = {}, []
    for role, node in targets:
        expect(role in painted and node is not None, f"{role}: painted {role in painted}, in AX tree {node is not None}")
        p, f = painted[role], node["AXFrame"]
        expect(abs(f["w"] - p["width"]) < 1.01 and abs(f["h"] - p["height"]) < 1.01, f"{role} size: AX {f} vs painted {p}")
        offsets.append((f["x"] - p["x"], f["y"] - p["y"]))
        rows[role] = {"ax": f, "painted": p}
    ox, oy = offsets[0]
    expect(all(abs(x - ox) < 1.01 and abs(y - oy) < 1.01 for x, y in offsets), f"elements disagree on the content origin: {offsets}")
    w = window["AXFrame"]
    title_bar = w["h"] - tree["window"]["height"]
    expect(abs(w["w"] - tree["window"]["width"]) < 1.01 and 0 <= title_bar < 64, f"AXWindow {w} vs logical window {tree['window']}")
    expect(abs(ox - w["x"]) < 1.01 and abs(oy - (w["y"] + title_bar)) < 1.01,
           f"content origin {ox, oy} is not the AXWindow {w} below its {title_bar}pt title bar")
    return {"content_origin": {"x": ox, "y": oy, "title_bar": oy - w["y"]}, "window": w, "elements": rows}


def stock_baseline(stock_app, client_path, log, evidence):
    """What AppKit itself returns for the same writes on its stock controls,
    with their underlying state (stringValue, first responder, selection)
    before and after, from the app's own STATE lines."""
    proc = subprocess.Popen([str(stock_app)], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out = LineReader(proc.stdout, "stock-stdout")
    try:
        out.wait_for(lambda l: l == "READY", 15, "stock READY")
        c = Client(client_path, proc.pid, log)
        c.poll("stock controls in the AX tree", lambda: c.run("get", "stock.label", expect_ok=False)[0] == 0, timeout=10)
        state = lambda: json.loads([l for l in out.lines if l.startswith("STATE ")][-1][6:])
        result = {"label": {}, "field": {}}
        before = state()
        for args in (("set-value", "stock.label", "hijack"), ("focus", "stock.label"), ("set-range", "stock.label", 0, 1)):
            code, doc = c.run(*args, expect_ok=False)
            result["label"][args[0]] = {"exit": code, "ax_error": doc.get("ax_error", 0 if doc.get("ok") else None)}
        time.sleep(0.4)
        after = state()
        expect(after["label"] == before["label"] == "Stock label" and after["first_responder"] != "stock.label",
               f"stock label changed under a write: {before} -> {after}")
        result["label_state"] = {"before": before, "after": after}
        code, doc = c.run("set-value", "stock.field", "two\nlines", expect_ok=False)
        time.sleep(0.4)
        result["field"]["set-value-line-break"] = {"exit": code, "ax_error": doc.get("ax_error", 0 if doc.get("ok") else None), "after": state()["field"]}

        # A normal disabled AppKit menu item, and an enabled one on the same
        # counting action as a control: what AXPress returns for each, and
        # whether the action ran (the app's own counter).
        menu = {}
        disabled = c.element("title:Stock Disabled Item")
        expect(disabled.get("AXEnabled") is False, f"stock disabled item: {disabled}")
        before_count = state()["menu_actions"]
        code, doc = c.run("press", "title:Stock Disabled Item", expect_ok=False)
        time.sleep(0.5)
        menu["disabled"] = {"exit": code, "ax_error": doc.get("ax_error", 0 if doc.get("ok") else None),
                            "actions": disabled.get("actions"), "callbacks": state()["menu_actions"] - before_count}
        expect(menu["disabled"]["callbacks"] == 0, f"AppKit ran a disabled item's action: {menu}")
        code, doc = c.run("press", "title:Stock Enabled Item", expect_ok=False)
        c.poll("stock enabled item action", lambda: state()["menu_actions"] == before_count + 1, timeout=5)
        menu["enabled"] = {"exit": code, "ax_error": doc.get("ax_error", 0 if doc.get("ok") else None), "callbacks": 1}
        result["menu_item"] = menu
        return result
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
        save(evidence, "stock-stdout.txt", out.lines)


def stop(proc, err, nodes_expected):
    proc.send_signal(signal.SIGTERM)
    code = proc.wait(timeout=10)
    expect(code == 0, f"fixture exit code {code}; stderr: {err.lines[-20:]}")
    line = err.wait_for(lambda l: l.startswith("a11y-macos: teardown"), 2, "teardown line")
    expect(f"released={nodes_expected}" in line and "pending_actions=0" in line, f"teardown: {line}")
    return line


def save(evidence, name, lines):
    (evidence / name).write_text("\n".join(lines) + "\n")


# ---------------------------------------------------------------------------

def phase_idle_wake(evidence, client_path, app, step):
    """With no driver socket and a 10 s idle wait, an AXPress still runs at once (#487).

    AppKit calls the adapter from inside the host's event wait, and the
    adapter posts its own wake event. Without it, each press would wait for
    the next timed pass, up to 10 s here, so three presses inside a second
    each show the wake works.
    """
    log = []
    if not Client(client_path, 0, log).run("trusted", expect_ok=False)[1].get("trusted"):
        return "tcc-skip", "AXIsProcessTrusted() is false for this process tree"
    proc, out, err = launch(app, {"DAGDA_IDLE_WAIT_MS": "10000", "DAGDA_CARET_BLINK": "0"})
    latencies = []
    try:
        out.wait_for(lambda l: l == "READY", 15, "READY")
        err.wait_for(lambda l: l.startswith("a11y-macos: active"), 5, "adapter start")
        c = Client(client_path, proc.pid, log)
        c.poll("the submit button in the AX tree",
               lambda: any(n.get("AXIdentifier") == SUBMIT for n in walk(c.run("tree")[1]["tree"])), timeout=10)
        for i in range(1, 4):
            time.sleep(0.3)  # let the loop go back into its wait
            start = time.monotonic()
            c.run("press", SUBMIT)
            out.wait_for(lambda l: l.startswith("ACTION id=4 ") and l.endswith(f" count={i}"), 1.0, f"press {i} to run")
            latencies.append(round((time.monotonic() - start) * 1000, 1))
    except Failure as e:
        return "fail", str(e)
    finally:
        proc.kill()  # SIGTERM is also only seen on the next pass
        proc.wait(timeout=10)
        save(evidence, "idle-wake-client-log.json", [json.dumps(e) for e in log])
    step("idle-wake", "press-without-poll", idle_wait_ms=10000, press_ms=latencies)
    return "pass", ""


def phase_native(evidence, client_path, app, stock_app, step):
    log = []
    trusted = Client(client_path, 0, log).run("trusted", expect_ok=False)[1].get("trusted")
    print(f"AXIsProcessTrusted: {trusted}", flush=True)
    if not trusted:
        return "tcc-skip", "AXIsProcessTrusted() is false for this process tree"

    try:
        stock = stock_baseline(stock_app, client_path, log, evidence)
    except Failure as e:
        return "fail", f"stock baseline: {e}"
    (evidence / "stock-baseline.json").write_text(json.dumps(stock, indent=2))
    step("native", "stock-baseline", label=stock["label"], field=stock["field"], menu_item=stock["menu_item"])

    sock_dir = tempfile.mkdtemp(prefix="dagda-ax-", dir="/tmp")  # short: sun_path is 104 bytes
    sock_path = Path(sock_dir) / "app.sock"
    run_trace = Path(sock_dir) / "trace.jsonl"  # --trace (#147): the run's cause chain
    proc, out, err = launch(app, {"DAGDA_ACCESSIBILITY_TRACE": "2"}, args=("--socket", sock_path, "--trace", run_trace))
    observer = notes = None
    try:
        out.wait_for(lambda l: l == "READY", 15, "READY")
        step("native", "adapter-active", line=err.wait_for(lambda l: l.startswith("a11y-macos: active"), 5, "adapter start"))
        c = Client(client_path, proc.pid, log)

        def find_tree():
            doc = c.run("tree")[1]
            nodes = {n.get("AXIdentifier"): n for n in walk(doc["tree"]) if n.get("AXIdentifier")}
            return (doc["tree"], nodes) if {HEADING, BODY, TITLE, SUBMIT, BOLD} <= nodes.keys() else None
        tree, nodes = c.poll("the fixture's elements in the AX tree", find_tree, timeout=10)
        (evidence / "native-tree.json").write_text(json.dumps(tree, indent=2, ensure_ascii=False))
        window = next((n for n in tree.get("children", []) if n.get("AXRole") == "AXWindow"), None)
        expect(window is not None, "no AXWindow")
        in_window = list(walk(window))
        expect({HEADING, BODY, TITLE, SUBMIT, BOLD} <= {n.get("AXIdentifier") for n in in_window}, "elements are not inside the AXWindow")
        titles = {n.get("AXTitle"): n for n in in_window if n.get("AXRole") == "AXMenuBarItem"}
        expect({"File", "View"} <= titles.keys(), f"menu bar items: {list(titles)}")
        h, b, t, s, bold = nodes[HEADING], nodes[BODY], nodes[TITLE], nodes[SUBMIT], nodes[BOLD]
        expect(h.get("AXRole") == "AXHeading" and h.get("AXValue") == 1 and h.get("AXDescription") == "Accessibility Demo" and h.get("AXRoleDescription") == "heading", f"heading: {h}")
        expect(b.get("AXRole") == "AXTextArea" and b.get("AXValue") == "Hello café" and b.get("AXDescription") == "Document body" and b.get("AXNumberOfCharacters") == 10, f"body: {b}")
        expect(t.get("AXRole") == "AXTextField" and t.get("AXValue") == "Draft" and t.get("AXDescription") == "Document title", f"title field: {t}")
        expect(s.get("AXRole") == "AXButton" and s.get("AXDescription") == "Submit" and "AXPress" in s.get("actions", []), f"submit: {s}")
        expect(bold.get("AXRole") == "AXCheckBox" and bold.get("AXSubrole") == "AXToggle" and bold.get("AXValue") == 0, f"bold: {bold}")
        for n in (h, b, t, s, bold):
            f = n.get("AXFrame") or {}
            expect(f.get("w", 0) > 0 and f.get("h", 0) > 0, f"frame: {n}")
        geometry = check_geometry(nodes, window, driver_tree(sock_path), {k: v for k, v in titles.items() if k})
        (evidence / "native-geometry.json").write_text(json.dumps(geometry, indent=2))
        step("native", "tree", geometry=geometry["content_origin"])

        # The node contract, as AppKit's accessibility server reports it.
        expect(h.get("settable") == [] and h.get("actions") == [], f"heading settable/actions: {h.get('settable')} {h.get('actions')}")
        expect(set(b.get("settable", [])) == {"AXValue", "AXFocused", "AXSelectedTextRange", "AXSelectedText"}, f"body settable: {b.get('settable')}")
        expect(s.get("settable") == ["AXFocused"] and bold.get("settable") == ["AXFocused"], f"button settable: {s.get('settable')} {bold.get('settable')}")
        step("native", "contract", heading=h.get("settable"), body=sorted(b.get("settable")), button=s.get("settable"))

        observer = subprocess.Popen([str(client_path), "observe", str(proc.pid), "60", BODY, SUBMIT, HEADING, BOLD], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        notes = LineReader(observer.stdout, "observer")
        started = json.loads(notes.wait_for(lambda l: '"observing"' in l, 10, "observer start"))
        # Each observer must sit on the node it was asked for: found by its
        # identifier, answering that identifier and its role, and accepting
        # the registrations the checks below wait on.
        registered = {r["requested"]: r for r in started.get("registered", [])}
        for ident in (BODY, SUBMIT, HEADING, BOLD):
            r = registered.get(ident) or {}
            res = r.get("results") or {}
            expect(r.get("found") and r.get("identifier") == ident and res.get("AXValueChanged") == 0 and res.get("AXUIElementDestroyed") == 0,
                   f"observer registration for {ident}: {r}")
        step("native", "observers", registered={k: {"role": v.get("role"), "results": v.get("results")} for k, v in registered.items()})

        # Writes to the read-only heading: compared with AppKit's own
        # read-only label (the platform baseline), and checked against the
        # app's underlying state, not only what AX reports. A write the
        # heading does not accept must change nothing: no rebuild (driver
        # frame_serial), no element text, no commit or action, no focus. Its
        # AX result must match what AppKit returns for its stock label,
        # which is a platform no-op (kAXErrorSuccess) or an AX error.
        before = driver_tree(sock_path)
        heading_writes = {}
        for args in (("set-value", HEADING, "hijack"), ("focus", HEADING), ("set-range", HEADING, 0, 1)):
            code, doc = c.run(*args, expect_ok=False)
            heading_writes[args[0]] = {"exit": code, "ax_error": doc.get("ax_error", 0 if doc.get("ok") else None)}
        expect(proc.poll() is None, f"the fixture exited after a refused write: {err.lines[-20:]}")
        time.sleep(0.4)
        after = driver_tree(sock_path)
        texts = lambda t: {el["role"]: el["text"] for el in t["elements"]}
        expect(after["frame_serial"] == before["frame_serial"], f"a refused write rebuilt the frame: {before['frame_serial']} -> {after['frame_serial']}")
        expect(texts(after) == texts(before), "a refused write changed element text")
        expect(out.count("COMMIT") == 0 and out.count("ACTION") == 0, f"a refused write reached the app: {out.lines}")
        h2 = c.element(HEADING)
        expect(h2.get("AXValue") == 1 and h2.get("AXDescription") == "Accessibility Demo" and h2.get("AXFocused") is False, f"heading changed: {h2}")
        focused_doc = c.run("focused", expect_ok=False)[1]
        expect((focused_doc.get("focused") or {}).get("AXIdentifier") != HEADING, f"heading took focus: {focused_doc}")
        mismatched = {k: (v["ax_error"], stock["label"][k]["ax_error"]) for k, v in heading_writes.items() if v["ax_error"] != stock["label"][k]["ax_error"]}
        expect(not mismatched, f"heading write results differ from AppKit's stock label (dagda, stock): {mismatched}")
        outcome = "platform-no-op" if all(v["ax_error"] == 0 for v in heading_writes.values()) else "ax-error"
        step("native", "read-only-writes", outcome=outcome, heading=heading_writes, stock_label=stock["label"],
             frame_serial=after["frame_serial"])

        # Writes an editable field rejects: the caller depends on knowing, so
        # each returns an AX error and changes nothing. A line break into the
        # single-line title, and a selection range past the end of the body.
        field_writes = {}
        code, doc = c.run("set-value", TITLE, "two\nlines", expect_ok=False)
        field_writes["title-line-break"] = {"exit": code, "ax_error": doc.get("ax_error", 0 if doc.get("ok") else None)}
        code, doc = c.run("set-range", BODY, 0, 999, expect_ok=False)
        field_writes["body-range-past-end"] = {"exit": code, "ax_error": doc.get("ax_error", 0 if doc.get("ok") else None)}
        time.sleep(0.4)
        after2 = driver_tree(sock_path)
        expect(all(isinstance(v["ax_error"], int) and v["ax_error"] < 0 for v in field_writes.values()), f"rejected field writes reported success: {field_writes}")
        expect(texts(after2) == texts(before) and out.count("COMMIT") == 0, f"a rejected field write changed the app: {out.lines}")
        expect(c.element(TITLE).get("AXValue") == "Draft", "title changed")
        step("native", "field-write-rejection", writes=field_writes, stock_field_line_break=stock["field"]["set-value-line-break"])

        # Focus.
        c.run("focus", BODY)
        c.poll("body AXFocused", lambda: c.element(BODY).get("AXFocused") is True)
        c.poll("application AXFocusedUIElement", lambda: c.run("focused")[1]["focused"].get("AXIdentifier") == BODY)
        notes.wait_for(lambda l: "AXFocusedUIElementChanged" in l and BODY in l, 5, "AXFocusedUIElementChanged for the body")
        step("native", "focus")

        # Selection in UTF-16 units.
        c.run("set-range", BODY, 6, 4)
        # set-range is applied on a later frame and each attribute is read on
        # its own, so wait until the range and the text agree in one snapshot.
        sel = c.poll("selection café", lambda: (lambda e: e if e.get("AXSelectedText") == "café" and e.get("AXSelectedTextRange") == {"location": 6, "length": 4} else None)(c.element(BODY)))
        expect(sel["AXSelectedTextRange"] == {"location": 6, "length": 4}, f"range: {sel}")
        notes.wait_for(lambda l: "AXSelectedTextChanged" in l, 5, "AXSelectedTextChanged")
        step("native", "selection", range=sel["AXSelectedTextRange"])

        # Value -> on_commit, with typing feedback.
        c.run("set-value", BODY, "Hello café!")
        commit = out.wait_for(lambda l: l.startswith("COMMIT id=2"), 5, "COMMIT")
        expect(commit == "COMMIT id=2 text=Hello café!", f"commit: {commit}")
        typed = json.loads(notes.wait_for(lambda l: "AXValueChanged" in l and BODY in l and "AXTextChangeValues" in l, 5, "typing user info"))
        expect(typed["info"]["AXTextChangeValues"][0] == {"AXTextEditType": 3, "AXTextChangeValue": "!"}, f"typing: {typed}")
        c.poll("AXValue after commit", lambda: c.element(BODY).get("AXValue") == "Hello café!")
        step("native", "value-commit", commit=commit, notification=typed["info"])

        c.run("set-value", BODY, "Hi 😀 there")
        out.wait_for(lambda l: l == "COMMIT id=2 text=Hi 😀 there", 5, "astral COMMIT")
        c.run("set-range", BODY, 3, 2)
        astral = c.poll("astral selection", lambda: (lambda e: e if e.get("AXSelectedText") == "😀" and e.get("AXSelectedTextRange") == {"location": 3, "length": 2} else None)(c.element(BODY)))
        expect(astral["AXNumberOfCharacters"] == 11, f"astral: {astral}")
        c.run("set-range", BODY, 4, 0)
        c.poll("caret inside a surrogate pair rounds down", lambda: c.element(BODY)["AXSelectedTextRange"] == {"location": 3, "length": 0})
        # AXRangeForIndex: the grapheme under each UTF-16 index, through the
        # AX server. An index on either surrogate half of 😀 (3, 4) or inside a
        # ZWJ sequence names the whole grapheme, never an empty range.
        def ranges_for(text):
            got = {}
            for i in range(len(text.encode("utf-16-le")) // 2 + 1):
                r = c.run("range-for-index", BODY, i)[1]["range"]
                got[i] = (r["location"], r["length"])
            return got
        hi_ranges = ranges_for("Hi 😀 there")
        want = {i: (i, 1) for i in range(11)}
        want.update({3: (3, 2), 4: (3, 2), 5: (5, 1), 11: (11, 0)})
        expect(hi_ranges == want, f"AXRangeForIndex over 'Hi 😀 there': {hi_ranges}, want {want}")
        zwj = "A\U0001F469\u200D\U0001F4BBB"  # A 👩‍💻 B: 1 + 5 + 1 UTF-16 units
        c.run("set-value", BODY, zwj)
        out.wait_for(lambda l: l == f"COMMIT id=2 text={zwj}", 5, "ZWJ COMMIT")
        c.poll("ZWJ text", lambda: c.element(BODY).get("AXNumberOfCharacters") == 7)
        zwj_ranges = ranges_for(zwj)
        want_zwj = {0: (0, 1), **{i: (1, 5) for i in range(1, 6)}, 6: (6, 1), 7: (7, 0)}
        expect(zwj_ranges == want_zwj, f"AXRangeForIndex over A👩‍💻B: {zwj_ranges}, want {want_zwj}")
        c.run("set-range", BODY, 1, 1)  # ends between 👩's surrogate halves
        zsel = c.poll("selection widened to the ZWJ grapheme",
                      lambda: (lambda e: e if e.get("AXSelectedTextRange") == {"location": 1, "length": 5} else None)(c.element(BODY)))
        step("native", "utf16", astral=astral["AXSelectedTextRange"], range_for_index={"Hi 😀 there": hi_ranges, "A👩‍💻B": zwj_ranges},
             zwj_selection=zsel["AXSelectedTextRange"])

        # Press and toggle.
        c.run("press", SUBMIT)
        expect(out.wait_for(lambda l: l.startswith("ACTION id=4"), 5, "submit ACTION") == "ACTION id=4 origin=Local count=1", f"submit: {out.lines}")
        # The toggle: each press flips the app's state once (its ACTION line),
        # AXValue follows, and the toggle node posts AXValueChanged whose
        # value, read by the observer when the notification arrives, is
        # already the new state.
        def bold_changes(value):
            return [json.loads(l) for l in notes.lines if '"AXValueChanged"' in l and f'"identifier":"{BOLD}"' in l
                    and json.loads(l).get("value") == value]
        toggles = []
        for want, state in ((1, "true"), (0, "false")):
            seen = len(bold_changes(want))
            c.run("press", BOLD)
            line = f"ACTION id=5 origin=Local bold={state}"
            out.wait_for(lambda l, line=line: l == line, 5, line)
            c.poll(f"bold AXValue {want}", lambda want=want: c.element(BOLD).get("AXValue") == want)
            notes.wait_for(lambda l, want=want, seen=seen: len(bold_changes(want)) > seen, 5, f"AXValueChanged on {BOLD} with value {want}")
            toggles.append(bold_changes(want)[-1])
        time.sleep(0.3)
        expect(out.count("ACTION id=4") == 1 and out.count("ACTION id=5") == 2, f"one action per press: {out.lines}")
        step("native", "press", toggle_notifications=[{"value": n["value"], "role": n["role"]} for n in toggles])

        hit = c.run("hit", SUBMIT)[1]["hit"]
        expect(hit.get("AXIdentifier") == SUBMIT, f"hit: {hit}")
        step("native", "hit-test")

        # Menus from the driver overlay.
        c.run("press", "title:File")
        new = c.poll("File > New", lambda: c.element("title:New"))
        save_item = c.element("title:Save")
        expect(new.get("AXRole") == "AXMenuItem" and new.get("AXEnabled") is True and "AXPress" in new.get("actions", []), f"New: {new}")
        expect(save_item.get("AXEnabled") is False and "AXPress" not in save_item.get("actions", []), f"Save: {save_item}")
        focused = c.run("focused")[1]["focused"]
        expect(focused.get("AXTitle") == "New", f"highlighted item is not focused: {focused}")
        # Pressing the disabled Save: compared with AppKit's own disabled
        # menu item (the platform baseline) and checked against the app: its
        # callback never runs, and Save, its actions and the open menu are
        # exactly as before (driver tree of the overlay, highlight, focus).
        menu_before = driver_tree(sock_path)
        commands_before = out.count("ACTION")
        code, doc = c.run("press", "title:Save", expect_ok=False)
        save_press = {"exit": code, "ax_error": doc.get("ax_error", 0 if doc.get("ok") else None)}
        expect(proc.poll() is None, f"the fixture exited after pressing Save: {err.lines[-20:]}")
        time.sleep(0.5)
        menu_after = driver_tree(sock_path)
        expect(out.count("ACTION id=101") == 0 and out.count("ACTION") == commands_before, f"disabled Save dispatched: {out.lines}")
        overlay = lambda t: sorted((el["role"], el["text"], json.dumps(el.get("drawn") or el["bounds"], sort_keys=True)) for el in t["elements"])
        expect(overlay(menu_after) == overlay(menu_before), "pressing Save changed the menu overlay")
        save_after = c.element("title:Save")
        expect(save_after.get("AXEnabled") is False and save_after.get("actions") == [] and save_after.get("settable") == [], f"Save after the press: {save_after}")
        expect(c.element("title:New").get("AXEnabled") is True, "File menu closed or changed after pressing Save")
        expect(c.run("focused")[1]["focused"].get("AXTitle") == "New", "highlight moved after pressing Save")
        expect(save_press["ax_error"] == stock["menu_item"]["disabled"]["ax_error"],
               f"Save AXPress result {save_press} differs from AppKit's disabled menu item {stock['menu_item']['disabled']}")
        save_outcome = "platform-no-op" if save_press["ax_error"] == 0 else "ax-error"
        c.run("press", "title:New")
        expect(out.wait_for(lambda l: l.startswith("ACTION id=100"), 5, "New ACTION") == "ACTION id=100 origin=Local count=1", "New")
        # The run trace attributes AX writes and presses: local input from
        # "accessibility" (shared a11y_action_* helpers), causing the app's
        # callbacks with local origin.
        records = [json.loads(l) for l in run_trace.read_text(encoding="utf-8").splitlines()]
        by_line = {r["line"]: r for r in records}
        def ax_cause(callback, **want):
            for r in records:
                if r["event"] == "callback" and r["callback"] == callback and all(r.get(k) == v for k, v in want.items()):
                    return r, by_line.get(r["cause"]) if r["cause"] else None
            return None, None
        for what, (cb, cause), kinds in (
            ("commit id=2", ax_cause("commit", id=2, text="Hello café!"), ("a11y_text_replace",)),
            ("submit", ax_cause("handle", id=4), ("a11y_activate",)),
            ("File > New", ax_cause("handle", id=100), ("a11y_menu_activate",)),
        ):
            expect(cb is not None and cb["origin"] == "local" and cause is not None
                   and cause["source"] == "accessibility" and cause["kind"] in kinds,
                   f"trace: {what} should be caused by an accessibility {kinds} input: {cb} <- {cause}")
        # The AX replacement moved the field's revision by one: the cause
        # records it before the write, the commit after (fixture revision_of).
        cb, cause = ax_cause("commit", id=2, text="Hello café!")
        expect(isinstance(cause.get("revision"), int) and cb.get("revision") == cause["revision"] + 1,
               f"trace: commit revision {cb.get('revision')} should follow its cause's {cause.get('revision')}")
        # The disabled Save press: no callback ever. If AppKit passed the
        # press to the host (rather than refusing it itself, as it does for an
        # element without AXPress), the trace shows it refused as disabled.
        expect(not any(r["event"] == "callback" and r.get("id") == 101 for r in records), "trace: disabled Save caused a callback")
        save_inputs = [r for r in records if r["event"] == "input" and r.get("source") == "accessibility" and r.get("id") == 101]
        for r in save_inputs:
            refusal = next((x for x in records if x["event"] == "input_refused" and x.get("input_line") == r["line"]), None)
            expect(refusal is not None and refusal["event"] == "input_refused" and refusal["reason"] == "disabled",
                   f"trace: Save press {r} not followed by a disabled refusal: {refusal}")
        (evidence / "run-trace.jsonl").write_text(run_trace.read_text(encoding="utf-8"))
        step("native", "run-trace", records=len(records), save_press_reached_host=bool(save_inputs))
        c.poll("menu closed", lambda: c.run("get", "title:New", expect_ok=False)[0] == 4)
        c.run("press", "title:View")
        wrap = c.poll("View > Word Wrap", lambda: c.element("title:Word Wrap"))
        mark = wrap.get("AXMenuItemMarkChar") or ""
        expect(mark == "\u2713", f"Word Wrap AXMenuItemMarkChar {[f'U+{ord(ch):04X}' for ch in mark]}: {wrap}")
        c.run("press", "title:Word Wrap")
        out.wait_for(lambda l: l == "ACTION id=102 origin=Local word_wrap=false", 5, "Word Wrap ACTION")
        step("native", "menus", save_press=save_press, save_outcome=save_outcome, stock_disabled_item=stock["menu_item"]["disabled"],
             callbacks_for_save=0)

        teardown = stop(proc, err, 7)  # 5 canvas elements + 2 menu-bar items
        expect(not c.run("get", SUBMIT, expect_ok=False)[1].get("ok"), "elements reachable after exit")
        time.sleep(0.5)
        destroyed = sorted({json.loads(l).get("identifier") or "?" for l in notes.lines if "AXUIElementDestroyed" in l})
        step("native", "teardown", line=teardown, destroyed_notifications=destroyed)
        return "pass", ""
    except Failure as e:
        return "fail", str(e)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        if observer is not None:
            observer.terminate()
            try:
                observer.wait(timeout=5)
            except subprocess.TimeoutExpired:
                observer.kill()
            save(evidence, "native-notifications.jsonl", notes.lines)
        (evidence / "native-client-log.json").write_text(json.dumps(log, indent=2, ensure_ascii=False))
        save(evidence, "native-fixture-stdout.txt", out.lines)
        save(evidence, "native-fixture-stderr.txt", err.lines)


def phase_in_process(evidence, app, step):
    proc, out, err = launch(app)
    try:
        out.wait_for(lambda l: l == "READY", 15, "READY")
        final = err.wait_for(lambda l: l.startswith("a11y-appkit: PASS") or l.startswith("a11y-appkit: FAIL"), 30, "self-test result")
        checks = [l for l in err.lines if l.startswith("a11y-appkit: ")]
        if not final.startswith("a11y-appkit: PASS"):
            raise Failure(final)
        for want in ("ACTION id=4 origin=Local count=1", "ACTION id=5 origin=Local bold=true", "ACTION id=100 origin=Local count=1",
                     "ACTION id=102 origin=Local word_wrap=false", "COMMIT id=2 text=Hello café!"):
            out.wait_for(lambda l, w=want: l == w, 3, want)
        expect(out.count("ACTION id=101") == 0 and out.count("COMMIT") == 1, f"unexpected dispatch: {out.lines}")
        teardown = stop(proc, err, 7)
        step("in-process", "appkit", checks=len(checks) - 1, result=final, teardown=teardown)
        return "pass", ""
    except Failure as e:
        return "fail", str(e)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        save(evidence, "inprocess-fixture-stdout.txt", out.lines)
        save(evidence, "inprocess-fixture-stderr.txt", err.lines)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--evidence", default=str(ROOT / "build" / "macos-ax"))
    ap.add_argument("--allow-tcc-skip", action="store_true")
    args = ap.parse_args()
    if sys.platform != "darwin":
        print("macOS only")
        return 2
    evidence = Path(args.evidence)
    evidence.mkdir(parents=True, exist_ok=True)
    bin_dir = evidence / "bin"
    app = build(bin_dir, selftest=False)
    selftest_app = build(bin_dir, selftest=True)
    client = build_client(bin_dir)
    stock = build_stock(bin_dir)

    steps = []

    def step(phase, name, **data):
        steps.append({"phase": phase, "step": name, **data})
        print(f"PASS {phase}/{name}" + (f" {json.dumps(data, ensure_ascii=False)}" if data else ""), flush=True)

    in_process, in_process_why = phase_in_process(evidence, selftest_app, step)
    native, native_why = phase_native(evidence, client, app, stock, step)
    if native == "pass":
        native, native_why = phase_idle_wake(evidence, client, app, step)
    result = {"native_ax": native, "native_ax_detail": native_why, "in_process_appkit": in_process,
              "in_process_appkit_detail": in_process_why, "steps": steps}
    (evidence / "result.json").write_text(json.dumps(result, indent=2, ensure_ascii=False))

    labels = {"pass": "PASS (external AXUIElement client, AXIsProcessTrusted=true)",
              "tcc-skip": "TCC SKIP (not trusted for accessibility; external client could not read the app)",
              "fail": "FAIL"}
    print(f"RESULT native-ax: {labels[native]} {native_why}".rstrip(), flush=True)
    print(f"RESULT in-process-appkit: {in_process.upper()} {in_process_why}".rstrip(), flush=True)
    if GH:
        kind = {"pass": "notice", "tcc-skip": "warning", "fail": "error"}[native]
        print(f"::{kind} title=native-ax {native}::{labels[native]} {native_why}".rstrip())
        print(f"::{'notice' if in_process == 'pass' else 'error'} title=in-process-appkit {in_process}::{in_process_why or 'AppKit accessibility API walked from NSApp in-process'}")
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if summary:
            with open(summary, "a") as f:
                f.write("### macOS accessibility\n\n| phase | outcome | detail |\n|---|---|---|\n")
                f.write(f"| native-ax (external AXUIElement) | **{native}** | {native_why} |\n")
                f.write(f"| in-process-appkit | **{in_process}** | {in_process_why} |\n")
    if in_process != "pass" or native == "fail":
        return 1
    if native == "tcc-skip":
        return 0 if args.allow_tcc_skip else 3
    return 0


if __name__ == "__main__":
    sys.exit(main())
