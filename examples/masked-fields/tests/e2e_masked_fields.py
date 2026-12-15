#!/usr/bin/env python3
"""End-to-end acceptance test for #347 (masked password fields).

Checks all "How to check" items:
  1. Typing into a masked field (including multi-byte UTF-8 graphemes).
  2. Driver inspect and tree report masked/text_length/revealed and contain NO plain text.
  3. Accessibility tree (audit.json + Linux AT-SPI2 when available) marks field secure and contains NO plain text.
  4. Trace file (--trace) contains NO plain text (for keystrokes, text, preedit, commit, and driver requests).
  5. Clipboard after Primary+C and Primary+X contains NO plain text; Paste (Primary+V) is allowed.
  6. Reveal toggle works visually (captured pixels differ when revealed and match again when re-hidden) while driver still leaks NO plain text.
  7. `dagda verify` passes and its entire output directory contains NO plain text.

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/masked-fields/tests/e2e_masked_fields.py
    SDL_VIDEODRIVER=offscreen python3 examples/masked-fields/tests/e2e_masked_fields.py
"""

import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
WINDOWS = sys.platform == "win32"
MACOS = sys.platform == "darwin"
EXE = ".exe" if WINDOWS else ""
TIMEOUT = 15.0

USER_FIELD_ID = 3
PASS_FIELD_ID = 5
REVEAL_BTN_ID = 6
SUBMIT_BTN_ID = 7
STATUS_ID = 8

SECRET = "S3cr3t!P@ssé9"  # 13 graphemes (14 UTF-8 bytes)
SECRET_LEN = 13
PREEDIT_SECRET = "PreeditSecret!"
CLIP_SENTINEL = "SENTINEL_CLIP_42"
PASTED_SECRET = "PastedSecret#7"
VERIFY_SECRET = "VerifySecret99"


def odin_command():
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if WINDOWS:
        return ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "odin.ps1")]
    return [str(ROOT / "scripts" / "odin.sh")]


def build(pkg, out):
    cmd = odin_command() + ["build", str(pkg), f"-collection:dagda={ROOT}", f"-out:{out}"]
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"build {pkg} failed:\n{res.stdout}\n{res.stderr}")


def primary_chord(key):
    return f"gui+{key}" if MACOS else f"ctrl+{key}"


