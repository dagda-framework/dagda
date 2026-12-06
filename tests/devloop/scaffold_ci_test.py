#!/usr/bin/env python3
"""Runs the generated project's own CI steps against this checkout.

`dagda new` writes .github/workflows/ci.yml, which checks Dagda out into
.dagda-src and then tests, builds and renders the app. This makes a project,
points .dagda-src at this checkout (instead of cloning the pinned commit),
and runs every `run:` step of the generated `unix` job except the installs
(SDL3, FreeType and the pinned compiler are already present here), in order,
with bash -e, the way GitHub runs them.

    python3 tests/devloop/scaffold_ci_test.py CLI [WORK_DIR]
"""
import os
import shutil
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def unix_steps(ci_text):
    """(name, script) for each step of jobs.unix, from the generated YAML.
    The template is ours, so a small reader of its exact shape is enough."""
    lines = ci_text.splitlines()
    start = lines.index("  unix:")
    steps, cur, in_run = [], None, False
    for line in lines[start + 1:]:
        if line.startswith("  ") and not line.startswith("   ") and line.strip():
            break  # next job
        if line.startswith("      - "):
            in_run = False
            cur = {"name": "", "run": "", "if": ""}
            steps.append(cur)
            line = "        " + line[len("      - "):]
        if cur is None:
            continue
        body = line[8:] if line.startswith("        ") else None
        if in_run:
            if line.startswith("          ") or not line.strip():
                cur["run"] += line[10:] + "\n"
                continue
            in_run = False
        if body is None:
            continue
        if body.startswith("name: "):
            cur["name"] = body[6:]
        elif body.startswith("if: "):
            cur["if"] = body[4:]
        elif body == "run: |":
            in_run = True
        elif body.startswith("run: "):
            cur["run"] = body[5:] + "\n"
    return [(s["name"], s["run"]) for s in steps if s["run"] and not s["name"].startswith("Install")]


def main():
    if len(sys.argv) not in (2, 3):
        print(__doc__)
        return 2
    cli = os.path.abspath(sys.argv[1])
    work = os.path.abspath(sys.argv[2]) if len(sys.argv) == 3 else tempfile.mkdtemp(prefix="dagda-scaffold-")
    os.makedirs(work, exist_ok=True)
    project = os.path.join(work, "ci-demo")
    shutil.rmtree(project, ignore_errors=True)
    subprocess.run([cli, "new", project, "--dagda", REPO], check=True)
    with open(os.path.join(project, ".github", "workflows", "ci.yml")) as f:
        ci = f.read()
    for want in ("ubuntu-latest", "mkdir -p build", ".dagda-src/scripts/odin.sh build src"):
        if want not in ci:
            print(f"FAIL: generated ci.yml lacks {want!r}")
            return 1
    os.symlink(REPO, os.path.join(project, ".dagda-src"))
    steps = unix_steps(ci)
    names = [n for n, _ in steps]
    print("generated unix steps run here:", names, flush=True)
    if names != ["Test", "Build", "Render the first frame headlessly"]:
        print(f"FAIL: unexpected steps {names}")
        return 1
    env = dict(os.environ, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy")
    for name, script in steps:
        print(f"== {name}", flush=True)
        r = subprocess.run(["bash", "-e", "-c", script], cwd=project, env=env)
        if r.returncode != 0:
            print(f"FAIL: step {name!r} exited {r.returncode}")
            return 1
    if not os.path.getsize(os.path.join(project, "build", "ci-demo.png")):
        print("FAIL: no snapshot")
        return 1
    print("SCAFFOLD CI: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
