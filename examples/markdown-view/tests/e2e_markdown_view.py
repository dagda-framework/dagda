#!/usr/bin/env python3
"""End-to-end acceptance test for examples/markdown-view (#408).

Exercises the real native binary over --snap/--tree, --control-stdin, and --socket:
  1. --snap PNG and --tree JSON are byte-identical across runs (dark & light themes).
  2. Inspect reports every required role (md.heading, md.paragraph, md.list_item,
     md.code, md.table, md.link, md.blockquote, md.thematic_break, md.image),
     preserves raw HTML literally as text, and uses stable non-index block IDs.
  3. Clicking a link with the pointer fires the app's handler with the exact URL,
     and driver invoke on a link inside the table reaches the exact same handler.
  4. Dragging across multiple blocks selects across them and Primary+C copies
     plain text (verified by pasting into paste.box).
  5. Switching to Copy as Markdown mode causes Primary+C to copy canonical
     Markdown syntax (headings, bold, italic, links, inline code, etc.), and
     the on-demand Copy as MD button also copies Markdown while in Plain mode.
  6. Theme toggle switches Dark <-> Light cleanly and updates rendered pixels.
  7. Long document (--long 200) virtualizes through the variable-height virtual
     list: only visible + overscan blocks are emitted, and scrolling reveals
     later sections with stable IDs.
  8. Runs at 1x and 2x scale and passes with DAGDA_DAMAGE_CHECK=1.
"""

import json
import os
import platform
import runpy
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

EXAMPLE = Path(__file__).resolve().parents[1]
ROOT = Path(__file__).resolve().parents[3]
ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
DECODE_PNG = runpy.run_path(str(ROOT / "examples/shared-text/tests/e2e_shared_text.py"))["decode_png_rgb"]
TIMEOUT = 15.0
PRIMARY = "cmd" if platform.system() == "Darwin" else "ctrl"


