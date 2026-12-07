# Seeded multi-user scheduling in tests (#181)

Hand-ordered scripts only try the interleavings someone wrote down. The
seeded harness in `examples/paragraph-interleaving/tests/seeded_interleaving.py`
instead runs a small reusable `Scheduler` over a dependency graph of steps
from several simulated participants against one real app, picking among
ready steps with `random.Random(seed)`. A seed plus the graph fully
determines the schedule; failures print the schedule and the exact replay
command. Scheduling lives entirely in tests: the app is only started with
the existing explicit development modes (`--control-stdin`,
`--driven-clock`, driver socket), and production code gains no scheduler.

## Scenario (paragraph-interleaving)

- **writer** (native input): clicks its paragraph, selects `OLD`
  directionally, composes IME ㅎ/하, commits 한 once.
- **collaborator**: the fixture is built `-define:SEEDED_COLLABORATION=true`,
  so on the writer's first composition a driven-clock host timer (150 ms)
  releases the real insertion worker (`publish_insert`) instead of starting
  it immediately; the collaborator step advances the driven clock past it.
  Default fixture builds start the worker immediately, unchanged. The
  publish step carries a Scheduler **completion barrier**: no next step is
  scheduled until `paragraph.inserted` is visible in a frame later than the
  pre-publish frame — worker → `request_rebuild` → host delivery, bounded
  at 5 s, after which the schedule fails promptly as blocked.
- **agent** (driver client): captures the heading revision, previews and
  commits a rename.
- **clock**: standalone driven-clock advances (#164); timer due times are
  in driven time, so any clock work can be what fires the insertion timer.

Every seed checks: the heading renamed exactly once (revision +1, one
history entry), the inserted paragraph arrived and the writer kept its ID
and moved down, the writer's committed text is exactly `Write 한 here`
with exactly one writer commit and one composition start/end
(`starts=1 ends=1 heading_history=1 writer_history=1`), and the
`DAGDA_EDIT_TRACE` file shows the directional selection (anchor 6 →
caret 9 over `OLD`) and the final caret after 한.

## Running

```sh
python3 examples/paragraph-interleaving/tests/seeded_interleaving.py          # 200 seeds, SDL dummy
SEED=15 python3 examples/paragraph-interleaving/tests/seeded_interleaving.py  # replay one seed
SEEDS=50 python3 examples/paragraph-interleaving/tests/seeded_interleaving.py # fewer seeds
```

## Deliberate ordering defect (recorded)

`--inject-defect` removes one dependency: the writer's IME final no longer
waits for the second preedit update (it still waits for publication), so
preedit-하 and the final are ready at once and the seed chooses their
order. Seeds that update first pass; seeds that commit first present the
commit, and the late preedit then starts a second composition
(`starts=2 ends=1 ...`), failing the checks above. It is conditional, not
universal: exactly the seeds whose schedule orders the final first fail.

Recorded reproduction (found by `--inject-defect --hunt`, replayed 3×
with identical failure and schedule; seed 0 under `--inject-defect`
passes, because its schedule updates the preedit before the final):

```sh
python3 examples/paragraph-interleaving/tests/seeded_interleaving.py --inject-defect --hunt
# defect found at seed=64: starts=2 ends=1 heading_history=1 writer_history=1
SEED=64 python3 examples/paragraph-interleaving/tests/seeded_interleaving.py --inject-defect
# FAIL defect seed=64 ... schedule: ... writer:preedit-ㅎ
#   collaborator:publish-insert writer:ime-final writer:preedit-하 agent:commit
```

CI runs the 200-seed sweep and the defect hunt on Linux.
