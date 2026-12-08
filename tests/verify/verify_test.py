#!/usr/bin/env python3
"""Acceptance test for `dagda verify` (#165, docs/verify.md).

Builds the dagda CLI and runs `dagda verify` against real apps:

  * examples/paragraph-interleaving passes across the whole matrix (light and
    dark, three widths, text scale 1 and 4), and every run really used the
    appearance and text scale its directory names (read from the app's audit);
  * the same example built with -define:VERIFY_CLIPPED_LABEL=true fails on its
    deliberately clipped label, naming the file:line:column that declares it
    (#168, recorded because verify builds with DAGDA_SOURCE_LOCATIONS unless
    told not to), and passes with --allow-clipped note, which records the
    exemption instead of hiding it;
  * examples/find-highlights passes, and its VERIFY_LOW_CONTRAST build fails
    text_contrast on its highlighted text (#291);
  * tests/verify/fixture catches each failure QA reproduced: a clean exit in
    the middle of a script, an unnamed button whose ID needs more than 53 bits,
    rich text that does not fit, a compile error; and two tests whose names
    slug alike keep separate captures;
  * tests/verify/project (a dagda.json project) runs its root-level tests;
  * output never deletes or overwrites what is already there, and a report
    that cannot be written fails with Write_Failed.

Every --json stdout and every report.json on disk must parse, on success and
on failure. Usage: python3 tests/verify/verify_test.py [OUT_DIR]
"""

import json
import os
import pathlib
import shutil
import stat
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
EXE = ".exe" if os.name == "nt" else ""
ODIN = [str(ROOT / "scripts" / "odin.sh")] if os.name != "nt" else ["pwsh", "-File", str(ROOT / "scripts" / "odin.ps1")]

failures = []


def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what, flush=True)
    if not cond:
        failures.append(what)
    return cond


def verify(args, out):
    """Run dagda verify --json; return (exit code, stdout JSON, report.json)."""
    cmd = [str(DAGDA), "verify", *args, "--out", str(out), "--json"]
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=1200)
    try:
        doc = json.loads(proc.stdout)
    except ValueError as e:
        check(False, f"{' '.join(args)}: stdout is one JSON object ({e}): {proc.stdout[:300]!r} {proc.stderr[-2000:]}")
        return proc.returncode, None, None
    check(proc.stdout.count("\n") == 1, f"{' '.join(args)}: exactly one line on stdout")
    report = None
    report_dir = (doc.get("result") or {}).get("report_dir")
    if report_dir:
        path = pathlib.Path(report_dir) / "report.json"
        try:
            report = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as e:
            check(False, f"{' '.join(args)}: {path} parses ({e})")
        check(pathlib.Path(report_dir).parent == pathlib.Path(out).resolve(),
              f"{' '.join(args)}: the report is in a new directory inside --out")
        check((pathlib.Path(report_dir) / "summary.txt").is_file(), f"{' '.join(args)}: summary.txt written")
    return proc.returncode, doc, report


def findings(doc, check_name=None, role=None):
    out = []
    for f in doc["result"]["findings"]:
        if check_name and f["check"] != check_name:
            continue
        if role and (f["element"] or {}).get("role") != role:
            continue
        out.append(f)
    return out