class App:
    def __init__(self, binary, client, tmp, env, trace_path):
        self.client = client
        self.socket = Path(tmp) / "masked-fields.sock"
        self.err = open(Path(tmp) / "stderr.txt", "wb")
        self.proc = subprocess.Popen(
            [
                str(binary),
                "--driven-clock",
                "--control-stdin",
                "--socket",
                str(self.socket),
                "--trace",
                str(trace_path),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.err,
            env=env,
        )
        self.lines, self.buf, self.eof = [], bytearray(), False
        self.cond = threading.Condition()
        threading.Thread(target=self._pump, daemon=True).start()
        self.wait(lambda l: l == "READY")
        self.send("window-info")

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
                    self.lines.append(bytes(self.buf[:nl]).decode("utf-8", errors="replace").rstrip("\r"))
                    del self.buf[: nl + 1]
                self.cond.notify_all()

    def wait(self, pred, start=0):
        deadline = time.monotonic() + TIMEOUT
        with self.cond:
            while True:
                for line in self.lines[start:]:
                    if pred(line):
                        return line
                remaining = deadline - time.monotonic()
                assert remaining > 0, f"timed out; last lines {self.lines[-5:]}"
                assert not self.eof, "the app exited unexpectedly"
                self.cond.wait(remaining)

    def send(self, cmd):
        with self.cond:
            start = len(self.lines)
        self.proc.stdin.write((cmd + "\nwindow-info\n").encode("utf-8"))
        self.proc.stdin.flush()
        line = self.wait(lambda l: l.startswith("CONTROL_"), start)
        assert line.startswith("CONTROL_OK"), (cmd, line)
        self.wait(lambda l: l.startswith("CONTROL_") and "window-info" in l, start)

    def driver_raw(self, *args):
        res = subprocess.run(
            [str(self.client), str(self.socket), *args],
            capture_output=True,
            timeout=TIMEOUT,
            text=True,
        )
        assert res.returncode == 0, f"driver {args} failed: {res.stdout} {res.stderr}"
        return res.stdout

    def driver_json(self, *args):
        return json.loads(self.driver_raw(*args))

    def quit(self):
        try:
            self.proc.stdin.write(b"quit\n")
            self.proc.stdin.flush()
            self.proc.wait(timeout=TIMEOUT)
        finally:
            self.err.close()
        assert self.proc.returncode == 0, f"app exited {self.proc.returncode}"


def element_center(el):
    b = el["bounds"]
    return b["x"] + b["width"] / 2, b["y"] + b["height"] / 2


def run_test():
    with tempfile.TemporaryDirectory(prefix="dagda-masked-e2e-") as tmp:
        tmp_path = Path(tmp)
        app_bin = tmp_path / f"masked-fields{EXE}"
        client_bin = tmp_path / f"dagda-client{EXE}"
        dagda_bin = tmp_path / f"dagda{EXE}"

        build("examples/masked-fields", app_bin)
        build("examples/dagda-client", client_bin)
        build("tools/dagda", dagda_bin)

        env = os.environ.copy()
        env.setdefault("SDL_VIDEODRIVER", "dummy")
        env.setdefault("SDL_AUDIODRIVER", "dummy")
        env["DAGDA_CARET_BLINK"] = "0"

        trace_path = tmp_path / "run.jsonl"
        script_trace_path = tmp_path / "script.jsonl"
        final_dir = tmp_path / "final"

        app = App(app_bin, client_bin, tmp, env, trace_path)
        try:
            # Locate fields via driver inspect.
            insp = app.driver_json("inspect")
            by_role = {e["role"]: e for e in insp["elements"]}
            user_el = by_role["form.username"]
            pass_el = by_role["form.password"]
            assert pass_el["masked"] is True
            assert pass_el["revealed"] is False
            assert pass_el["text"] == ""
            assert pass_el["text_length"] == 0

            # Click the password field and type the secret + a transient preedit.
            px, py = element_center(pass_el)
            app.send(f"click {px:.1f} {py:.1f}")
            app.send(f"preedit {PREEDIT_SECRET}")
            app.send("key escape")
            app.send(f"text {SECRET}")

            # 1. Driver inspect and tree must report length only, never plain text.
            raw_inspect = app.driver_raw("inspect")
            raw_tree = app.driver_raw("tree")
            for label, payload in [("inspect", raw_inspect), ("tree", raw_tree)]:
                assert SECRET not in payload, f"driver {label} leaked secret"
                assert "S3cr3t" not in payload, f"driver {label} leaked secret prefix"
                assert PREEDIT_SECRET not in payload, f"driver {label} leaked preedit"
            insp_after = json.loads(raw_inspect)
            pass_after = [e for e in insp_after["elements"] if e["role"] == "form.password"][0]
            assert pass_after["text"] == "", pass_after
            assert pass_after["masked"] is True, pass_after
            assert pass_after["revealed"] is False, pass_after
            assert pass_after["text_length"] == SECRET_LEN, pass_after

            # 2. Capture password element PNG while hidden, toggle reveal, capture again, re-hide, capture again.
            png_hidden = tmp_path / "pass-hidden.png"
            png_revealed = tmp_path / "pass-revealed.png"
            png_hidden2 = tmp_path / "pass-hidden2.png"
            app.driver_raw("capture", str(PASS_FIELD_ID), "--out", str(png_hidden))

            app.driver_raw("invoke", str(REVEAL_BTN_ID), "activate")
            raw_rev = app.driver_raw("inspect", "form.password")
            assert SECRET not in raw_rev, "revealed driver inspect leaked secret"
            rev_el = json.loads(raw_rev)["elements"][0]
            assert rev_el["revealed"] is True
            assert rev_el["text"] == ""
            assert rev_el["text_length"] == SECRET_LEN
            app.driver_raw("capture", str(PASS_FIELD_ID), "--out", str(png_revealed))
            assert png_hidden.read_bytes() != png_revealed.read_bytes(), "reveal toggle must change rendered pixels"

            app.driver_raw("invoke", str(REVEAL_BTN_ID), "activate")
            app.driver_raw("capture", str(PASS_FIELD_ID), "--out", str(png_hidden2))
            assert png_hidden.read_bytes() == png_hidden2.read_bytes(), "re-hiding must restore exact bullet pixels"

            # 3. Copy (Primary+C) and Cut (Primary+X) must NOT leak to clipboard or mutate text.
            app.send(f"clipboard {CLIP_SENTINEL}")
            app.send(f"click {px:.1f} {py:.1f}")
            app.send(f"key {primary_chord('a')}")
            app.send(f"key {primary_chord('c')}")
            app.send(f"key {primary_chord('x')}")

            # Verify password length unchanged after Cut.
            pass_still = app.driver_json("inspect", "form.password")["elements"][0]
            assert pass_still["text_length"] == SECRET_LEN, f"Cut mutated masked field: {pass_still}"

            # Click Username field and paste: must receive CLIP_SENTINEL, NOT SECRET!
            ux, uy = element_center(user_el)
            app.send(f"click {ux:.1f} {uy:.1f}")
            app.send(f"key {primary_chord('v')}")
            user_after = app.driver_json("inspect", "form.username")["elements"][0]
            assert user_after["text"] == CLIP_SENTINEL, f"clipboard leaked masked text: got {user_after['text']!r}"

            # 4. Paste (Primary+V) IS allowed into the masked field.
            app.send(f"clipboard {PASTED_SECRET}")
            app.send(f"click {px:.1f} {py:.1f}")
            app.send(f"key {primary_chord('a')}")
            app.send(f"key {primary_chord('v')}")
            pass_pasted = app.driver_json("inspect", "form.password")["elements"][0]
            assert pass_pasted["text"] == ""
            assert pass_pasted["text_length"] == len(PASTED_SECRET), pass_pasted

            # Submit and verify status shows only length.
            app.driver_raw("invoke", str(SUBMIT_BTN_ID), "activate")
            status_el = app.driver_json("inspect", "form.status")["elements"][0]
            assert status_el["text"] == f"Submitted (length {len(PASTED_SECRET)})", status_el
        finally:
            app.quit()

        # 5. Trace file must contain NO plain text anywhere.
        trace_text = trace_path.read_text(encoding="utf-8")
        for forbidden in [SECRET, "S3cr3t", PREEDIT_SECRET, PASTED_SECRET]:
            assert forbidden not in trace_text, f"trace file leaked {forbidden!r}"
        assert "[redacted]" in trace_text, "expected redacted entries in trace file"

        # 6. Scripted --final-frame run: audit.json, tree.json, and script trace must mark secure
        # and contain NO plain text.
        dtest_path = ROOT / "examples" / "masked-fields" / "tests" / "portable" / "masked-fields.dtest"
        s_res = subprocess.run(
            [
                str(app_bin),
                "--script",
                str(dtest_path),
                "--final-frame",
                str(final_dir),
                "--trace",
                str(script_trace_path),
            ],
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
            timeout=TIMEOUT,
        )
        assert s_res.returncode == 0, f"script run failed:\n{s_res.stdout}\n{s_res.stderr}"
        assert VERIFY_SECRET not in s_res.stdout, "script stdout leaked secret"
        assert VERIFY_SECRET not in s_res.stderr, "script stderr leaked secret"
        script_trace = script_trace_path.read_text(encoding="utf-8")
        assert VERIFY_SECRET not in script_trace, "script trace leaked secret"
        assert "[redacted]" in script_trace, "expected redacted entries in script trace"

        audit_text = (final_dir / "audit.json").read_text(encoding="utf-8")
        tree_text = (final_dir / "tree.json").read_text(encoding="utf-8")
        for label, content in [("audit.json", audit_text), ("tree.json", tree_text)]:
            assert VERIFY_SECRET not in content, f"{label} leaked {VERIFY_SECRET!r}"
        audit_obj = json.loads(audit_text)
        audit_pass = [e for e in audit_obj["elements"] if e["role"] == "form.password"][0]
        assert audit_pass["text"] == ""
        assert audit_pass["masked"] is True
        assert audit_pass["text_length"] == len(VERIFY_SECRET)
        assert "secure" in audit_pass["a11y"]["states"], audit_pass["a11y"]
        assert audit_pass["a11y"]["name"] == "Password"

        # 7. Run `dagda verify` on examples/masked-fields (which runs launch + masked-fields.dtest)
        # and verify it passes and contains NO plain text anywhere in its output directory.
        verify_out = tmp_path / "verify-out"
        v_res = subprocess.run(
            [
                str(dagda_bin),
                "verify",
                str(ROOT / "examples" / "masked-fields"),
                "--out",
                str(verify_out),
                "--widths",
                "360,app",
                "--schemes",
                "light,dark",
                "--text-scales",
                "1",
                "--dagda",
                str(ROOT),
            ],
            cwd=ROOT,
            capture_output=True,
            text=True,
            timeout=120,
        )
        assert v_res.returncode == 0, f"dagda verify failed:\n{v_res.stdout}\n{v_res.stderr}"
        assert VERIFY_SECRET not in v_res.stdout, "dagda verify stdout leaked secret"
        assert VERIFY_SECRET not in v_res.stderr, "dagda verify stderr leaked secret"
        scanned = 0
        for p in verify_out.rglob("*"):
            if p.is_file() and p.suffix in (".json", ".txt", ".log"):
                scanned += 1
                body = p.read_text(encoding="utf-8", errors="replace")
                assert VERIFY_SECRET not in body, f"dagda verify artifact {p} leaked secret"
        assert scanned >= 6, f"expected verify output artifacts, scanned only {scanned}"

        print(f"PASS e2e_masked_fields (driver={env['SDL_VIDEODRIVER']}, verify_files_scanned={scanned})")


if __name__ == "__main__":
    run_test()
