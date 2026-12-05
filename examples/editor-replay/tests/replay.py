#!/usr/bin/env python3
"""One-command editor replay: a writer, a collaborator, and a driver on one document.

    python3 examples/editor-replay/tests/replay.py [--out DIR] [--diagnostic-text]
                                                   [--inject-failure ASSERTION_ID]
                                                   [--list-assertions]

Builds examples/editor-replay and examples/dagda-client with the pinned compiler,
starts the window on the fixture document (one heading, one writer paragraph; the
collaborator's paragraph is inserted above the writer during the replay), and
replays the scenario described in examples/editor-replay/README.md.

Evidence goes to --out (default build/editor-replay-evidence):

    trace.jsonl          every input, driver request, bounded wait, and assertion, in order
    app-callbacks.jsonl  the app's own callback log (order, origin, target id, revision)
    frame-initial.json   semantic frame snapshot (driver inspect) before any input
    frame-final.json     semantic frame snapshot at the end (or at the failure)
    screenshot-composing.png  writer mid-preedit after the driver's rename landed
    screenshot-marker.png     caret and marker in the writer paragraph
    screenshot-final.png      end state (screenshot-failure.png instead on a failure)
    summary.json         pass/fail, the failed assertion id, platform, input source

Document text is recorded only with --diagnostic-text. Without it, every text value
in the trace, callback log, and frame snapshots is replaced by its UTF-8 byte length
and FNV-1a 64 digest, and the replay fails (P01) if any fixture or expected text
leaks into those files. The screenshots render the fixture's text as pixels.

All input reaches the window as SDL events injected through --control-stdin; the
host detaches native IME in that mode, so this replay never exercises a native
input method. Every input record says so (source "injected-sdl").

--inject-failure ID forces assertion ID to fail by comparing against a sentinel
instead of its real expectation. The fixture, the app, and the document contract
are unchanged; the trace's failing record carries "injected": true.
"""

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/shared-text/tests"))
from e2e_shared_text import (  # noqa: E402  (Windows-safe process helpers)
    DeadlineLineReader, decode_png_rgb, rgb_close, stop_process,
)

ODIN = os.environ.get("ODIN") or str(ROOT / "scripts" / "odin.sh")
EXE = ".exe" if os.name == "nt" else ""
FIXTURE = ROOT / "examples/editor-replay/fixtures/document.json"
DOC_ROLES = ("heading", "paragraph.collaborator", "paragraph.writer")
INJECTED = "<deliberately-injected-failure>"
INPUT_SOURCE = "injected-sdl"
NATIVE_IME = "not exercised: --control-stdin detaches the host's native IME window"
WAIT_S = 3.0
# The host's primary shortcut modifier: Command on macOS, Control elsewhere.
PRIMARY = "cmd" if sys.platform == "darwin" else "ctrl"

ASSERTIONS = {
    "A01.initial-frame": "fixture loads as heading + writer paragraph with contract ids and roles",
    "A02.collaborator-inserted-above": "collaborator paragraph appears above the writer during its preedit; writer keeps its id",
    "A03.preview-is-read-only": "driver preview succeeds and leaves heading text, revision, and history unchanged",
    "A04.commit-succeeds": "driver commit at the current revision applies once and returns revision+1",
    "A05.stale-returns-current-revision": "stale preview and commit both return Stale_Revision with the current revision",
    "A06.stale-does-not-reach-app": "stale proposals cause no app callback and no document change",
    "A07.writer-commits-once": "composition commits exactly once, to the writer paragraph, with the intended text",
    "A08.focus-and-caret-retained": "a typed marker lands right after the composed text in the writer paragraph",
    "A09.caret-painted-in-writer": "IME area and painted caret are inside the writer paragraph, nowhere else",
    "A10.selective-undo-heading": "app-owned undo of the heading rename keeps the writer's and collaborator's edits",
    "A11.focus-after-undo": "after the driver undo the writer still types at its caret",
    "A12.selective-undo-writer": "keyboard undo in the writer removes only the writer's last edit",
    "A13.callback-order": "app callbacks arrive in the expected order with the expected origins and targets",
    "A14.clean-exit": "the window quits with status 0",
    "P01.no-text-in-default-evidence": "without --diagnostic-text, no document text appears in saved evidence",
}


