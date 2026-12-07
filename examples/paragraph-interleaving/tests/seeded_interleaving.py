#!/usr/bin/env python3
"""Deterministic seeded multi-user scheduling (#181) on paragraph-interleaving.

Test-only scheduler (no production scheduling code). One app process is
started with the existing explicit development modes --control-stdin,
--driven-clock and a driver socket, and built with
-define:SEEDED_COLLABORATION=true so the fixture publishes its remote
insertion from a driven-clock host timer (150 ms) instead of a worker
thread: the seed, through schedulable clock work, controls exactly when
publication and its host wake happen. Default fixture builds keep the
worker-thread behaviour (see tests/e2e_paragraph_interleaving.py).

Participants in one scenario (a small reusable Scheduler runs any such
step graph; steps declare dependencies, the scheduler picks among ready
steps with random.Random(seed), and a schedule with no ready step fails
promptly as blocked instead of waiting):

  writer       native input (control-stdin): click, select "OLD"
               directionally, IME preedit ㅎ/하, final 한 commit;
  collaborator advances the driven clock past the insertion timer, which
               releases the fixture's real insertion worker; the step's
               completion barrier then gates the next step on worker ->
               request_rebuild -> host delivery (inserted paragraph visible
               in a later frame);
  agent        driver client: capture heading revision, preview, commit
               a rename;
  clock        standalone driven-clock advances (the insertion timer can
               also be fired by these, as in real interleavings).

Checks per run: heading renamed once (revision +1, one history entry),
inserted paragraph present and the writer kept its ID and moved down, the
writer's text is exactly "Write 한 here" with exactly one writer commit
and one composition start/end, and the edit trace shows the directional
selection (anchor 6 -> caret 9 over OLD) and the final caret after 한.

Usage:
  python3 seeded_interleaving.py                 # 200 seeds
  SEED=<n> python3 seeded_interleaving.py        # replay one seed exactly
  python3 seeded_interleaving.py --inject-defect --hunt
      Deliberate conditional ordering defect: the writer's IME final no
      longer depends on the second preedit update, so both are ready at
      once and the seed chooses their order. Seeds that update first pass;
      seeds that commit first start a second composition and fail. --hunt
      scans for the first failing seed and replays it 3 times requiring
      the identical failure and schedule.
"""

import os
import random
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "examples/composition-conflict/tests"))
from e2e_composition_conflict import (  # noqa: E402
    DeadlineLineReader, run_client, send_control, stop_process,
)

WRITER_ID = 3


class BlockedSchedule(AssertionError):
    pass


class Step:
    def __init__(self, sid, participant, label, fn, deps=(), barrier=None):
        self.id, self.participant, self.label, self.fn = sid, participant, label, fn
        self.deps = frozenset(deps)
        self.barrier = barrier  # optional completion barrier (see Scheduler)


class Scheduler:
    """Reusable seeded scheduler over a dependency graph of steps.

    Picks uniformly among ready steps (all dependencies done) with
    random.Random(seed); candidate order is declaration order, so a seed
    and a graph fully determine the schedule. Raises BlockedSchedule
    promptly when no step is ready but work remains.
    """

    def __init__(self, steps, seed: int):
        self.steps, self.rng = list(steps), random.Random(seed)
        self.schedule: list[str] = []

    BARRIER_TIMEOUT = 5.0

    def run(self, ctx):
        done: set[str] = set()
        while len(done) < len(self.steps):
            ready = [s for s in self.steps if s.id not in done and s.deps <= done]
            if not ready:
                remaining = [s.id for s in self.steps if s.id not in done]
                raise BlockedSchedule(f"blocked schedule, no ready step; remaining={remaining}")
            step = self.rng.choice(ready)
            self.schedule.append(f"{step.participant}:{step.label}")
            step.fn(ctx)
            if step.barrier is not None:
                # No next step is scheduled until this step's asynchronous
                # work has observably completed (or the bound expires).
                deadline = time.monotonic() + self.BARRIER_TIMEOUT
                while not step.barrier(ctx):
                    if time.monotonic() >= deadline:
                        raise BlockedSchedule(
                            f"blocked schedule, barrier for step {step.id} not met "
                            f"within {self.BARRIER_TIMEOUT}s")
                    time.sleep(0.005)
            done.add(step.id)
        return self.schedule


