#!/usr/bin/env python3
"""Docs smoke test: run AGENTS.md and the dagda-app skill as published.

For each document, every ```sh block is read from the file (fences may
be indented inside list items) and the blocks run in order in ONE
`bash -e -o pipefail` process, from the root of a temporary Dagda
checkout. So the setup, build, unit-test, app-copy, driver-check and
capture commands an agent is told to run are the commands CI runs, including
the `grep` that asserts the driver saw the count change. The PNGs and
trees the capture commands write must then be real PNGs and trees in
which the counter label is drawn.

The temporary root holds symlinks to the real checkout's sources plus
its own build/ and apps/ directories, which start absent; HOME is a
fresh empty directory, so the skill's install blocks must work with no
skills folder yet and must leave an exact copy of skills/dagda-app in
the Claude Code and Codex folders. The caller's checkout and home are
never written.

The skill's new-app copy block also runs against an existing app (a
sentinel main.odin plus another file), both under `bash -e` and in a
plain shell as an agent would type it: it must leave the app intact.

Relative links in both documents must resolve, and the skill must
carry `name` and `description` frontmatter.
"""
import filecmp
import json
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
# Files each document's commands must leave in the temporary build/.
OUTPUTS = {
    "AGENTS.md": {"png": ["counter.png", "counter-button.png"], "tree": ["counter.json"]},
    "SKILL.md": {"png": ["my-app.png", "my-app-after-invoke.png"], "tree": ["my-app.json"]},
}
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
SOURCES = ("scripts", "dagda", "assets", "examples", "benchmarks", ".tools", "dagda.lock", "AGENTS.md", "docs", "skills")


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


def make_root(path):
    path.mkdir()
    for name in SOURCES:
        (path / name).symlink_to(ROOT / name, target_is_directory=(ROOT / name).is_dir())
    return path


def clean_env(home):
    env = {k: v for k, v in os.environ.items() if not k.startswith("SDL_") and k != "CODEX_HOME"}
    env["HOME"] = str(home)
    return env


def same_tree(a, b):
    cmp = filecmp.dircmp(a, b)
    if cmp.left_only or cmp.right_only or cmp.diff_files or cmp.funny_files:
        return False
    return all(same_tree(a / d, b / d) for d in cmp.common_dirs)


def check_installed(home):
    src = ROOT / "skills" / "dagda-app"
    for dest in (home / ".claude" / "skills" / "dagda-app", home / ".codex" / "skills" / "dagda-app"):
        assert dest.is_dir() and same_tree(src, dest), f"skill not installed as a copy at {dest}"
    print("agent guide smoke: skill installed into a fresh HOME for Claude Code and Codex")


def check_copy_keeps_existing_app(blocks, tmp):
    copy = [b for b in blocks if "cp examples/counter/main.odin" in b]
    assert len(copy) == 1, "expected one new-app copy block in the skill"
    for shell in (["bash", "-e", "-c"], ["bash", "-c"]):
        root = make_root(tmp / f"sentinel-{len(shell)}")
        app = root / "apps" / "my-app"
        app.mkdir(parents=True)
        sentinel = "package main // sentinel: existing app\n"
        (app / "main.odin").write_text(sentinel)
        (app / "model.odin").write_text("package main\n")
        home = tmp / f"home-sentinel-{len(shell)}"
        home.mkdir()
        subprocess.run([*shell, copy[0]], cwd=root, env=clean_env(home), stderr=subprocess.DEVNULL)
        assert (app / "main.odin").read_text() == sentinel, f"{shell}: copy block overwrote an existing app"
        assert sorted(p.name for p in app.iterdir()) == ["main.odin", "model.odin"], f"{shell}: app files changed"
    print("agent guide smoke: new-app copy block left an existing app untouched")


def check_outputs(doc, build):
    want = OUTPUTS[doc.name]
    for name in want["png"]:
        data = (build / name).read_bytes()
        assert data.startswith(PNG_SIGNATURE) and len(data) > 100, f"{doc.name}: {name} is not a PNG"
    for name in want["tree"]:
        tree = json.loads((build / name).read_text())
        assert tree["ok"] and tree["elements"], f"{doc.name}: {name} has no elements"
        value = next(el for el in tree["elements"] if el["role"] == "counter.value")
        assert value["drawn"] and value["drawn_pixels"], f"{doc.name}: counter.value not drawn in {name}"
    # Both documents promise that a repeat --snap of the same state is
    # byte-identical; take a second snapshot and compare.
    first = build / want["png"][0]
    again = build / "again.png"
    subprocess.run([str(build / first.stem), "--snap", str(again)], check=True,
                   env=clean_env(build), timeout=60)
    assert again.read_bytes() == first.read_bytes(), f"{doc.name}: repeat --snap differs"
    print(f"agent guide smoke: {doc.name} wrote {', '.join(want['png'] + want['tree'])}; repeat --snap identical")


def run_doc(doc, tmp):
    text = doc.read_text()
    check_links(doc, text)
    if doc.name == "SKILL.md":
        check_frontmatter(text)
    blocks = sh_blocks(text)
    assert blocks, f"{doc} has no sh blocks"

    root = make_root(tmp / doc.stem.lower())
    home = tmp / f"home-{doc.stem.lower()}"
    home.mkdir()
    env = clean_env(home)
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
    check_outputs(doc, root / "build")
    if doc.name == "SKILL.md":
        check_installed(home)
        check_copy_keeps_existing_app(blocks, tmp)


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
