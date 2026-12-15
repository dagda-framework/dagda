#!/usr/bin/env python3
"""Verify SHA-256 digests, local patch records, and license files for vendored image decoders (#344)."""

import hashlib
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
MANIFEST = Path(__file__).resolve().parent / "SOURCES.json"


def main() -> int:
    data = json.loads(MANIFEST.read_text(encoding="utf-8"))
    patched_files = 0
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
            patches = f.get("patches")
            if patches:
                if not f.get("upstream_sha256"):
                    print(f"FAIL: {f['path']}: patched file missing upstream_sha256", file=sys.stderr)
                    return 1
                for p in patches:
                    if not p.get("location") or not p.get("reason"):
                        print(f"FAIL: {f['path']}: patch entry must record location and reason", file=sys.stderr)
                        return 1
                patched_files += 1
    print(f"ok: verified {len(data['decoders'])} vendored image decoders ({patched_files} patched with provenance)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
