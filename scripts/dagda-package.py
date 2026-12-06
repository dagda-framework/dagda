#!/usr/bin/env python3
"""Bundle a Dagda app for distribution. See docs/packaging.md.

    python3 scripts/dagda-package.py linux   --manifest app/package.json --binary build/app
    python3 scripts/dagda-package.py macos   --manifest app/package.json --binary build/app
    python  scripts/dagda-package.py windows --manifest app/package.json --binary build/app.exe --dll-dir C:/vcpkg/installed/x64-windows/bin
"""
import sys
from pathlib import Path

if sys.version_info < (3, 9):
    sys.exit("dagda-package needs Python 3.9 or newer")
sys.path.insert(0, str(Path(__file__).resolve().parent))

from dagda_package.cli import main  # noqa: E402

if __name__ == "__main__":
    sys.exit(main())
