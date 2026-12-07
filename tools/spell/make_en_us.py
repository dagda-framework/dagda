#!/usr/bin/env python3
"""Regenerate dagda/spelldict/en_US.words.gz, the bundled spelling fallback (#158).

The list is SCOWL's official en_US Hunspell speller dictionary (size 60),
expanded to every word form with Hunspell's `unmunch`, and ordered by SCOWL's
size tier (smaller tier = more common word) and then by byte order, so a word's
line number is its rank when suggestions tie on edit distance.

Inputs are pinned by SHA-256; the script refuses anything else. Run it by
hand when the pin changes (it needs the network and `unmunch` from Hunspell),
never in CI:

    python3 tools/spell/make_en_us.py

Output is deterministic: gzip without a name or timestamp, so the same inputs
give byte-identical output. Licence: LICENSES/SCOWL-en_US.txt.
"""
import gzip
import hashlib
import io
import pathlib
import re
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

RELEASE = "rel-2026.02.25"
ZIP_URL = f"https://github.com/en-wl/wordlist/releases/download/{RELEASE}/hunspell-en_US-2026.02.25.zip"
ZIP_SHA256 = "ac8e73310e951d88c52c2cf2ba54ceaca34f8486a81630ac8a75dc5f931179f9"
TIERS_URL = f"https://raw.githubusercontent.com/en-wl/wordlist/{RELEASE}/data/scowl-pre.txt"
TIERS_SHA256 = "c4f5cfaabce46bc6fe151c2aa29b121425aa045a14166ed6daaffe2cc872f0f3"
UNTIERED = 99  # inflections and variants the tier data does not list as headwords

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "dagda" / "spelldict" / "en_US.words.gz"


def fetch(url: str, sha256: str) -> bytes:
    with urllib.request.urlopen(url, timeout=120) as r:
        data = r.read()
    got = hashlib.sha256(data).hexdigest()
    if got != sha256:
        sys.exit(f"{url}: sha256 {got}, expected {sha256}")
    return data


def tiers(text: str) -> dict[str, int]:
    out: dict[str, int] = {}
    for line in text.splitlines():
        m = re.match(r"^(\d+)", line)
        parts = line.split(": ")
        if not m or len(parts) < 2:
            continue
        word = parts[1].split(" <")[0].strip()
        t = int(m.group(1))
        if word not in out or t < out[word]:
            out[word] = t
    return out


def main() -> None:
    archive = zipfile.ZipFile(io.BytesIO(fetch(ZIP_URL, ZIP_SHA256)))
    tier_of = tiers(fetch(TIERS_URL, TIERS_SHA256).decode("utf-8"))
    with tempfile.TemporaryDirectory() as tmp:
        for name in ("en_US.dic", "en_US.aff"):
            (pathlib.Path(tmp) / name).write_bytes(archive.read(name))
        run = subprocess.run(["unmunch", f"{tmp}/en_US.dic", f"{tmp}/en_US.aff"],
                             capture_output=True, timeout=300, check=True)
    words = {w for w in run.stdout.decode("utf-8").split("\n") if w}
    ordered = sorted(words, key=lambda w: (tier_of.get(w, UNTIERED), w.encode("utf-8")))
    body = ("\n".join(ordered) + "\n").encode("utf-8")
    buf = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=buf, compresslevel=9, mtime=0) as gz:
        gz.write(body)
    OUT.write_bytes(buf.getvalue())
    print(f"{OUT.relative_to(ROOT)}: {len(ordered)} words, {len(buf.getvalue())} bytes, "
          f"sha256 {hashlib.sha256(buf.getvalue()).hexdigest()}")


if __name__ == "__main__":
    main()