def fnv1a64(text: str) -> str:
    h = 0xCBF29CE484222325
    for b in text.encode("utf-8"):
        h = ((h ^ b) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"{h:016x}"


class ReplayFailure(Exception):
    def __init__(self, assertion: str, detail: str) -> None:
        super().__init__(detail)
        self.assertion = assertion


class Replay:
    def __init__(self, out: Path, diagnostic: bool, inject: str | None) -> None:
        self.out, self.diagnostic, self.inject = out, diagnostic, inject
        self.trace_path = out / "trace.jsonl"
        self.trace_file = self.trace_path.open("w", encoding="utf-8")
        self.seq = 0
        self.t0 = time.monotonic()
        self.step = "setup"
        self.proc = self.reader = self.sock = self.client = None
        self.failed_seq = None  # seq of the trace record that failed

    # -- trace ---------------------------------------------------------
    def text(self, value: str) -> dict:
        """A document text value as it may be recorded."""
        rec = {"len": len(value.encode("utf-8")), "fnv": fnv1a64(value)}
        if self.diagnostic:
            rec["text"] = value
        return rec

    def record(self, kind: str, **fields) -> dict:
        self.seq += 1
        rec = {"seq": self.seq, "t_ms": round((time.monotonic() - self.t0) * 1000, 1),
               "step": self.step, "kind": kind, **fields}
        self.trace_file.write(json.dumps(rec, ensure_ascii=False) + "\n")
        self.trace_file.flush()
        return rec

    def check(self, aid: str, ok_detail: str, actual, expected, *, text: bool = False) -> None:
        assert aid in ASSERTIONS, aid
        injected = self.inject == aid
        if injected:
            expected = INJECTED
        passed = actual == expected
        show = (lambda v: self.text(v) if isinstance(v, str) else v) if text else (lambda v: v)
        self.record("assert", id=aid, status="pass" if passed else "FAIL", injected=injected,
                    what=ASSERTIONS[aid], detail=ok_detail, expected=show(expected), actual=show(actual))
        if not passed:
            self.failed_seq = self.seq
            raise ReplayFailure(aid, f"{ok_detail} (expected {show(expected)!r}, actual {show(actual)!r})")

    # -- processes -------------------------------------------------------
    def control(self, command: str, text_arg: str | None = None) -> str:
        """Send one injected SDL input/control line; text_arg is redacted in the trace."""
        line = command if text_arg is None else f"{command} {text_arg}"
        self.proc.stdin.write((line + "\n").encode("utf-8"))
        self.proc.stdin.flush()
        reply = self.reader.read_line(f"control {command}", timeout=5.0)
        fields = {"source": INPUT_SOURCE, "command": command, "reply_ok": reply.startswith("CONTROL_OK")}
        if text_arg is not None:
            fields["argument"] = self.text(text_arg)
        elif command.split(" ", 1)[0] in ("window-info", "ime-area"):
            fields["reply"] = reply
        self.record("input" if command.split(" ", 1)[0] in ("click", "key", "preedit", "text") else "control", **fields)
        if not reply.startswith("CONTROL_OK"):
            raise ReplayFailure("control", f"{command!r} -> {reply!r}")
        return reply

    def driver(self, *args, text_arg: str | None = None) -> tuple[int, dict]:
        """Run the separate dagda-client driver process once."""
        argv = [str(self.client), str(self.sock), *map(str, args)]
        if text_arg is not None:
            argv.append(text_arg)
        proc = subprocess.run(argv, capture_output=True, timeout=10)
        reply = json.loads(proc.stdout.decode("utf-8").strip())
        shown = json.loads(json.dumps(reply))
        if isinstance(shown.get("argument"), dict) and "text" in shown["argument"]:
            shown["argument"]["text"] = self.text(shown["argument"]["text"])
        for el in shown.get("elements", []):
            if el.get("role") in DOC_ROLES:
                el["text"] = self.text(el["text"])
        rec = {"process": "dagda-client", "args": list(map(str, args)), "exit": proc.returncode, "reply": shown}
        if text_arg is not None:
            rec["text_argument"] = self.text(text_arg)
        if args[0] != "inspect":
            self.record("driver", **rec)
        return proc.returncode, reply

    def frame(self) -> list[dict]:
        code, reply = self.driver("inspect")
        if code != 0 or not reply.get("ok"):
            raise ReplayFailure("inspect", repr(reply))
        return reply["elements"]

    def by_role(self, elements: list[dict]) -> dict[str, dict]:
        return {el["role"]: el for el in elements}

    def wait(self, what: str, predicate, timeout: float = WAIT_S):
        """Bounded poll of the semantic frame; records timeout, elapsed, and polls."""
        start, polls = time.monotonic(), 0
        while True:
            polls += 1
            roles = self.by_role(self.frame())
            if predicate(roles):
                self.record("wait", what=what, status="ok", timeout_s=timeout, polls=polls,
                            elapsed_ms=round((time.monotonic() - start) * 1000, 1))
                return roles
            if time.monotonic() - start >= timeout:
                self.record("wait", what=what, status="TIMEOUT", timeout_s=timeout, polls=polls,
                            elapsed_ms=round((time.monotonic() - start) * 1000, 1))
                self.failed_seq = self.seq
                raise ReplayFailure(f"wait:{what}", f"not true within {timeout}s")
            time.sleep(0.01)

    def save_frame(self, name: str) -> None:
        elements = self.frame()
        for el in elements:
            if el.get("role") in DOC_ROLES:
                el["text"] = self.text(el["text"])
        path = self.out / name
        path.write_text(json.dumps({"elements": elements}, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        self.record("snapshot", file=name, elements=[{"id": e["id"], "role": e["role"]} for e in elements])

    def screenshot(self, name: str) -> tuple[int, int, bytearray]:
        self.control(f"screenshot {self.out / name}")
        self.record("screenshot", file=name)
        return decode_png_rgb(self.out / name)

    def app_log(self) -> list[dict]:
        path = self.out / "app-callbacks.jsonl"
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


# Matches CARET_COLOR in main.odin.
CARET_AMBER_RGB = (255, 176, 32)


def caret_columns(w: int, h: int, rgb: bytearray, b: dict) -> int:
    """Vertical amber caret columns (>= 6 px tall) painted inside bounds b."""
    x0, x1 = max(0, int(b["x"]) + 2), min(w, int(b["x"] + b["width"]) - 2)
    y0, y1 = max(0, int(b["y"]) + 2), min(h, int(b["y"] + b["height"]) - 2)
    cols = 0
    for x in range(x0, x1):
        if sum(rgb_close((rgb[(y * w + x) * 3], rgb[(y * w + x) * 3 + 1], rgb[(y * w + x) * 3 + 2]),
                         CARET_AMBER_RGB) for y in range(y0, y1)) >= 6:
            cols += 1
    return cols


def scenario(r: Replay, fixture: dict) -> None:
    heading0 = fixture["heading"]["text"]
    writer0 = fixture["writer"]["text"]
    collab0 = fixture["collaborator_insert"]["text"]
    H, C, W = fixture["heading"]["id"], fixture["collaborator_insert"]["id"], fixture["writer"]["id"]
    target_word, composed = "OLD", "café"
    rename = "Offsite plan"
    written = writer0.replace(target_word, composed, 1)

    r.step = "initial"
    r.save_frame("frame-initial.json")
    roles = r.by_role(r.frame())
    r.check("A01.initial-frame", "ids/roles before input",
            sorted((e["id"], e["role"]) for e in roles.values()),
            [(H, "heading"), (W, "paragraph.writer"), (4, "status")])
    r.check("A01.initial-frame", "writer text is the fixture's", roles["paragraph.writer"]["text"], writer0, text=True)
    writer_before = roles["paragraph.writer"]

    r.step = "writer-composes"
    b = writer_before["bounds"]
    r.control(f"click {b['x'] + 20} {b['y'] + 20}")
    r.control(f"key {PRIMARY}+a")
    r.control("key left")
    start = writer0.index(target_word)
    for _ in writer0[:start]:
        r.control("key right")
    for _ in target_word:
        r.control("key shift+right")
    r.control("preedit", "caf")
    r.control("preedit", "cafe")

    r.step = "collaborator-inserts"
    roles = r.wait("collaborator paragraph present and writer moved down",
                   lambda ro: "paragraph.collaborator" in ro
                   and ro["paragraph.writer"]["bounds"]["y"] > writer_before["bounds"]["y"])
    order = [e["role"] for e in sorted(roles.values(), key=lambda e: e["bounds"]["y"])]
    r.check("A02.collaborator-inserted-above", "vertical order", order,
            ["heading", "paragraph.collaborator", "paragraph.writer", "status"])
    r.check("A02.collaborator-inserted-above", "writer id survives the insert", roles["paragraph.writer"]["id"], W)
    r.check("A02.collaborator-inserted-above", "collaborator id", roles["paragraph.collaborator"]["id"], C)
    r.control("preedit", composed)
    r.wait("writer still composing", lambda ro: f"composing={W}" in ro["status"]["text"])

    r.step = "driver-preview"
    code, edits = r.driver("edits", H)
    rev = edits["revision"]
    log_n = len(r.app_log())
    code, preview = r.driver("preview", H, "rename", rev, "text", text_arg=rename)
    r.check("A03.preview-is-read-only", "preview reply", (code, preview.get("ok"), preview.get("revision")), (0, True, rev))
    roles = r.by_role(r.frame())
    r.check("A03.preview-is-read-only", "heading text unchanged", roles["heading"]["text"], heading0, text=True)
    r.check("A03.preview-is-read-only", "heading revision unchanged", r.driver("edits", H)[1]["revision"], rev)
    r.check("A03.preview-is-read-only", "app saw only validate",
            [e["kind"] for e in r.app_log()[log_n:]], ["driver_validate"])

    r.step = "driver-commit"
    code, committed = r.driver("commit", H, "rename", rev, "text", text_arg=rename)
    r.check("A04.commit-succeeds", "commit reply", (code, committed),
            (0, {"ok": True, "id": H, "edit": "rename", "revision": rev + 1}))
    r.wait("heading shows the rename", lambda ro: ro["heading"]["text"] == rename)
    r.screenshot("screenshot-composing.png")

    r.step = "driver-stale"
    current = rev + 1
    log_n = len(r.app_log())
    stale = {"ok": False, "error": "Stale_Revision", "revision": current}
    p_code, p_reply = r.driver("preview", H, "rename", rev, "text", text_arg="Stale proposal")
    c_code, c_reply = r.driver("commit", H, "rename", rev, "text", text_arg="Stale proposal")
    r.check("A05.stale-returns-current-revision", "stale preview", (p_code != 0, p_reply), (True, stale))
    r.check("A05.stale-returns-current-revision", "stale commit", (c_code != 0, c_reply), (True, stale))
    r.check("A06.stale-does-not-reach-app", "no app callbacks", r.app_log()[log_n:], [])
    roles = r.by_role(r.frame())
    r.check("A06.stale-does-not-reach-app", "heading still the accepted rename", roles["heading"]["text"], rename, text=True)

    r.step = "writer-commits"
    r.control("text", composed)
    roles = r.wait("composition ended", lambda ro: "ends=1 composing=0" in ro["status"]["text"])
    r.check("A07.writer-commits-once", "writer text", roles["paragraph.writer"]["text"], written, text=True)
    r.check("A07.writer-commits-once", "collaborator text untouched", roles["paragraph.collaborator"]["text"], collab0, text=True)
    r.check("A07.writer-commits-once", "heading untouched", roles["heading"]["text"], rename, text=True)
    commits = [(e["id"], e["accepted"]) for e in r.app_log() if e["kind"] == "text_commit"]
    r.check("A07.writer-commits-once", "exactly one local commit, to the writer", commits, [(W, True)])

    r.step = "marker"
    r.control("text", "[m1]")
    marked = written.replace(composed, composed + "[m1]", 1)
    roles = r.wait("marker committed", lambda ro: "writer_hist=2" in ro["status"]["text"])
    r.check("A08.focus-and-caret-retained", "marker follows composed text", roles["paragraph.writer"]["text"], marked, text=True)
    area = dict(kv.split("=") for kv in r.control("ime-area").split()[2:])
    wb = roles["paragraph.writer"]["bounds"]
    r.check("A09.caret-painted-in-writer", "IME area inside writer bounds",
            wb["y"] <= int(area["y"]) < wb["y"] + wb["height"], True)
    w, h, rgb = r.screenshot("screenshot-marker.png")
    painted = {role: caret_columns(w, h, rgb, roles[role]["bounds"]) for role in DOC_ROLES}
    r.check("A09.caret-painted-in-writer", "caret columns per element",
            {k: v > 0 for k, v in painted.items()},
            {"heading": False, "paragraph.collaborator": False, "paragraph.writer": True})

    r.step = "selective-undo-heading"
    code, undone = r.driver("commit", H, "undo", current, "none")
    r.check("A10.selective-undo-heading", "undo reply", (code, undone),
            (0, {"ok": True, "id": H, "edit": "undo", "revision": current + 1}))
    roles = r.wait("heading restored", lambda ro: ro["heading"]["text"] == heading0)
    r.check("A10.selective-undo-heading", "writer edits kept", roles["paragraph.writer"]["text"], marked, text=True)
    r.check("A10.selective-undo-heading", "collaborator paragraph kept", roles["paragraph.collaborator"]["text"], collab0, text=True)

    r.step = "focus-after-undo"
    r.control("text", "[m2]")
    marked2 = marked.replace("[m1]", "[m1][m2]", 1)
    roles = r.wait("second marker committed", lambda ro: "writer_hist=3" in ro["status"]["text"])
    r.check("A11.focus-after-undo", "second marker follows the first", roles["paragraph.writer"]["text"], marked2, text=True)

    r.step = "selective-undo-writer"
    r.control(f"key {PRIMARY}+z")
    roles = r.wait("writer undo applied", lambda ro: "writer_hist=2" in ro["status"]["text"])
    r.check("A12.selective-undo-writer", "writer back to one marker", roles["paragraph.writer"]["text"], marked, text=True)
    r.check("A12.selective-undo-writer", "heading unaffected", roles["heading"]["text"], heading0, text=True)
    r.check("A12.selective-undo-writer", "collaborator unaffected", roles["paragraph.collaborator"]["text"], collab0, text=True)

    r.step = "callback-order"
    observed = [(e["kind"], e["origin"], e["id"], e.get("edit"), e.get("result")) for e in r.app_log()]
    expected = [
        ("ready", "app", H, None, None),
        ("composition_start", "local.text-input", W, None, None),
        ("collaborator_insert", "collaborator.worker", C, None, None),
        ("driver_validate", "driver", H, "rename", "Applied"),   # preview
        ("driver_validate", "driver", H, "rename", "Applied"),   # commit precondition
        ("driver_commit", "driver", H, "rename", "Applied"),
        ("text_commit", "local.text-input", W, None, None),       # composed text
        ("composition_end", "local.text-input", W, None, None),
        ("text_commit", "local.text-input", W, None, None),       # [m1]
        ("driver_validate", "driver", H, "undo", "Applied"),
        ("driver_commit", "driver", H, "undo", "Applied"),
        ("text_commit", "local.text-input", W, None, None),       # [m2]
        ("text_undo", "local.undo-key", W, None, None),
    ]
    r.check("A13.callback-order", "app callback sequence", [list(x) for x in observed], [list(x) for x in expected])
    revs = [(e["kind"], e["id"], e["revision"]) for e in r.app_log() if e["kind"] in ("driver_commit", "text_commit", "text_undo")]
    r.check("A13.callback-order", "revision after each mutation", [list(x) for x in revs],
            [["driver_commit", H, 1], ["text_commit", W, 1], ["text_commit", W, 2],
             ["driver_commit", H, 2], ["text_commit", W, 3], ["text_undo", W, 4]])
    r.check("A13.callback-order", "collaborator insert ran off the host thread",
            [e["main_thread"] for e in r.app_log() if e["kind"] == "collaborator_insert"], [False])


def privacy_scan(r: Replay, fixture: dict) -> None:
    """P01: no document text in default evidence (screenshots excepted)."""
    if r.diagnostic:
        r.record("note", id="P01.no-text-in-default-evidence", status="skipped: --diagnostic-text requested")
        return
    secrets = [fixture[k]["text"] for k in ("heading", "collaborator_insert", "writer")]
    secrets += ["Offsite plan", "Stale proposal", "café", "Meet at the"]
    leaks = []
    for path in sorted(r.out.iterdir()):
        if path.suffix in (".json", ".jsonl"):
            body = path.read_text(encoding="utf-8")
            leaks += [f"{path.name}:{s}" for s in secrets if s in body]
    r.check("P01.no-text-in-default-evidence", "files scanned for fixture and expected text",
            [hashlib.sha256(x.encode()).hexdigest()[:12] for x in leaks], [])


def build(out_dir: Path) -> tuple[Path, Path]:
    out_dir.mkdir(parents=True, exist_ok=True)
    app, client = out_dir / f"editor-replay{EXE}", out_dir / f"dagda-client{EXE}"
    for name, path in (("editor-replay", app), ("dagda-client", client)):
        subprocess.check_call([ODIN, "build", f"examples/{name}", "-collection:dagda=.", f"-out:{path}"], cwd=ROOT)
    return app, client


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--out", type=Path, default=ROOT / "build" / "editor-replay-evidence")
    ap.add_argument("--diagnostic-text", action="store_true", help="record document text in the evidence")
    ap.add_argument("--inject-failure", metavar="ASSERTION_ID", help="force this assertion to fail")
    ap.add_argument("--list-assertions", action="store_true")
    args = ap.parse_args()
    if args.list_assertions:
        for aid, what in ASSERTIONS.items():
            print(f"{aid}  {what}")
        return 0
    if args.inject_failure and args.inject_failure not in ASSERTIONS:
        ap.error(f"unknown assertion {args.inject_failure!r}; see --list-assertions")
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    # A steady caret, so a screenshot never lands in the blink's off phase.
    os.environ["DAGDA_CARET_BLINK"] = "0"

    out = args.out.resolve()
    if out.exists():
        # Only ever clear an empty directory or a previous replay's evidence.
        if any(out.iterdir()) and not (out / "trace.jsonl").exists():
            ap.error(f"--out {out} is not empty and holds no previous replay evidence; choose another directory")
        shutil.rmtree(out)
    out.mkdir(parents=True)
    fixture_bytes = FIXTURE.read_bytes()
    fixture = json.loads(fixture_bytes)
    # Private build directory: concurrent replays never share binaries.
    bin_dir = Path(tempfile.mkdtemp(prefix="dagda-replay-bin."))
    app, client = build(bin_dir)

    r = Replay(out, args.diagnostic_text, args.inject_failure)
    r.client = client
    sock_dir = Path(tempfile.mkdtemp(prefix="dagda-replay."))
    os.chmod(sock_dir, 0o700)
    r.sock = sock_dir / "replay.sock"
    failed, detail = None, None
    try:
        cmd = [str(app), "--fixture", str(FIXTURE), "--trace-log", str(out / "app-callbacks.jsonl"),
               "--size", "640x400", "--socket", str(r.sock), "--control-stdin"]
        if args.diagnostic_text:
            cmd.append("--diagnostic-text")
        r.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, cwd=ROOT)
        r.reader = DeadlineLineReader(r.proc.stdout)
        ready = r.reader.read_line("startup", timeout=10.0)
        if ready != f"Listening {r.sock}":
            raise ReplayFailure("startup", repr(ready))
        info = r.control("window-info")
        r.record("header", platform=sys.platform, system=platform.system(), machine=platform.machine(),
                 python=platform.python_version(), sdl=info.split(" ", 2)[2],
                 input={"source": INPUT_SOURCE, "native_ime": NATIVE_IME},
                 fixture={"path": str(FIXTURE.relative_to(ROOT)), "sha256": hashlib.sha256(fixture_bytes).hexdigest()},
                 contract=fixture["contract"], diagnostic_text=args.diagnostic_text,
                 injected_failure=args.inject_failure)
        scenario(r, fixture)
        r.step = "exit"
        r.save_frame("frame-final.json")
        r.screenshot("screenshot-final.png")
        r.control("quit")
        r.check("A14.clean-exit", "window exit status", r.proc.wait(timeout=5), 0)
        privacy_scan(r, fixture)
    except Exception as exc:  # any failure still writes summary.json and a result record
        failed = getattr(exc, "assertion", type(exc).__name__)
        # ReplayFailure details are already redacted; other exceptions may echo
        # control lines that carry typed text, so withhold them by default.
        detail = str(exc) if isinstance(exc, ReplayFailure) or args.diagnostic_text else \
            f"{type(exc).__name__} (detail withheld; rerun with --diagnostic-text)"
        r.record("error", failed_assertion=failed, detail=detail)
        if r.failed_seq is None:
            r.failed_seq = r.seq
        if r.proc is not None and r.proc.poll() is None:
            try:
                r.save_frame("frame-final.json")
                r.screenshot("screenshot-failure.png")
            except Exception as cap:  # evidence capture is best effort after a failure
                r.record("note", text=f"failure evidence capture failed: {type(cap).__name__}")
    finally:
        stop_process(r.proc)
        shutil.rmtree(sock_dir, ignore_errors=True)
        shutil.rmtree(bin_dir, ignore_errors=True)
    status = "pass" if failed is None else "FAIL"
    result = r.record("result", status=status, failed_assertion=failed,
                      injected=failed is not None and failed == args.inject_failure)
    r.trace_file.close()
    summary = {
        "status": status, "failed_assertion": failed, "injected": result["injected"],
        "trace_seq_of_failure": r.failed_seq,
        "platform": {"system": platform.system(), "machine": platform.machine()},
        "sdl_video_driver": os.environ.get("SDL_VIDEODRIVER"),
        "input_source": INPUT_SOURCE, "native_ime": NATIVE_IME,
        "diagnostic_text": args.diagnostic_text,
        "files": sorted(p.name for p in out.iterdir()) + ["summary.json"],
    }
    (out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    if failed:
        print(f"FAILED {failed}{' (injected)' if summary['injected'] else ''}: {detail}", file=sys.stderr)
        print(f"  trace: {r.trace_path} (seq {summary['trace_seq_of_failure']})", file=sys.stderr)
        return 1
    print(f"All editor-replay checks passed. Evidence: {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
