#!/usr/bin/env python3
"""`dagda verify` runs every registered skin (#314, docs/skins.md).

  * examples/controls-gallery registers flat, bevelled and textured next to
    the built-in default: verify runs each configuration once per skin, every
    run's audit says it painted in the skin its directory names, the four
    skins paint four different frames, and all of them pass;
  * --skins narrows the skins, and an unknown name is refused;
  * the gallery built with -define:GALLERY_LOW_CONTRAST_SKIN=true adds
    "murky", whose muted text is too faint: verify fails skin_contrast for
    murky alone, naming the role, the text token and both colours;
  * an app without skins (examples/counter) runs once per configuration,
    with no skin in its configs or run directories.

Usage: python3 tests/verify/verify_skins_test.py [OUT_DIR]
"""

import hashlib
import json
import os
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
EXE = ".exe" if os.name == "nt" else ""
ODIN = [str(ROOT / "scripts" / "odin.sh")] if os.name != "nt" else ["pwsh", "-File", str(ROOT / "scripts" / "odin.ps1")]
GALLERY_SKINS = ["default", "flat", "bevelled", "textured"]
FAST = ["--widths", "app", "--text-scales", "1"]

failures = []
DAGDA = None


def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what, flush=True)
    if not cond:
        failures.append(what)
    return cond


def verify(args, out):
    cmd = [str(DAGDA), "verify", *args, "--out", str(out), "--json"]
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=1200)
    doc = json.loads(proc.stdout)
    report_dir = (doc.get("result") or {}).get("report_dir")
    report = json.loads((pathlib.Path(report_dir) / "report.json").read_text()) if report_dir else None
    return proc.returncode, doc, report, (pathlib.Path(report_dir) if report_dir else None)


def main():
    global DAGDA
    out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "build" / "verify-skins-test").resolve()
    out.mkdir(parents=True, exist_ok=True)
    DAGDA = ROOT / "build" / f"dagda{EXE}"
    subprocess.run([*ODIN, "build", "tools/dagda", "-collection:dagda=.", f"-out:{DAGDA}"], cwd=ROOT, check=True, timeout=900)

    # 1. Every skin, the whole default matrix, passes.
    code, doc, report, rdir = verify(["examples/controls-gallery"], out / "gallery")
    check(code == 0 and doc["ok"], f"the gallery passes every skin (exit {code}): {[f['check'] for f in report['findings']]}")
    skins = [c.get("skin") for c in report["configs"]]
    check(sorted(set(skins)) == sorted(GALLERY_SKINS), f"configs cover every registered skin: {sorted(set(skins))}")
    check(len(report["configs"]) == 12 * len(GALLERY_SKINS), f"12 configurations per skin: {len(report['configs'])}")
    frames = {}
    for run in report["runs"]:
        skin = run["config"]["skin"]
        check(f"/{skin}-" in "/" + run["log"].split("/")[-2], f"run directory names its skin: {run['log']}")
        audit = json.loads((rdir / run["audit"]).read_text())
        check(audit["skin"]["active"] == skin, f"{run['log']}: painted in {audit['skin']['active']}, wanted {skin}")
        check(audit["skin"]["registered"] == GALLERY_SKINS, f"registered skins: {audit['skin']['registered']}")
        c = run["config"]
        if c["scheme"] == "light" and c["text_scale"] == 1 and c["width"] == 960:
            frames[skin] = hashlib.sha256((rdir / run["capture"]).read_bytes()).hexdigest()
    check(len(set(frames.values())) == len(GALLERY_SKINS), f"each skin paints a different frame: {frames}")

    # 2. --skins narrows; an unknown skin is refused.
    code, doc, report, _ = verify(["examples/controls-gallery", "--skins", "bevelled,textured", *FAST], out / "some")
    check(code == 0 and [c["skin"] for c in report["configs"]] == ["bevelled", "bevelled", "textured", "textured"],
          f"--skins bevelled,textured: {[c.get('skin') for c in report['configs']]}")
    code, doc, _, _ = verify(["examples/controls-gallery", "--skins", "nope", *FAST], out / "nope")
    check(code != 0 and not doc["ok"] and "nope" in json.dumps(doc), f"--skins nope is refused (exit {code})")

    # 3. A skin with low text contrast fails, and only that skin.
    code, doc, report, _ = verify(["examples/controls-gallery", "--define", "GALLERY_LOW_CONTRAST_SKIN=true", *FAST], out / "murky")
    found = [f for f in report["findings"] if f["check"] == "skin_contrast"]
    check(code == 1 and not doc["ok"] and len(found) > 0, f"murky fails skin_contrast (exit {code}, {len(found)} findings)")
    check(all(f["skin"]["name"] == "murky" for f in found), f"only murky fails: {[f['skin'] for f in found]}")
    check(len(report["findings"]) == len(found), f"nothing else fails: {[f['check'] for f in report['findings']]}")
    roles = {(f["skin"]["role"], f["skin"]["text_token"]) for f in found}
    check(("surface", "text_muted") in roles, f"muted text on the surface role: {roles}")
    seen = found[0]["seen"][0]
    check(seen["contrast"] < seen["required"] == 4.5 and seen["text"] == "#b4b4b4" and seen["base"].startswith("#"),
          f"the finding names both colours: {seen}")
    check(found[0]["element"] is None, "a skin finding names no element")

    # 4. An app without skins is unchanged: no skin in configs or slugs.
    code, doc, report, _ = verify(["examples/counter", *FAST], out / "counter")
    check(code == 0 and all("skin" not in c for c in report["configs"]), f"counter has no skin dimension (exit {code})")
    check(all("/light-w" in r["log"] or "/dark-w" in r["log"] for r in report["runs"]), "counter run directories keep their names")

    print(f"{len(failures)} failed" if failures else "all passed")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