def main():
    global DAGDA
    out = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "build" / "verify-test").resolve()
    out.mkdir(parents=True, exist_ok=True)
    DAGDA = ROOT / "build" / f"dagda{EXE}"
    subprocess.run([*ODIN, "build", "tools/dagda", "-collection:dagda=.", f"-out:{DAGDA}"], cwd=ROOT, check=True, timeout=900)

    # 1. The example passes the whole matrix, with real appearance per run.
    code, doc, report = verify(["examples/paragraph-interleaving"], out / "clean")
    if check(doc is not None and report is not None, "clean: both JSON outputs parse"):
        check(code == 0 and doc["ok"] and report["ok"], f"clean: passes (exit {code}): {doc.get('error')}")
        counts = report["counts"]
        check(counts["runs"] == counts["tests"] * counts["configs"] and counts["configs"] == 12 and counts["tests"] >= 2,
              f"clean: every test in every configuration ({counts})")
        rd = pathlib.Path(report["report_dir"])
        schemes, scales = set(), set()
        for run in report["runs"]:
            png = (rd / run["capture"]).read_bytes()
            check(png[:8] == b"\x89PNG\r\n\x1a\n", f"clean: {run['capture']} is a PNG")
            audit = json.loads((rd / run["audit"]).read_text(encoding="utf-8"))
            ap, cfg = audit["appearance"], run["config"]
            check(ap["color_scheme"] == cfg["scheme"] and abs(ap["text_scale"] - cfg["text_scale"]) < 1e-6
                  and audit["window"]["width"] == cfg["width"],
                  f"clean: {run['log']} ran as {cfg} (app saw {ap}, {audit['window']})")
            schemes.add(ap["color_scheme"])
            scales.add(ap["text_scale"])
            if run["test"] != "launch":
                sc = audit["script"]
                check(sc["passed"] and sc["completed"] == sc["steps"] > 0, f"clean: {run['test']} completed every step")
        check(schemes == {"light", "dark"} and scales == {1, 4}, f"clean: light and dark, text scale 1 and 4 ({schemes}, {scales})")
        check(any(e["intent"] == "scrolls" for e in report["exempt"]), "clean: editable fields are exempt as scrolling, and listed")

    # 2. The deliberately clipped label fails; allowing it passes and says so.
    code, doc, report = verify(["examples/paragraph-interleaving", "--define", "VERIFY_CLIPPED_LABEL=true"], out / "clipped")
    if check(doc is not None and report is not None, "clipped: both JSON outputs parse"):
        check(code == 1 and not doc["ok"] and doc["error"]["code"] == "Verify_Failed", f"clipped: fails (exit {code})")
        note = [f for f in findings(doc, role="note") if f["check"] in ("text_overflow", "text_clipped")]
        check(len(note) >= 1, "clipped: the note label is reported")
        check(all(f["element"]["role"] == "note" for f in doc["result"]["findings"]), "clipped: nothing else is reported")
        f = note[0] if note else None
        if f:
            check(f["seen"][0]["overflow"]["right"] > 50 and f["seen"][0]["capture"], "clipped: overflow and a capture are given")
        # The note is annotated (#168): plain verify builds with
        # DAGDA_SOURCE_LOCATIONS, so the finding names the line that declares it.
        main = (ROOT / "examples" / "paragraph-interleaving" / "main.odin").read_text(encoding="utf-8").splitlines()
        marker = "dagda.annotate_canvas_element({info = {id = NOTE"
        hits = [(i + 1, line.index(marker) + 1) for i, line in enumerate(main) if marker in line]
        if check(len(hits) == 1, f"clipped: one annotated declaration of the note in main.odin ({hits})"):
            want = "examples/paragraph-interleaving/main.odin:%d:%d" % hits[0]
            got = {f["declared_at"] for f in note}
            check(len(got) == 1 and next(iter(got)).replace("\\", "/").endswith(want), f"clipped: declared at {want} ({got})")
            check(any(a == "-define:DAGDA_SOURCE_LOCATIONS=true" for a in report["build"]["command"]), "clipped: verify's build records source locations")
            summary = (pathlib.Path(report["report_dir"]) / "summary.txt").read_text(encoding="utf-8")
            check(f"declared at " in summary and want in summary.replace("\\", "/"), "clipped: the summary names the declaring line")
    for args, label in ((["--no-source-locations"], "opt-out flag"), (["--define", "DAGDA_SOURCE_LOCATIONS=false"], "explicit define")):
        code, doc, report = verify(["examples/paragraph-interleaving", "--define", "VERIFY_CLIPPED_LABEL=true", *args, "--widths", "app", "--schemes", "dark", "--text-scales", "1"], out / "no-sources")
        if check(doc is not None, f"sources {label}: stdout parses"):
            check(code == 1 and all(f["declared_at"] is None and f["source"] is None for f in doc["result"]["findings"]) and findings(doc, role="note"),
                  f"sources {label}: still fails, without a declaration site")
            check("-define:DAGDA_SOURCE_LOCATIONS=true" not in doc["result"]["build"]["command"], f"sources {label}: verify does not add the define")
    code, doc, _ = verify(["examples/paragraph-interleaving", "--define", "VERIFY_CLIPPED_LABEL=true", "--allow-clipped", "note"], out / "allowed")
    if check(doc is not None, "allowed: stdout parses"):
        check(code == 0 and doc["ok"], f"allowed: passes (exit {code})")
        allowed = [e for e in doc["result"]["exempt"] if e["role"] == "note"]
        check(len(allowed) == 1 and allowed[0]["intent"] == "allowed" and allowed[0]["clipped_runs"] > 0,
              f"allowed: the exemption is recorded with the runs it covered ({allowed})")

    # 3. The fixture: clean, then each failure.
    fx = "tests/verify/fixture"
    code, doc, report = verify([fx], out / "fixture")
    if check(doc is not None and report is not None, "fixture: both JSON outputs parse"):
        check(code == 0 and doc["ok"], f"fixture: passes (exit {code}) {doc.get('error')}")
        quote = [json.loads((pathlib.Path(report["report_dir"]) / r["tree"]).read_text(encoding="utf-8")) for r in report["runs"][:1]]
        check(any(el["text"] == "\"hi\" \\ {x} %d é 🎉" for el in quote[0]["elements"]), "fixture: escapes survive in the tree")
        dirs = {}
        for r in report["runs"]:
            dirs.setdefault(r["test"], set()).add(r["log"].split("/")[1])
        names = sorted(t for t in dirs if t != "launch")
        check(names == ["tests/portable/send now.dtest", "tests/portable/send_now.dtest"], f"fixture: both tests found ({names})")
        if len(names) == 2:
            check(dirs[names[0]].isdisjoint(dirs[names[1]]), f"fixture: colliding slugs keep separate directories ({dirs})")
            texts = set()
            rd = pathlib.Path(report["report_dir"])
            for r in report["runs"]:
                if r["test"] in names and r["config"]["width"] == 400 and r["config"]["scheme"] == "dark" and r["config"]["text_scale"] == 1:
                    tree = json.loads((rd / r["tree"]).read_text(encoding="utf-8"))
                    texts.add(next(e["text"] for e in tree["elements"] if e["role"] == "fixture.status"))
            check(texts == {"Sent", "Sent now"}, f"fixture: each test's own final state is captured ({texts})")

    code, doc, _ = verify([fx, "--define", "EARLY_EXIT=true"], out / "early-exit")
    if check(doc is not None, "early exit: stdout parses"):
        check(code == 1 and not doc["ok"], f"early exit: a clean exit mid-script fails (exit {code})")
        errs = findings(doc, "run_error")
        check(any(f["test"] == "tests/portable/send now.dtest" for f in errs), f"early exit: reported as run_error ({[f['message'] for f in errs]})")

    code, doc, report = verify([fx, "--define", "UNNAMED=true"], out / "unnamed")
    if check(doc is not None and report is not None, "unnamed: both JSON outputs parse"):
        names = findings(doc, "accessibility_name", "fixture.send")
        check(code == 1 and len(names) >= 1, f"unnamed: the button without a name fails (exit {code})")
        check(all(f["element"]["id"] == 9007199254740999 for f in names), "unnamed: its ID is exact in stdout")
        check(all(f["element"]["id"] == 9007199254740999 for f in report["findings"] if f["check"] == "accessibility_name"),
              "unnamed: its ID is exact in report.json")
        check(len({f["test"] for f in names}) == len(names), "unnamed: one finding per test, not one per ID rounding")

    code, doc, _ = verify([fx, "--define", "RICH_CLIP=true"], out / "rich")
    if check(doc is not None, "rich clip: stdout parses"):
        rich = findings(doc, "text_overflow", "fixture.rich")
        check(code == 1 and len(rich) >= 1, f"rich clip: rich text that does not fit fails (exit {code})")

    # Highlighted text (#291): the find example's dark text on its highlights
    # passes; with the match text left in the default colour it fails
    # text_contrast, on the elements and in the schemes where it is unreadable.
    quick_schemes = ["--widths", "app", "--text-scales", "1"]
    code, doc, _ = verify(["examples/find-highlights", *quick_schemes], out / "highlights")
    if check(doc is not None, "highlights: stdout parses"):
        check(code == 0 and doc["ok"] and not findings(doc, "text_contrast"), f"highlights: readable highlights pass (exit {code})")
    code, doc, report = verify(["examples/find-highlights", "--define", "VERIFY_LOW_CONTRAST=true", *quick_schemes], out / "low-contrast")
    if check(doc is not None and report is not None, "low contrast: both JSON outputs parse"):
        low = findings(doc, "text_contrast")
        check(code == 1 and {f["element"]["role"] for f in low} == {"doc.notes", "doc.slide"},
              f"low contrast: both highlighted elements fail text_contrast (exit {code}, {[f['element']['role'] for f in low]})")
        notes = [f for f in low if f["element"]["role"] == "doc.notes"]
        check(notes and [s["config"]["scheme"] for s in notes[0]["seen"]] == ["dark"],
              f"low contrast: the notes label fails only where its default text is light ({notes and notes[0]['seen']})")
        check(all(s["contrast"] < s["required"] for f in low for s in f["seen"]),
              "low contrast: each finding carries the measured and required ratios")

    code, doc, report = verify([fx, "--define", "BREAK_BUILD=true"], out / "broken")
    if check(doc is not None and report is not None, "broken build: both JSON outputs parse"):
        check(code == 1 and doc["error"]["code"] == "Build_Failed" and report["counts"]["runs"] == 0,
              f"broken build: stops before running anything (exit {code})")
        check("this_does_not_compile" in report["build"]["output"], "broken build: the compiler's output is in the report")

    # A capture that is damaged after the app wrote it is not a pass: each
    # kind of truncation is caught by decoding the whole PNG.
    quick = ["--widths", "app", "--schemes", "dark", "--text-scales", "1"]
    for mode, what in ((1, "signature and X"), (2, "cut inside IHDR"), (3, "cut inside the image data"), (4, "no IEND")):
        code, doc, _ = verify([fx, "--define", f"CORRUPT_PNG={mode}", *quick], out / f"corrupt-{mode}")
        if check(doc is not None, f"corrupt PNG ({what}): stdout parses"):
            errs = findings(doc, "run_error")
            check(code == 1 and not doc["ok"] and len(errs) == len(doc["result"]["tests"]),
                  f"corrupt PNG ({what}): every run fails (exit {code}, {[f['message'] for f in errs][:1]})")
            check(all(r["capture"] is None for r in doc["result"]["runs"]), f"corrupt PNG ({what}): no run links the bad capture as its frame")

    # 4. A dagda.json project's root tests run.
    code, doc, _ = verify(["tests/verify/project", "--dagda", str(ROOT)], out / "project")
    if check(doc is not None, "project: stdout parses"):
        tests = [t["name"] for t in doc["result"]["tests"]]
        check("tests/portable/refuse.dtest" in tests, f"project: the root-level test is found ({tests})")
        check(code == 1 and findings(doc, "test_failed"), f"project: its failure fails verify (exit {code})")

    # 5. Output: nothing that is already there is deleted or overwritten.
    canary_parent = out / "canary"
    if canary_parent.exists():
        shutil.rmtree(canary_parent)
    (canary_parent / "runs" / "keep").mkdir(parents=True)
    keep = {
        canary_parent / "runs" / "keep" / "canary.txt": "runs canary\n",
        canary_parent / "report.json": "not a report\n",
        canary_parent / "summary.txt": "not a summary\n",
        canary_parent / "build.log": "not a log\n",
    }
    for p, text in keep.items():
        p.write_text(text, encoding="utf-8")
    elsewhere = pathlib.Path(tempfile.mkdtemp(prefix="dagda-verify-elsewhere-"))
    (elsewhere / "precious.txt").write_text("precious\n", encoding="utf-8")
    try:
        if os.name != "nt":
            (canary_parent / "linked").symlink_to(elsewhere)
        for label, args in (("broken", [fx, "--define", "BREAK_BUILD=true"]), ("clean", [fx, "--widths", "app", "--schemes", "dark", "--text-scales", "1"])):
            code, doc, _ = verify(args, canary_parent)
            check(doc is not None, f"canary {label}: stdout parses")
        for p, text in keep.items():
            check(p.is_file() and p.read_text(encoding="utf-8") == text, f"canary: {p.relative_to(out)} is untouched")
        check((elsewhere / "precious.txt").read_text(encoding="utf-8") == "precious\n" and len(list(elsewhere.iterdir())) == 1,
              "canary: a symlinked directory's contents are untouched")
        runs = sorted(p.name for p in canary_parent.iterdir() if p.name.startswith("run-"))
        check(len(runs) == 2, f"canary: each verify made its own directory ({runs})")
        if os.name != "nt":
            code, doc, _ = verify([fx], canary_parent / "linked")
            check(doc is not None and (elsewhere / "precious.txt").read_text(encoding="utf-8") == "precious\n",
                  "canary: --out through a symlink adds a directory and keeps the rest")
    finally:
        shutil.rmtree(elsewhere, ignore_errors=True)

    # 6. A report that cannot be written fails, and says so in JSON.
    blocker = out / "not-a-directory"
    blocker.write_text("a file\n", encoding="utf-8")
    code, doc, _ = verify([fx], blocker)
    if check(doc is not None, "unwritable: stdout parses"):
        check(code == 1 and not doc["ok"] and doc["error"]["code"] == "Write_Failed", f"unwritable --out (a file) fails with Write_Failed (exit {code})")
    if os.name != "nt" and os.geteuid() != 0:
        ro = out / "read-only"
        ro.mkdir(exist_ok=True)
        ro.chmod(stat.S_IRUSR | stat.S_IXUSR)
        try:
            code, doc, _ = verify([fx], ro)
            if check(doc is not None, "read-only: stdout parses"):
                check(code == 1 and doc["error"]["code"] == "Write_Failed", f"read-only --out fails with Write_Failed (exit {code})")
        finally:
            ro.chmod(stat.S_IRWXU)

    if failures:
        print(f"\n{len(failures)} checks failed:", *failures, sep="\n  ")
        return 1
    print("\nall checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