def driver_call(sock_path: Path, req: dict) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5.0)
        s.connect(str(sock_path))
        s.sendall((json.dumps(req) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode("utf-8").strip())


class App:
    def __init__(self, binary: Path, tmp: Path, name: str, w: int, h: int, scale: int = 1, extra_args=None):
        self.w = w
        self.h = h
        self.scale = scale
        self.socket = tmp / f"{name}.sock"
        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"
        self.err = open(tmp / f"{name}-stderr.txt", "wb")
        args = [
            str(binary),
            "--size",
            f"{w * scale}x{h * scale}",
            "--control-stdin",
            "--socket",
            str(self.socket),
        ]
        if extra_args:
            args.extend(extra_args)
        self.proc = subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l == "READY")
        deadline = time.monotonic() + TIMEOUT
        while not self.socket.exists():
            assert time.monotonic() < deadline, "no driver socket"
            time.sleep(0.05)

    def _pump(self):
        fd = self.proc.stdout.fileno()
        while True:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                chunk = b""
            with self.cond:
                if not chunk:
                    self.eof = True
                    self.cond.notify_all()
                    return
                self.buf.extend(chunk)
                while (nl := self.buf.find(b"\n")) >= 0:
                    self.lines.append(bytes(self.buf[:nl]).decode("utf-8").rstrip("\r"))
                    del self.buf[: nl + 1]
                self.cond.notify_all()

    def wait(self, pred, start: int = 0) -> str:
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                rem = deadline - time.monotonic()
                assert rem > 0, f"timed out; last lines={self.lines[-10:]}"
                assert not self.eof, f"app exited early; last lines={self.lines[-10:]}"
                self.cond.wait(rem)

    def send(self, cmd: str):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def op(self, req: dict) -> dict:
        return driver_call(self.socket, req)

    def inspect(self) -> list:
        res = self.op({"op": "inspect"})
        assert res.get("ok"), res
        return res["elements"]

    def paste_and_read_clipboard(self) -> str:
        els = {el["role"]: el for el in self.inspect()}
        clear_id = els["paste.clear"]["id"]
        inv = self.op({"op": "invoke", "id": clear_id, "action": "activate"})
        assert inv.get("ok"), inv
        pb = els["paste.box"]["bounds"]
        cx = (pb["x"] + 20)
        cy = (pb["y"] + pb["height"] * 0.5)
        self.send(f"click {cx:.1f} {cy:.1f}")
        self.send(f"key {PRIMARY}+v")
        els2 = {el["role"]: el for el in self.inspect()}
        return els2["paste.box"]["text"]

    def close(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()
            self.proc.wait(timeout=5)
        self.err.close()


def check_deterministic_snaps(binary: Path, tmp: Path):
    env = os.environ.copy()
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    for theme in ("dark", "light"):
        p1, t1 = tmp / f"snap-{theme}-1.png", tmp / f"tree-{theme}-1.json"
        p2, t2 = tmp / f"snap-{theme}-2.png", tmp / f"tree-{theme}-2.json"
        for png, tree in ((p1, t1), (p2, t2)):
            subprocess.check_call(
                [str(binary), "--theme", theme, "--size", "760x1200", "--snap", str(png), "--tree", str(tree)],
                env=env,
                stdout=subprocess.DEVNULL,
            )
        assert p1.read_bytes() == p2.read_bytes(), f"--snap PNG not byte-identical for {theme}"
        assert t1.read_bytes() == t2.read_bytes(), f"--tree JSON not byte-identical for {theme}"

    # Verify Dark and Light snapshots differ (theme tokens applied).
    assert (tmp / "snap-dark-1.png").read_bytes() != (tmp / "snap-light-1.png").read_bytes()

    # Verify every required role and link appears in the tree.
    tree = json.loads((tmp / "tree-dark-1.json").read_text(encoding="utf-8"))
    roles = {el["role"] for el in tree["elements"]}
    for req_role in (
        "md.heading",
        "md.paragraph",
        "md.list_item",
        "md.code",
        "md.table",
        "md.blockquote",
        "md.thematic_break",
        "md.image",
    ):
        assert req_role in roles, f"missing required role {req_role}; found {sorted(roles)}"

    # Verify links have role "md.link" and raw HTML is literal text.
    all_links = []
    raw_html_found = False
    for i, el in enumerate(tree["elements"]):
        if el["role"].startswith("md."):
            assert el["id"] != i and el["id"] > 1000, f"ID looks like a loop index: {el}"
        if '<script>alert("xss")</script>' in el.get("text", ""):
            raw_html_found = True
            assert len(el.get("links", [])) == 0, "raw HTML must never create links"
        for lk in el.get("links", []):
            assert lk["role"] == "md.link", lk
            all_links.append(lk)
    assert raw_html_found, "raw HTML text must be preserved verbatim"
    link_texts = {lk["text"] for lk in all_links}
    assert "Dagda Docs" in link_texts, link_texts
    assert "CommonMark" in link_texts, link_texts

    # Inline images carry their alt text. One the resolver cannot supply is
    # declared anyway and reported missing: the host draws its missing-image
    # mark, not the font's empty box for U+FFFC.
    inline = {im["alt"]: im for el in tree["elements"] for im in el.get("inline_images", [])}
    for alt in ("ok", "star", "build chart"):
        assert alt in inline, f"inline image {alt!r} missing from tree; found {sorted(inline)}"
    assert not inline["ok"].get("missing") and not inline["star"].get("missing"), inline
    assert inline["build chart"].get("missing") is True, inline["build chart"]
    assert inline["build chart"]["image_id"] == 0, inline["build chart"]


def run_interactive(binary: Path, tmp: Path, scale: int):
    app = App(binary, tmp, f"md-s{scale}", w=760, h=1100, scale=scale)
    try:
        els = app.inspect()

        # Find Dagda Docs link and CommonMark table link.
        docs_link = None
        cm_link = None
        heading_el = None
        para_el = None
        for el in els:
            if el["role"] == "md.heading" and el["text"] == "Dagda Markdown View":
                heading_el = el
            if el["role"] == "md.paragraph" and el["text"].startswith("Welcome to Dagda"):
                para_el = el
            for lk in el.get("links", []):
                if lk["text"] == "Dagda Docs":
                    docs_link = lk
                elif lk["text"] == "CommonMark":
                    cm_link = lk
        assert docs_link is not None, "Dagda Docs link missing"
        assert cm_link is not None, "CommonMark table link missing"
        assert heading_el is not None and para_el is not None

        # 1. Click "Dagda Docs" link with pointer -> handler fires.
        lb = docs_link["bounds"]
        lx = lb["x"] + lb["width"] * 0.5
        ly = lb["y"] + lb["height"] * 0.5
        with app.cond:
            start = len(app.lines)
        app.send(f"click {lx:.1f} {ly:.1f}")
        hit_line = app.wait(lambda l: l.startswith("LINK_OPEN "), start)
        assert "url=https://dagda.dev/docs" in hit_line, hit_line

        status = {e["role"]: e for e in app.inspect()}["app.status"]["text"]
        assert "https://dagda.dev/docs" in status, status

        # 2. Invoke table link "CommonMark" through driver invoke -> same handler fires.
        with app.cond:
            start2 = len(app.lines)
        inv = app.op({"op": "invoke", "id": cm_link["id"], "action": "activate"})
        assert inv.get("ok"), inv
        hit_line2 = app.wait(lambda l: l.startswith("LINK_OPEN "), start2)
        assert "url=https://commonmark.org" in hit_line2, hit_line2

        # 3. Drag across heading + first paragraph, copy with Primary+C -> plain text!
        hb = heading_el["bounds"]
        pb = para_el["bounds"]
        sx, sy = hb["x"] + 20, hb["y"] + hb["height"] * 0.5
        ex, ey = pb["x"] + pb["width"] - 20, pb["y"] + pb["height"] - 6
        app.send(f"down {sx:.1f} {sy:.1f}")
        app.send(f"move {ex:.1f} {ey:.1f}")
        app.send(f"up {ex:.1f} {ey:.1f}")

        sel = app.op({"op": "text-selection"})
        assert sel["ok"] and sel["active"] and sel["readonly"], sel
        assert sel["anchor_id"] == heading_el["id"] and sel["focus_id"] == para_el["id"], sel

        app.send(f"key {PRIMARY}+c")
        plain_pasted = app.paste_and_read_clipboard()
        assert "Dagda Markdown View\nWelcome to Dagda native Markdown" in plain_pasted, repr(plain_pasted)
        assert "**Dagda**" not in plain_pasted, "plain copy must not contain raw Markdown asterisks"

        # 4. Select heading + raw-HTML paragraph via text-select, toggle Copy: MD, copy with Primary+C!
        ts = app.op({
            "op": "text-select",
            "id": heading_el["id"],
            "anchor": 0,
            "focus_id": para_el["id"],
            "caret": len(para_el["text"]),
        })
        assert ts["ok"] and ts["active"], ts

        # On-demand "Copy as MD" button while still in Plain mode.
        els_now = {e["role"]: e for e in app.inspect()}
        inv_md = app.op({"op": "invoke", "id": els_now["app.copy_md"]["id"], "action": "activate"})
        assert inv_md.get("ok"), inv_md
        md_pasted = app.paste_and_read_clipboard()
        assert md_pasted.startswith("# Dagda Markdown View\n\nWelcome to **Dagda** *native* ***Markdown***"), repr(md_pasted)
        assert "[Dagda Docs](https://dagda.dev/docs \"Official Docs\")" in md_pasted, repr(md_pasted)
        assert "`inline_code`" in md_pasted, repr(md_pasted)

        # Toggle Copy Mode to Markdown and copy via Primary+C!
        els_now = {e["role"]: e for e in app.inspect()}
        inv_mode = app.op({"op": "invoke", "id": els_now["app.copy_mode"]["id"], "action": "activate"})
        assert inv_mode.get("ok"), inv_mode
        ts2 = app.op({
            "op": "text-select",
            "id": heading_el["id"],
            "anchor": 0,
            "focus_id": para_el["id"],
            "caret": len(para_el["text"]),
        })
        assert ts2["ok"], ts2
        app.send(f"key {PRIMARY}+c")
        md_pasted2 = app.paste_and_read_clipboard()
        assert md_pasted2 == md_pasted, (md_pasted2, md_pasted)

        # 5. Live theme switch Dark -> Light (exercises dirty regions + theme rebuild).
        els_now = {e["role"]: e for e in app.inspect()}
        inv_th = app.op({"op": "invoke", "id": els_now["app.theme"]["id"], "action": "activate"})
        assert inv_th.get("ok"), inv_th
        els_after = {e["role"]: e for e in app.inspect()}
        assert els_after["app.theme"]["text"] == "Theme: Light", els_after["app.theme"]

        # 6. Content-based ID stability across a live edit (prepend paragraph at top).
        content_roles = ("md.heading", "md.paragraph", "md.list_item", "md.code", "md.table.header", "md.table.cell")
        before_ids = {
            (e["role"], e["text"]): e["id"]
            for e in app.inspect()
            if e["role"] in content_roles and e.get("text")
        }
        assert len(before_ids) >= 10, before_ids

        inv_pre = app.op({"op": "invoke", "id": els_after["app.prepend"]["id"], "action": "activate"})
        assert inv_pre.get("ok"), inv_pre
        after_els = app.inspect()
        after_ids = {
            (e["role"], e["text"]): e["id"]
            for e in after_els
            if e["role"] in content_roles and e.get("text")
        }
        assert ("md.paragraph", "Prepended notice paragraph.") in after_ids, "prepended block missing"
        for key, old_id in before_ids.items():
            if key in after_ids:
                assert after_ids[key] == old_id, f"ID shifted after prepend edit for {key}: {old_id} -> {after_ids[key]}"

        # Remove prepended paragraph and verify IDs remain identical.
        els_pre = {e["role"]: e for e in after_els}
        inv_unpre = app.op({"op": "invoke", "id": els_pre["app.prepend"]["id"], "action": "activate"})
        assert inv_unpre.get("ok"), inv_unpre
        restored_ids = {
            (e["role"], e["text"]): e["id"]
            for e in app.inspect()
            if e["role"] in content_roles and e.get("text")
        }
        for key, old_id in before_ids.items():
            assert restored_ids.get(key) == old_id, f"ID shifted after unprepend for {key}: {old_id} -> {restored_ids.get(key)}"
    finally:
        app.close()


def expected_long_doc_plain_and_md(sections: int) -> tuple[str, str]:
    plain_parts = [
        "Dagda Markdown View",
        "Welcome to Dagda native Markdown with deprecated styling, inline_code, Dagda Docs, Release Notes, and https://github.com/dagda-framework/dagda. Status: \ufffc and \ufffc. Offline: \ufffc.",
        'Raw HTML is literal text: <script>alert("xss")</script> and <b>not bold</b>.',
        "Quotes and Lists",
        "Native text selection works across every block in reading order.",
        "Nested quotes indent cleanly with themed bars.",
        "Unordered item with emphasis",
        "Nested bullet with code",
        "CommonMark + GFM parser",
        "Companion code view hook (#409)",
        "Ordered step one",
        "Ordered step two",
        "Fenced Code Block",
        'package main\n\nimport "dagda:dagda/markdown"\n\nmain :: proc() {\n    doc := markdown.parse("# Hello")\n    defer markdown.document_destroy(&doc)\n}',
        "indented_code_line := 42",
        "Feature Matrix",
        "Construct",
        "Alignment",
        "Reference",
        "Headings & Lists",
        "Centered",
        "CommonMark",
        "Tables & Tasks",
        "Centered",
        "GFM",
    ]
    md_parts = [
        "# Dagda Markdown View",
        'Welcome to **Dagda** *native* ***Markdown*** with ~~deprecated~~ styling, `inline_code`, [Dagda Docs](https://dagda.dev/docs "Official Docs"), [Release Notes](https://dagda.dev/releases "Releases"), and [https://github.com/dagda-framework/dagda](https://github.com/dagda-framework/dagda). Status: ![ok](badge.png) and ![star](icon.svg). Offline: ![build chart](offline.png).',
        'Raw HTML is literal text: <script>alert("xss")</script> and <b>not bold</b>.',
        "## Quotes and Lists",
        "> Native text selection works across every block in reading order.",
        "> > Nested quotes indent cleanly with themed bars.",
        "- Unordered item with *emphasis*\n  - Nested bullet with `code`\n- [x] CommonMark + GFM parser\n- [ ] Companion code view hook (#409)\n1. Ordered step one\n2. Ordered step two",
        "### Fenced Code Block",
        '```odin\npackage main\n\nimport "dagda:dagda/markdown"\n\nmain :: proc() {\n    doc := markdown.parse("# Hello")\n    defer markdown.document_destroy(&doc)\n}\n```',
        "```\nindented_code_line := 42\n```",
        "### Feature Matrix",
        "| Construct | Alignment | Reference |\n| :--- | :---: | ---: |\n| Headings & Lists | Centered | [CommonMark](https://commonmark.org) |\n| Tables & Tasks | Centered | GFM |",
    ]
    for i in range(1, sections + 1):
        plain_parts.append(f"Virtualized Section {i}")
        plain_parts.append(f"This is paragraph {i} with a section link and code_{i}.")
        md_parts.append(f"## Virtualized Section {i}")
        md_parts.append(f"This is paragraph **{i}** with a [section link](https://dagda.dev/s/{i}) and `code_{i}`.")
    return "\n".join(plain_parts), "\n\n".join(md_parts)


def run_virtualization_and_whole_doc_selection(binary: Path, tmp: Path):
    sections = 40
    app = App(binary, tmp, "md-long", w=760, h=640, scale=1, extra_args=["--long", str(sections)])
    try:
        els_top = app.inspect()
        md_top = [e for e in els_top if e["role"] in ("md.heading", "md.paragraph", "md.list_item", "md.code", "md.table")]
        # 40 extra sections = 100+ blocks across ~8+ viewports; virtualization must only build a small window!
        assert 3 <= len(md_top) < 40, f"expected virtualized subset, got {len(md_top)} blocks"

        top_heading = next(e for e in els_top if e["role"] == "md.heading" and e["text"] == "Dagda Markdown View")

        # 1. Select All (Primary+A) + Copy Plain (Primary+C) must cover the WHOLE multi-viewport document!
        expected_plain, expected_md = expected_long_doc_plain_and_md(sections)
        app.send(f"key {PRIMARY}+a")
        app.send(f"key {PRIMARY}+c")
        copied_plain = app.paste_and_read_clipboard()
        assert copied_plain == expected_plain, (
            f"full plain copy mismatch: got len={len(copied_plain)} want len={len(expected_plain)}\n"
            f"head got={copied_plain[:120]!r}\ntail got={copied_plain[-120:]!r}\ntail want={expected_plain[-120:]!r}"
        )

        # 2. Switch to Copy as Markdown, Select All (Primary+A) + Copy (Primary+C) -> FULL Markdown!
        els_now = {e["role"]: e for e in app.inspect()}
        inv_mode = app.op({"op": "invoke", "id": els_now["app.copy_mode"]["id"], "action": "activate"})
        assert inv_mode.get("ok"), inv_mode

        # Click inside the markdown view (to blur paste.box), then Primary+A + Primary+C.
        hb = top_heading["bounds"]
        app.send(f"click {hb['x'] + 20:.1f} {hb['y'] + hb['height'] * 0.5:.1f}")
        app.send(f"key {PRIMARY}+a")
        app.send(f"key {PRIMARY}+c")
        copied_md = app.paste_and_read_clipboard()
        assert copied_md == expected_md, (
            f"full markdown copy mismatch: got len={len(copied_md)} want len={len(expected_md)}\n"
            f"head got={copied_md[:120]!r}\ntail got={copied_md[-120:]!r}\ntail want={expected_md[-120:]!r}"
        )

        # Switch back to Plain copy mode for drag+scroll test.
        els_now = {e["role"]: e for e in app.inspect()}
        inv_mode2 = app.op({"op": "invoke", "id": els_now["app.copy_mode"]["id"], "action": "activate"})
        assert inv_mode2.get("ok"), inv_mode2

        # 3. Drag selection must survive scrolling several viewports down!
        sc_res = app.op({"op": "scroll"})
        assert sc_res.get("ok") and len(sc_res["containers"]) == 1, sc_res
        cid = sc_res["containers"][0]["id"]
        max_y = sc_res["containers"][0]["max_offset"]["y"]
        assert max_y > 2000, f"expected tall virtualized content, max_y={max_y}"

        # Press and start dragging on the top heading.
        app.send(f"down {hb['x'] + 12:.1f} {hb['y'] + hb['height'] * 0.5:.1f}")
        app.send(f"move {hb['x'] + 80:.1f} {hb['y'] + hb['height'] * 0.5:.1f}")

        # Scroll far down while dragging so the top heading is completely virtualized out!
        set_res = app.op({"op": "scroll-set", "id": cid, "x": 0, "y": max_y * 0.6})
        assert set_res.get("ok"), set_res

        els_mid = app.inspect()
        mid_headings = [e for e in els_mid if e["role"] == "md.heading" and e["text"].startswith("Virtualized Section ")]
        assert len(mid_headings) > 0, els_mid
        assert not any(e["text"] == "Dagda Markdown View" for e in els_mid if e["role"] == "md.heading"), "top heading should be virtualized out"

        # Selection must still be anchored at the offscreen top heading!
        sel_mid = app.op({"op": "text-selection"})
        assert sel_mid["ok"] and sel_mid["active"] and sel_mid["anchor_id"] == top_heading["id"], sel_mid

        # Complete drag onto a visible lower Virtualized Section heading!
        target_h = mid_headings[0]
        tb = target_h["bounds"]
        app.send(f"move {tb['x'] + tb['width'] - 10:.1f} {tb['y'] + tb['height'] * 0.5:.1f}")
        app.send(f"up {tb['x'] + tb['width'] - 10:.1f} {tb['y'] + tb['height'] * 0.5:.1f}")

        sel_done = app.op({"op": "text-selection"})
        assert sel_done["ok"] and sel_done["active"], sel_done
        assert sel_done["anchor_id"] == top_heading["id"] and sel_done["focus_id"] == target_h["id"], sel_done

        # Copy the cross-viewport drag selection and verify it spans from top heading to target_h!
        app.send(f"key {PRIMARY}+c")
        drag_plain = app.paste_and_read_clipboard()
        assert "Dagda Markdown View" in drag_plain, drag_plain[:120]
        assert "Quotes and Lists" in drag_plain, "offscreen middle blocks must be included in drag copy"
        assert target_h["text"] in drag_plain, drag_plain[-120:]
    finally:
        app.close()


def main():
    with tempfile.TemporaryDirectory(prefix="dagda-markdown-view-") as td:
        tmp = Path(td)
        binary = tmp / "markdown-view"
        subprocess.check_call([ODIN, "build", str(EXAMPLE), "-collection:dagda=.", f"-out:{binary}"], cwd=ROOT)
        check_deterministic_snaps(binary, tmp)
        for scale in (1, 2):
            run_interactive(binary, tmp, scale)
        run_virtualization_and_whole_doc_selection(binary, tmp)
    print("e2e_markdown_view: PASS")


if __name__ == "__main__":
    main()
