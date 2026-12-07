#!/usr/bin/env python3
"""Native-provider smoke for #158: examples/spell-check with
DAGDA_SPELL_PROVIDER=platform, so only the platform checker (Enchant on
Linux, NSSpellChecker on macOS, the Windows Spell Checking API) may answer.
The first frame's tree must name that provider (not "bundled") and mark the
example's misspellings, and leave "Dagda" (the app's own word) unmarked.

Needs an installed English dictionary (CI installs hunspell-en-us on Linux;
macOS and Windows ship one).

Usage:
    SDL_VIDEODRIVER=dummy python3 examples/spell-check/tests/native_smoke.py
"""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from e2e_spell_check import WINDOWS, build  # noqa: E402

EXPECTED = {"windows": WINDOWS, "macos": sys.platform == "darwin", "enchant": sys.platform.startswith("linux")}


def main():
    env = dict(os.environ, DAGDA_SPELL_PROVIDER="platform")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory() as tmp:
        binary = build("spell-check", tmp, "SPELL_CHECK_BIN")
        tree = Path(tmp) / "tree.json"
        subprocess.run([str(binary), "--tree", str(tree)], env=env, check=True, timeout=60, stdout=subprocess.DEVNULL)
        data = json.loads(tree.read_text(encoding="utf-8"))
    fields = {}
    def walk(n):
        if isinstance(n, dict):
            if "spelling" in n:
                fields[n.get("role")] = n["spelling"]
            for v in n.values():
                walk(v)
        elif isinstance(n, list):
            for v in n:
                walk(v)
    walk(data)
    title, body = fields.get("spell.title"), fields.get("spell.body")
    assert title and body, fields
    provider = title["provider"]
    family = provider.split(":")[0]
    assert family in EXPECTED and EXPECTED[family], f"provider {provider!r} is not this platform's"
    words = [w["word"] for w in title["misspelled"] + body["misspelled"]]
    for w in ("Recieve", "Teh", "Definately", "speling"):
        assert w in words, (w, words)
    assert "Dagda" not in words, words
    print(f"native: provider={provider} misspelled={words}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
