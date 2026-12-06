#!/usr/bin/env python3
"""Docs smoke test: run AGENTS.md and the dagda-app skill as published.

For each document, every ```sh block is read from the file (fences may
be indented inside list items) and the blocks run in order in ONE
`bash -e -o pipefail` process, from the root of a temporary Dagda
checkout. So the setup, build, unit-test, app-copy and driver-check
commands an agent is told to run are the commands CI runs, including
the `grep` that asserts the driver saw the count change.

The temporary root holds symlinks to the real checkout's sources plus
its own build/ and apps/ directories, which start absent; the caller's
checkout is never written. Relative links in both documents must
resolve, and the skill must carry `name` and `description`
frontmatter.
"""
import os
import re
import shutil
import signal
import subprocess
import tempfile
import textwrap
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DOCS = [ROOT / "AGENTS.md", ROOT / "skills" / "dagda-app" / "SKILL.md"]
SOURCES = ("scripts", "dagda", "examples", "benchmarks", ".tools", "dagda.lock", "AGENTS.md", "docs", "skills")


def sh_blocks(text):
    blocks = re.findall(r"^([ \t]*)```sh\n(.*?)^\1```", text, re.S | re.M)
    return [textwrap.dedent(body) for _, body in blocks]


def check_links(doc, text):
    for target in re.findall(r"\]\(([^)#]+)(?:#[^)]*)?\)", text):
        if "://" in target:
            continue
        path = (doc.parent / target).resolve()
        assert path.exists(), f"{doc.relative_to(ROOT)}: broken link {target}"


def check_frontmatter(text):
    m = re.match(r"---\n(.*?)\n---\n", text, re.S)
    assert m, "skill has no YAML frontmatter"
    keys = dict(line.split(":", 1) for line in m.group(1).splitlines() if ":" in line)
    assert keys.get("name", "").strip() == "dagda-app", keys
    assert len(keys.get("description", "").strip()) > 40, "skill description is missing or too short"


def run_doc(doc, tmp):
    text = doc.read_text()
    check_links(doc, text)
    if doc.name == "SKILL.md":
        check_frontmatter(text)
    blocks = sh_blocks(text)
    assert blocks, f"{doc} has no sh blocks"

    root = tmp / doc.stem.lower()
    root.mkdir()
    for name in SOURCES:
        (root / name).symlink_to(ROOT / name, target_is_directory=(ROOT / name).is_dir())

    env = {k: v for k, v in os.environ.items() if not k.startswith("SDL_")}
    proc = subprocess.Popen(["bash", "-e", "-o", "pipefail", "-c", "\n".join(blocks)],
                            cwd=root, env=env, start_new_session=True)
    try:
        status = proc.wait(timeout=900)
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)  # an app left running by a failed step
        except ProcessLookupError:
            pass
    assert status == 0, f"{doc.relative_to(ROOT)}: published commands exited {status}"
    print(f"agent guide smoke: {doc.relative_to(ROOT)} ran {len(blocks)} sh blocks")


def main():
    tmp = Path(tempfile.mkdtemp(prefix="dagda-agent-guide-smoke-"))
    try:
        for doc in DOCS:
            run_doc(doc, tmp)
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
