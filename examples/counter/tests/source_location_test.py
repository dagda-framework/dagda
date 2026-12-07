#!/usr/bin/env python3
"""Declaration source locations on the counter (#168).

Builds examples/counter twice and drives each through a real socket +
dagda-client inspect:
  dev     (-define:DAGDA_SOURCE_LOCATIONS=true): counter.value and
          counter.increment report "source":{"file","line","column"} where
          line/column are the actual declare_canvas_element lines in
          examples/counter/main.odin (derived from the file, not hardcoded).
  release (no define): inspect has no "source" key at all, unchanged output
          shape for existing consumers.
"""
import json, os, subprocess, sys, tempfile, time
from pathlib import Path
ROOT = Path(__file__).resolve().parents[3]
MAIN = ROOT / "examples/counter/main.odin"

def expected():
    out = {}
    for n, line in enumerate(MAIN.read_text().splitlines(), 1):
        if "annotate_canvas_element" in line:
            role = "counter.value" if "counter.value" in line else "counter.increment"
            out[role] = (n, line.index("dagda.annotate_canvas_element") + 1)
    assert len(out) == 2, out
    return out

def build(out, dev):
    cmd = [str(ROOT/"scripts/odin.sh"), "build", "examples/counter", "-collection:dagda=.", f"-out:{out}"]
    if dev: cmd.append("-define:DAGDA_SOURCE_LOCATIONS=true")
    subprocess.check_call(cmd, cwd=ROOT)

def inspect(app, client_bin, td):
    sock = str(Path(td)/"app.sock")
    env = dict(os.environ, SDL_VIDEODRIVER="dummy")
    proc = subprocess.Popen([str(app), "--socket", sock], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        for _ in range(100):
            if os.path.exists(sock): break
            time.sleep(0.1)
        p = subprocess.run([str(client_bin), sock, "inspect"], capture_output=True, text=True, timeout=10)
        assert p.returncode == 0, p.stderr
        return json.loads(p.stdout)
    finally:
        proc.terminate(); proc.wait(timeout=5)

def main():
    exp = expected()
    with tempfile.TemporaryDirectory(prefix="dagda-168-") as td:
        client_bin = Path(td)/"dagda-client"
        subprocess.check_call([str(ROOT/"scripts/odin.sh"), "build", "examples/dagda-client", "-collection:dagda=.", f"-out:{client_bin}"], cwd=ROOT)
        dev = Path(td)/"counter-dev"; build(dev, True)
        els = {e["role"]: e for e in inspect(dev, client_bin, td)["elements"]}
        for role, (line, col) in exp.items():
            src = els[role].get("source"); assert src, (role, els[role])
            assert src["line"] == line and src["column"] == col, (role, src, line, col)
            assert src["file"].endswith("examples/counter/main.odin"), src
            print(f"PASS dev {role} source={src['file']}:{src['line']}:{src['column']}")
        rel = Path(td)/"counter-rel"; build(rel, False)
        els = inspect(rel, client_bin, td)["elements"]
        assert all("source" not in e for e in els), els
        print("PASS release inspect omits source")
    return 0
if __name__ == "__main__":
    sys.exit(main())
