#!/usr/bin/env python3
"""Paragraph indents (#263 part 1): exact pixel starts from --snap.

The editable bullet paragraph (36pt left, -18pt first-line) must start
its first line 18pt in and every wrapped line 36pt in (measured against
the unindented reference field, so the check holds at any text scale);
the read-only RTL paragraph's text must stay out of the rightmost 36pt.
The tree JSON must report exactly the three declared elements.
"""
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
Shot = runpy.run_path(str(ROOT / "examples/label-style/tests/e2e_label_style.py"))["Shot"]


def is_text(px):
    return px[0] > 140 and px[1] > 140 and px[2] > 140


def text_rows(shot, bounds):
    rows, cur, gap = [], None, 0
    x0, y0 = int(bounds["x"]), int(bounds["y"])
    x1, y1 = int(bounds["x"] + bounds["width"]), int(bounds["y"] + bounds["height"])
    for y in range(y0 + 3, y1 - 1):
        xs = [x for x in range(x0 + 4, x1 - 1) if is_text(shot.at(x, y))]
        if xs:
            cur = min(xs) if cur is None else min(cur, min(xs))
            gap = 0
        elif cur is not None:
            gap += 1
            if gap >= 2:
                rows.append(cur)
                cur = None
    if cur is not None:
        rows.append(cur)
    return rows


def main():
    env = dict(os.environ)
    env.setdefault("SDL_VIDEODRIVER", "dummy")
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    compiler = env.get("ODIN", str(ROOT / "scripts/odin.sh"))
    with tempfile.TemporaryDirectory(prefix="dagda-indents-") as tmp:
        tmp = Path(tmp)
        binary = tmp / "paragraph-indents"
        subprocess.run([compiler, "build", "examples/paragraph-indents", f"-collection:dagda={ROOT}",
                        f"-out:{binary}"], cwd=ROOT, check=True)
        png, tree = tmp / "snap.png", tmp / "snap.json"
        subprocess.run([str(binary), "--snap", str(png), "--tree", str(tree)], env=env, check=True)
        elements = {e["role"]: e for e in json.loads(tree.read_text())["elements"]}
        assert sorted(e["id"] for e in elements.values()) == [1, 2, 3, 4], elements.keys()
        shot = Shot(png, 1)
        b = elements["doc.bullets"]["bounds"]
        rows = text_rows(shot, b)
        assert len(rows) >= 4, rows
        # The second bullet (paragraph 1, no indent declared) is the
        # unindented reference in the same field.
        plain = rows[3]
        first, wrapped = rows[0] - plain, rows[1] - plain
        # 18pt hanging vs 36pt left at any text scale: the wrapped start
        # is twice as far from the unindented reference as the bullet.
        assert first > 4 and abs(wrapped - 2 * first) <= 4, (rows, plain)
        rb = elements["doc.rtl"]["bounds"]
        rx1 = int(rb["x"] + rb["width"])
        bad = [(x, y) for y in range(int(rb["y"]) + 2, int(rb["y"] + rb["height"]) - 1)
               for x in range(rx1 - 34, rx1 - 3) if is_text(shot.at(x, y))]
        assert not bad, bad[:3]
        # The tab-aligned table: both money rows end at the same x
        # (the 300pt right stop), well inside the field.
        tb = elements["doc.table"]["bounds"]
        rights, cur, gap = [], None, 0
        for y in range(int(tb["y"]) + 3, int(tb["y"] + tb["height"]) - 1):
            xs = [x for x in range(int(tb["x"]) + 4, int(tb["x"] + tb["width"]) - 1) if is_text(shot.at(x, y))]
            if xs:
                cur = max(xs) if cur is None else max(cur, max(xs))
                gap = 0
            elif cur is not None:
                gap += 1
                if gap >= 2:
                    rights.append(cur)
                    cur = None
        if cur is not None:
            rights.append(cur)
        assert len(rights) == 2 and abs(rights[0] - rights[1]) <= 2, rights
        print(f"PASS bullet +{first:.0f}px, wrapped +{wrapped:.0f}px from plain; RTL mirrored; table aligned at x={rights[0]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
