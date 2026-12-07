#!/usr/bin/env python3
"""Acceptance for #261: focus, caret/selection and scroll survive `dagda dev`
restarts, restored by stable ID before the first present.

Two real dev projects outside the repository:
  para    a copy of examples/paragraph-interleaving. The writer field is
          focused with a directional selection over "OLD" (anchor 6,
          caret 9 in the edit trace); a heading edit restarts the app and
          the same field, anchor and caret must be back. A second edit
          removes the writer element: the app restarts, the missing ID is
          skipped, and focus is not on the removed field.
  scroll  a generated scroll-container app. The driver sets offset y=200;
          an edit restarts and the offset is unchanged; an edit that
          shrinks the content to 300 restarts and the offset is clamped
          to the new maximum (140).

Usage: dev_restore_test.py CLI DAGDA_CLIENT [PARENT_DIR]
POSIX only; SDL_VIDEODRIVER defaults to dummy.
"""

import json
import os
import runpy
import signal
import subprocess
import sys
import tempfile
import time

H = runpy.run_path(os.path.join(os.path.dirname(os.path.abspath(__file__)), "dev_loop_test.py"))
Dev, client, element, wait_text, edit, fail = H["Dev"], H["client"], H["element"], H["wait_text"], H["edit"], H["fail"]
REPO = H["REPO"]


def project(work, name, source_text):
    proj = os.path.join(work, name)
    os.makedirs(os.path.join(proj, "src"))
    with open(os.path.join(proj, "dagda.json"), "w") as f:
        json.dump({"format": 1, "name": name, "package": "src", "dagda": REPO}, f)
    main = os.path.join(proj, "src", "main.odin")
    with open(main, "w") as f:
        f.write(source_text)
    return proj, main


def focus_roles(dc, sock):
    reply = client(dc, sock, "raw", '{"op":"focus"}')
    return [e["role"] for e in reply["path"]], reply


def last_edit(trace_path, field=3, after=0):
    """(caret, anchor, line index) of the last EDIT line at index >= after.

    Gating on `after` (the line count before a restart) proves the new
    process produced the state: stale lines from the previous process can
    never satisfy a post-restart check."""
    last, idx = None, -1
    try:
        f = open(trace_path)
    except OSError:
        return -1, -1, -1  # not traced yet; callers poll until their deadline
    with f:
        for i, line in enumerate(f):
            if i >= after and line.startswith("EDIT ") and f"field={field} " in line:
                last, idx = line, i
    if last is None:
        return -1, -1, -1
    kv = dict(t.split("=", 1) for t in last.split()[2:] if "=" in t)
    return int(kv["caret"]), int(kv["anchor"]), idx


def fresh_edit(trace_path, field=3):
    """(caret, anchor) from the fresh process's seq=1 EDIT line, or (-1,-1).

    Each process truncates the trace and restarts seq at 1, so a seq=1
    line can only have been written by the process now running."""
    got = (-1, -1)
    try:
        with open(trace_path) as f:
            for line in f:
                if line.startswith("EDIT seq=1 ") and f"field={field} " in line:
                    kv = dict(t.split("=", 1) for t in line.split()[2:] if "=" in t)
                    got = (int(kv["caret"]), int(kv["anchor"]))
    except OSError:
        pass
    return got


def stop(dev):
    os.killpg(dev.proc.pid, signal.SIGINT)
    if dev.proc.wait(60) != 0:
        fail("dev did not exit 0 after Ctrl+C")


