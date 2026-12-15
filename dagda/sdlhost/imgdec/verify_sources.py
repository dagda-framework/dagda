#!/usr/bin/env python3
"""Verify SHA-256 digests and license files for vendored image decoders (#344)."""

import hashlib
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
MANIFEST = Path(__file__).resolve().parent / "SOURCES.json"


def main() -> int:
    data = json.loads(MANIFEST.read_text(encoding="utf-8"))
    for dec in data["decoders"]:
        lic = ROOT / dec["license_file"]
        if not lic.is_file():
            print(f"FAIL: missing license file {dec['license_file']} for {dec['name']}", file=sys.stderr)
            return 1
        for f in dec["files"]:
            path = ROOT / f["path"]
            if not path.is_file():
                print(f"FAIL: missing vendored file {f['path']}", file=sys.stderr)
                return 1
            got = hashlib.sha256(path.read_bytes()).hexdigest()
            if got != f["sha256"]:
                print(f"FAIL: {f['path']}: sha256 {got} != expected {f['sha256']}", file=sys.stderr)
                return 1
    print(f"ok: verified {len(data['decoders'])} vendored image decoders")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
