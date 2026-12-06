#!/usr/bin/env python3
"""Build the Linux release fixture and write raw observations and inclusive nearest-rank percentiles."""
import argparse
from collections import defaultdict
import csv
import json
import math
import os
from pathlib import Path
import platform
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "examples/composition-conflict/tests"))
from e2e_composition_conflict import DeadlineLineReader, stop_process

FLAGS = ["-collection:dagda=.", "-o:speed", "-thread-count:4", "-define:DAGDA_FRAME_PROBE=true"]


def fields(line):
    return dict(word.split("=", 1) for word in line.split()[1:])


class Window:
    def __init__(self, binary, scene):
        env = dict(os.environ, DAGDA_BENCH_SCENE=scene, SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy",
                   SDL_RENDER_DRIVER="software", DAGDA_CARET_BLINK="0")
        self.start = time.monotonic_ns()
        self.proc = subprocess.Popen([binary, "--control-stdin"], cwd=ROOT, env=env, bufsize=0,
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.reader = DeadlineLineReader(self.proc.stdout)

    def read(self, prefix):
        deadline = time.monotonic() + 8
        while True:
            line = self.reader.read_line(prefix, timeout=deadline-time.monotonic())
            if line.startswith("CONTROL_ERR"):
                raise RuntimeError(line)
            if line.startswith(prefix):
                return line

    def write(self, commands):
        self.proc.stdin.write((commands + "\n").encode())
        self.proc.stdin.flush()

    def control(self, command):
        self.write(command)
        self.read("CONTROL_OK")

    def checkpoint(self, frame):
        self.write("frame-checkpoint")
        frame.update(fields(self.read("CHECKPOINT ")))
        assert int(frame["frames_after_drain"]) >= int(frame["frames"]), frame
        assert int(frame["builds_after_drain"]) >= int(frame["builds"]), frame

    def measure(self, cause, command=""):
        self.write(f"frame-probe {cause}" + ("\n"+command if command else ""))
        self.read("CONTROL_OK frame-probe")
        frame = fields(self.read("FRAME "))
        if frame["cause"].lower() != cause or frame["ok"] != "true":
            raise RuntimeError(frame)
        state = fields(self.read("MODEL "))
        self.checkpoint(frame)
        return frame, state


def verify(frame, builds, elements, layouts=None):
    assert (int(frame["builds"]), int(frame["resolved"]), int(frame["frames"])) == (builds, builds*elements, 1), frame
    assert int(frame["visited"]) == elements and int(frame["input_ns"]) >= int(frame["queue_ns"]), frame
    if layouts is not None:
        assert int(frame["plain_labels"]) == layouts, frame


def exercise(window, scene, count):
    # Warm-up iterations exercise exactly the same path before recording.
    if scene == "text":
        window.control("click 60 40")
        window.control("key home")
        for i in range(count):
            forward = i % 2 == 0
            key = "right" if forward else "left"
            frame, _ = window.measure("key", f"key {key}")
            verify(frame, 0, 1)
            assert frame["focused"] == "true" and int(frame["caret"]) == int(forward), frame
            assert int(frame["styled_layouts"]) > 0, frame
            yield i, "caret-move", frame
            frame, _ = window.measure("blink")
            verify(frame, 0, 1)
            assert frame["hidden"] == "true" and int(frame["styled_layouts"]) > 0, frame
            assert int(frame["builds_after_drain"]) == 0, frame
            yield i, "caret-blink", frame
            frame, state = window.measure("text", "text z")
            verify(frame, 1, 1)
            assert int(frame["caret"]) == 1+int(forward) and int(state["bytes"]) == 57, (frame, state)
            yield i, "one-edit", frame
            _, reset = window.measure("key", "key backspace")
            assert int(reset["bytes"]) == 56, reset
    elif scene == "canvas":
        for i in range(count):
            x = 20 if i % 2 == 0 else 12
            old_x = 12 if i % 2 == 0 else 20
            window.measure("press", f"down {old_x} 12")
            frame, state = window.measure("motion", f"move {x} 12")
            verify(frame, 1, 400, 0)
            assert float(state["shape_x"]) == x-8, state
            yield i, "drag-shape", frame
            window.measure("release", f"up {x} 12")
            frame, state = window.measure("key", "key space")
            verify(frame, 1, 400, 0)
            assert int(state["red"]) == (215 if i % 2 == 0 else 40), state
            yield i, "colour-only", frame
            # Restore the baseline geometry before the next pointer sample.
            frame, _ = window.measure("resize", "frame-size 820x500")
            builds = int(frame["builds"])
            assert builds >= 1, frame
            verify(frame, builds, 400, 0)
            assert frame["viewport_w"] == "820", frame
            yield i, "resize", frame
            window.measure("resize", "frame-size 800x500")
    else:
        for i in range(count):
            down = i % 2 == 0
            frame, state = window.measure("key", "key pagedown" if down else "key pageup")
            verify(frame, 1, 1000, 1000)
            assert int(state["first_row"]) == (16 if down else 0), state
            yield i, "scroll-outline", frame


def summarize(rows):
    groups = defaultdict(list)
    for row in rows:
        groups[row["workload"]].append(row)
    result = {}
    for name, group in groups.items():
        stats = {}
        for field in ("input_ns", "queue_ns", "builder_ns", "resolve_ns", "draw_ns", "elements_ns", "id1_ns", "submit_ns", "submit_cpu_ns"):
            ordered = sorted(int(row[field]) for row in group)
            stats[field] = {f"p{p}": ordered[math.ceil(len(ordered)*p/100)-1] for p in (50, 95, 99)}
        result[name] = dict(samples=len(group), **stats)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--samples", type=int, default=36)
    parser.add_argument("--out", type=Path, default=ROOT/"build/frame-benchmark")
    parser.add_argument("--define", action="append", default=[], metavar="NAME=VALUE",
                        help="extra Odin -define for measurement-only builds (recorded in environment.json)")
    args = parser.parse_args()
    if not (1 <= args.runs <= 100 and 1 <= args.samples <= 1000):
        parser.error("use 1..100 runs and 1..1000 samples per workload per run")
    if sys.flags.optimize or platform.system() != "Linux":
        parser.error("use Linux and Python without -O for workload verification")
    dest = args.out.resolve()
    dest.mkdir(exist_ok=True, parents=True)
    binary = dest/"editor-frame"
    flags = FLAGS + [f"-define:{d}" for d in args.define]
    subprocess.run([ROOT/"scripts/odin.sh", "build", "tests/benchmarks/editor-frame", *flags, f"-out:{binary}"],
                   cwd=ROOT, check=True)
    def output(*args):
        return subprocess.check_output(args, cwd=ROOT, text=True).strip()
    meta = dict(sha=output("git", "rev-parse", "HEAD"), source_changes=output("git","status","--porcelain","--","dagda","dagda.lock","scripts/benchmark-frames.py","tests/benchmarks/editor-frame"),
                compiler=output(ROOT/"scripts/odin.sh","report").split("bug report:")[-1].strip(),
                sdl=output("pkg-config","--modversion","sdl3"), freetype=output("pkg-config","--modversion","freetype2"),
                flags=flags, runs=args.runs, samples=args.samples, warmups=3, loadavg_before=os.getloadavg())
    rows = []
    for run in range(1, args.runs+1):
        for scene in ("text", "canvas", "outline"):
            win = Window(binary, scene)
            try:
                cold = fields(win.read("FRAME "))
                elapsed = time.monotonic_ns()-win.start
                assert cold["cause"] == "Startup" and cold["ok"] == "true", cold
                win.checkpoint(cold)
                rows.append(dict(run=run, index=0, workload="startup-"+scene, launch_to_observed_ns=elapsed, **cold))
                for i, name, frame in exercise(win, scene, args.samples+meta["warmups"]):
                    if i >= meta["warmups"]:
                        rows.append(dict(run=run, index=i-meta["warmups"]+1, workload=name, launch_to_observed_ns="", **frame))
                win.control("quit")
                assert win.proc.wait(timeout=5)==0
            finally:
                stop_process(win.proc)
    meta["loadavg_after"] = os.getloadavg()
    (dest/"environment.json").write_text(json.dumps(meta, indent=2)+"\n")
    with (dest/"samples.csv").open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=rows[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    (dest/"percentiles.json").write_text(json.dumps(summarize(rows), indent=2)+"\n")
    print(f"{len(rows)} verified samples in {dest}")


if __name__=="__main__":
    main()