SCROLL_APP = r'''
package main

import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

State :: struct {
	elements: [30]dagda.Canvas_Element,
	rows:     [30]dagda.Object_Id,
	containers: [1]dagda.Scroll_Container,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	for i in 0 ..< 30 {
		s.elements[i] = {info = {id = s.rows[i], role = "row"}, kind = .Button, text = "Row", bounds = {0, f32(i) * 32, 260, 32}}
	}
	s.containers = {{id = 100, role = "pane", viewport = {20, 40, 280, 160}, content_size = {280, CONTENT_H}, child_ids = s.rows[:]}}
	return {size = {320, 240}, elements = s.elements[:]}
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s: State
	for i in 0 ..< 30 { s.rows[i] = dagda.Object_Id(1000 + i) }
	os.exit(sdlhost.run({title = "Scroll Restore", width = 320, height = 240, user_data = &s,
		canvas = canvas, scroll_containers = s.containers[:]}, opts))
}
'''


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(2)
    cli = os.path.abspath(sys.argv[1])
    dc = os.path.abspath(sys.argv[2])
    work = tempfile.mkdtemp(prefix="dagda-devrestore-", dir=os.path.abspath(sys.argv[3]) if len(sys.argv) > 3 else None)

    # --- paragraph-interleaving: focus + directional caret/selection ---
    with open(os.path.join(REPO, "examples/paragraph-interleaving/main.odin")) as f:
        para_src = f.read()
    proj, main_odin = project(work, "para", para_src)
    sock = os.path.join(work, "para.sock")
    trace = os.path.join(work, "trace.txt")
    dev = Dev(cli, proj, sock, {"DAGDA_EDIT_TRACE": trace})
    try:
        dev.expect(lambda l: l == f"Listening {sock}", "para socket", 300)
        writer = element(dc, sock, "paragraph.writer")
        b = writer["bounds"]
        dev.send(f"click {b['x'] + 20} {b['y'] + 20}", "click")
        for cmd in ("key ctrl+a", "key left", "key right", "key right", "key right",
                    "key right", "key right", "key right", "key shift+right",
                    "key shift+right", "key shift+right"):
            dev.send(cmd, "key")
        deadline = time.monotonic() + 15
        while True:
            caret, anchor, _ = last_edit(trace)
            if (caret, anchor) == (9, 6):
                break
            if time.monotonic() > deadline:
                fail(f"pre-restart selection caret={caret} anchor={anchor}, want 9/6")
            time.sleep(0.1)
        # The pre-restart process must have traced past seq=1, so a seq=1
        # line after the restart can only come from the new process.
        with open(trace) as f:
            seqs = [int(l.split()[1].split("=")[1]) for l in f if l.startswith("EDIT seq=")]
        if not seqs or max(seqs) <= 1:
            fail(f"pre-restart trace never passed seq=1: {seqs}")
        roles, _ = focus_roles(dc, sock)
        if roles != ["paragraph.writer"]:
            fail(f"pre-restart focus {roles}")

        edit(main_odin, '"Report",', '"Report v2",')
        dev.expect(lambda l: "restarted in" in l, "para restart", 180)
        dev.expect(lambda l: l == f"Listening {sock}", "para socket after restart", 60)
        wait_text(dc, sock, "heading", "Report v2")
        # Focus and the directional selection are restored before we look.
        deadline = time.monotonic() + 30
        while True:
            roles, _ = focus_roles(dc, sock)
            if roles == ["paragraph.writer"]:
                break
            if time.monotonic() > deadline:
                fail(f"focus after restart: {roles}")
            time.sleep(0.1)
        deadline = time.monotonic() + 15
        while True:
            caret, anchor = fresh_edit(trace)
            if (caret, anchor) == (9, 6):
                break
            if time.monotonic() > deadline:
                fail(f"restored selection caret={caret} anchor={anchor}, want 9/6 traced by the new process (seq=1)")
            time.sleep(0.1)
        print("para: focus and directional selection (anchor 6, caret 9) restored", flush=True)

        # An edit that removes the focused element: restart, ID skipped.
        edit(main_odin, "order := [?]dagda.Object_Id{HEADING, FIRST, INSERTED, WRITER}",
             "order := [?]dagda.Object_Id{HEADING, FIRST, INSERTED}")
        dev.expect(lambda l: "restarted in" in l, "para restart without writer", 180)
        dev.expect(lambda l: l == f"Listening {sock}", "para socket after removal", 60)
        wait_text(dc, sock, "heading", "Report v2")
        roles, _ = focus_roles(dc, sock)
        if "paragraph.writer" in roles:
            fail(f"removed field kept focus: {roles}")
        print(f"para: removed focused element skipped, focus now {roles}", flush=True)
    finally:
        stop(dev)

    # --- scroll container: offset restored, then clamped ---
    proj2, main2 = project(work, "scroll-app", SCROLL_APP.replace("CONTENT_H", "960"))
    sock2 = os.path.join(work, "scroll.sock")
    dev2 = Dev(cli, proj2, sock2)
    try:
        dev2.expect(lambda l: l == f"Listening {sock2}", "scroll socket", 300)

        def scroll_y():
            reply = client(dc, sock2, "raw", '{"op":"scroll","id":100}')
            return reply["container"]["offset"]["y"]

        client(dc, sock2, "raw", '{"op":"scroll-set","id":100,"x":0,"y":200}')
        if scroll_y() != 200:
            fail(f"scroll-set did not take: {scroll_y()}")
        edit(main2, '"Scroll Restore"', '"Scroll Restore v2"')
        dev2.expect(lambda l: "restarted in" in l, "scroll restart", 180)
        dev2.expect(lambda l: l == f"Listening {sock2}", "scroll socket after restart", 60)
        deadline = time.monotonic() + 30
        while scroll_y() != 200:
            if time.monotonic() > deadline:
                fail(f"scroll after restart: {scroll_y()}, want 200")
            time.sleep(0.1)
        print("scroll: offset 200 restored across restart", flush=True)

        edit(main2, "{280, 960}", "{280, 300}")
        dev2.expect(lambda l: "restarted in" in l, "scroll shrink restart", 180)
        dev2.expect(lambda l: l == f"Listening {sock2}", "scroll socket after shrink", 60)
        deadline = time.monotonic() + 30
        while scroll_y() != 140:
            if time.monotonic() > deadline:
                fail(f"scroll after shrink: {scroll_y()}, want clamped 140")
            time.sleep(0.1)
        print("scroll: offset clamped to 140 for the shrunk content", flush=True)
    finally:
        stop(dev2)

    print("DEV RESTORE: PASS", flush=True)


if __name__ == "__main__":
    main()
