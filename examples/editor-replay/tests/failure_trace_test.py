#!/usr/bin/env python3
"""A deliberately failed assertion is identifiable from the saved evidence alone.

Runs the replay with --inject-failure and checks that summary.json names the
assertion, that trace.jsonl's record at summary["trace_seq_of_failure"] is that
assertion's FAIL marked injected, that no other assertion failed, that failure
evidence (frame and screenshot) was captured, and that the fixture document is
byte-for-byte the one the trace header recorded (the document contract is not
changed to provoke the failure).
"""
import hashlib
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
REPLAY = ROOT / "examples/editor-replay/tests/replay.py"
FIXTURE = ROOT / "examples/editor-replay/fixtures/document.json"
TARGET = "A07.writer-commits-once"


def main() -> int:
    before = hashlib.sha256(FIXTURE.read_bytes()).hexdigest()
    with tempfile.TemporaryDirectory(prefix="dagda-replay-fail.") as tmp:
        out = Path(tmp) / "evidence"
        proc = subprocess.run([sys.executable, str(REPLAY), "--out", str(out), "--inject-failure", TARGET],
                              cwd=ROOT, capture_output=True, text=True, timeout=300)
        assert proc.returncode == 1, (proc.returncode, proc.stdout[-2000:], proc.stderr[-2000:])
        assert f"FAILED {TARGET} (injected)" in proc.stderr, proc.stderr[-2000:]
        summary = json.loads((out / "summary.json").read_text(encoding="utf-8"))
        assert summary["status"] == "FAIL" and summary["failed_assertion"] == TARGET and summary["injected"], summary
        records = [json.loads(line) for line in (out / "trace.jsonl").read_text(encoding="utf-8").splitlines()]
        by_seq = {r["seq"]: r for r in records}
        failing = by_seq[summary["trace_seq_of_failure"]]
        assert failing["kind"] == "assert" and failing["id"] == TARGET, failing
        assert failing["status"] == "FAIL" and failing["injected"] is True, failing
        fails = [r["id"] for r in records if r["kind"] == "assert" and r["status"] != "pass"]
        assert fails == [TARGET], fails
        assert all(r["status"] == "pass" for r in records if r["kind"] == "assert" and r["seq"] < failing["seq"])
        assert records[-1]["kind"] == "result" and records[-1]["failed_assertion"] == TARGET, records[-1]
        header = next(r for r in records if r["kind"] == "header")
        assert header["injected_failure"] == TARGET and header["fixture"]["sha256"] == before, header
        assert (out / "frame-final.json").exists() and (out / "screenshot-failure.png").exists()
    assert hashlib.sha256(FIXTURE.read_bytes()).hexdigest() == before
    print(f"Injected failure {TARGET} is identified at trace seq {failing['seq']}; fixture unchanged.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