class Run:
    def __init__(self, app: Path, client: Path, tmp: Path, seed: int, defect: bool):
        self.client, self.seed, self.defect = client, seed, defect
        self.sock = tmp / f"s{seed}.sock"
        self.trace_path = tmp / f"trace{seed}.txt"
        env = dict(os.environ, DAGDA_EDIT_TRACE=str(self.trace_path))
        self.proc = subprocess.Popen(
            [str(app), "--size", "640x400", "--socket", str(self.sock),
             "--control-stdin", "--driven-clock"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, env=env)
        self.reader = DeadlineLineReader(self.proc.stdout)
        self.rev = None
        self.writer_y = None

    def close(self):
        stop_process(self.proc)

    def control(self, cmd: str) -> str:
        return send_control(self.proc, self.reader, cmd)

    def command(self, *args) -> dict:
        code, result = run_client(self.client, self.sock, *map(str, args))
        assert code == 0 and result["ok"], result
        return result

    def inspect(self, role: str) -> dict:
        code, result = run_client(self.client, self.sock, "inspect", role)
        assert code == 0 and result["ok"], result
        return result["elements"][0]

    def wait_role(self, role: str, timeout: float = 5.0) -> dict:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            code, result = run_client(self.client, self.sock, "inspect", role)
            if code == 0 and result.get("ok") and result["elements"]:
                return result["elements"][0]
            time.sleep(0.005)
        raise AssertionError(f"role {role} never appeared")

    def frame_serial(self) -> int:
        code, tree = run_client(self.client, self.sock, "tree")
        return tree.get("frame_serial", 0) if code == 0 else 0

    def witness_final(self, timeout: float = 5.0):
        """Bounded positive witness for the writer's final commit: the
        committed writer text must actually become "Write 한 here".
        Raises (failing the seed) when it does not, never accepts a
        timeout as success."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            code, result = run_client(self.client, self.sock, "inspect", "paragraph.writer")
            if code == 0 and result.get("ok") and result["elements"] \
                    and result["elements"][0]["text"] == "Write 한 here":
                return
            time.sleep(0.005)
        raise AssertionError("final writer commit not witnessed within 5s")

    # -- scenario ---------------------------------------------------------------
    def steps(self) -> list[Step]:
        def writer_click(r):
            el = r.wait_role("paragraph.writer")
            r.writer_y = el["bounds"]["y"]
            r.control(f"click {el['bounds']['x'] + 20} {el['bounds']['y'] + 20}")

        def keys(*cmds):
            def step(r):
                for c in cmds:
                    r.control(c)
            return step

        def preedit1(r):
            # Capture the pre-publication frame serial BEFORE the first
            # preedit schedules the insertion timer: any later clock work
            # (the ticks as well as the publish step) may cross the 150 ms
            # due time and fire it, and the barrier compares against this
            # baseline, not against a serial recorded at publish time.
            r.preedit_serial = r.frame_serial()
            r.control("preedit ㅎ")

        def publish(r):
            # Collaborator work is driven-time work: advancing the driven
            # clock past 150 ms fires the fixture's timer (if the ticks
            # have not already), which releases the real insertion worker.
            # Completion is NOT awaited here; the step's barrier below
            # gates the next scheduled step on worker -> request_rebuild
            # -> host delivery.
            r.command("clock", "+200")

        def publish_barrier(r) -> bool:
            code, result = run_client(r.client, r.sock, "inspect", "paragraph.inserted")
            if code != 0 or not result.get("ok") or not result["elements"]:
                return False
            return r.frame_serial() > getattr(r, "preedit_serial", 0)

        def agent_edits(r):
            r.rev = r.command("edits", r.inspect("heading")["id"])["revision"]

        def agent_do(action):
            def step(r):
                heading = r.inspect("heading")
                out = r.command(action, heading["id"], "rename", r.rev, "text", "Agent report")
                if action == "commit":
                    assert out["revision"] == r.rev + 1, out
            return step

        final_deps = {"preedit2", "publish"} if not self.defect else {"preedit1", "publish"}
        return [
            Step("click", "writer", "click", writer_click),
            Step("select-all", "writer", "select-all", keys("key ctrl+a"), {"click"}),
            Step("to-start", "writer", "to-start", keys("key left"), {"select-all"}),
            Step("after-write", "writer", "to-after-Write", keys(*(["key right"] * 6)), {"to-start"}),
            Step("select-old", "writer", "select-OLD", keys(*(["key shift+right"] * 3)), {"after-write"}),
            Step("preedit1", "writer", "preedit-ㅎ", preedit1, {"select-old"}),
            Step("preedit2", "writer", "preedit-하", keys("preedit 하"), {"preedit1"}),
            Step("ime-final", "writer", "ime-final",
                 lambda r: (r.control("text 한"), r.witness_final()), final_deps),
            Step("publish", "collaborator", "publish-insert", publish, {"preedit1"}, barrier=publish_barrier),
            Step("edits", "agent", "edits", agent_edits),
            Step("preview", "agent", "preview", agent_do("preview"), {"edits"}),
            Step("commit", "agent", "commit", agent_do("commit"), {"preview"}),
            Step("tick1", "clock", "advance-100", lambda r: r.command("clock", "+100")),
            Step("tick2", "clock", "advance-100", lambda r: r.command("clock", "+100")),
        ]

    def run(self) -> list[str]:
        assert self.reader.read_line("startup") == f"Listening {self.sock}"
        failures: list[str] = []
        scheduler = Scheduler(self.steps(), self.seed)
        try:
            scheduler.run(self)
            self.check()
        except AssertionError as exc:
            failures.append(str(exc))
        self.schedule = scheduler.schedule
        return failures

    def check(self):
        heading = self.inspect("heading")
        assert heading["text"] == "Agent report", heading
        writer = self.inspect("paragraph.writer")
        assert writer["id"] == WRITER_ID and writer["text"] == "Write 한 here", writer
        assert writer["bounds"]["y"] > self.writer_y, writer
        self.wait_role("paragraph.inserted")
        status = self.inspect("status")["text"]
        assert status == "starts=1 ends=1 heading_history=1 writer_history=1", status
        edits = [ln for ln in self.trace_path.read_text().splitlines() if ln.startswith("EDIT ")]
        assert edits, "no edit trace"
        assert any("field=3" in ln and "anchor=6" in ln and "caret=9" in ln for ln in edits), \
            f"directional selection (anchor=6 caret=9) not in trace: {edits[-3:]}"
        last = edits[-1]
        assert "field=3" in last and "caret=9" in last and "anchor=9" in last, last
        text = bytes.fromhex([p for p in last.split() if p.startswith("text_hex=")][0][9:]).decode()
        assert text == "Write 한 here", last


def build(tmp: Path):
    app = tmp / "paragraph-interleaving"
    client = tmp / "dagda-client"
    subprocess.run([str(ROOT / "scripts/odin.sh"), "build", "examples/paragraph-interleaving",
                    "-collection:dagda=.", "-define:SEEDED_COLLABORATION=true", f"-out:{app}"],
                   cwd=ROOT, check=True)
    subprocess.run([str(ROOT / "scripts/odin.sh"), "build", "examples/dagda-client",
                    "-collection:dagda=.", f"-out:{client}"], cwd=ROOT, check=True)
    return app, client


def run_seed(app, client, tmp, seed, defect):
    run = Run(app, client, tmp, seed, defect)
    try:
        return run.run(), run.schedule
    finally:
        run.close()


def report(seed, failures, schedule, defect):
    flag = " --inject-defect" if defect else ""
    print(f"FAIL{' defect' if defect else ''} seed={seed}: {'; '.join(failures)}")
    print(f"  schedule: {' '.join(schedule)}")
    print(f"  replay: SEED={seed} python3 examples/paragraph-interleaving/tests/seeded_interleaving.py{flag}")


def main() -> int:
    args = sys.argv[1:]
    defect, hunt = "--inject-defect" in args, "--hunt" in args
    os.environ.setdefault("SDL_VIDEODRIVER", "dummy")
    os.environ.setdefault("SDL_AUDIODRIVER", "dummy")
    with tempfile.TemporaryDirectory(prefix="dagda-181-") as directory:
        tmp = Path(directory)
        app, client = build(tmp)
        single = os.environ.get("SEED")
        if single is not None:
            seed = int(single)
            failures, schedule = run_seed(app, client, tmp, seed, defect)
            if failures:
                report(seed, failures, schedule, defect)
                return 1
            print(f"PASS seed={seed} schedule={' '.join(schedule)}")
            return 0
        count = int(os.environ.get("SEEDS", "200"))
        if count <= 0:
            print(f"SEEDS must be >= 1, got {count}", file=sys.stderr)
            return 2
        if hunt:
            assert defect, "--hunt needs --inject-defect"
            for seed in range(count):
                failures, schedule = run_seed(app, client, tmp, seed, defect)
                if failures:
                    print(f"defect found at seed={seed}: {'; '.join(failures)}")
                    for i in range(3):
                        again, again_schedule = run_seed(app, client, tmp, seed, defect)
                        assert again == failures and again_schedule == schedule, \
                            f"replay {i} diverged: {again} vs {failures}"
                        print(f"replay {i + 1}/3 identical: seed={seed}")
                    return 0
            print(f"no defect failure in {count} seeds")
            return 1
        bad = 0
        for seed in range(count):
            failures, schedule = run_seed(app, client, tmp, seed, defect)
            if failures:
                bad += 1
                report(seed, failures, schedule, defect)
        print(f"{count - bad}/{count} seeds passed")
        return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
