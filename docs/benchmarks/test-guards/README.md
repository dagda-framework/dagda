# Test suites out of app builds (#260)

The `dagda/` packages hold 123 `*_test.odin` files, 49,264 lines at
`6f31604`. Odin compiles every file of an imported package, so before #262
every app build parsed and type-checked those suites as well. Since #262,
each test file starts with the `#+test` file directive. The compiler then
includes it only in `odin test` builds of its package. No test code moved:
the suites keep their package-private access and their commands.

## What is checked, and where

[`tests/test-guards/check_test_guards.py`](../../../tests/test-guards/check_test_guards.py)
runs in the Linux CI job. It does two things:

1. **Every test file is guarded.** Each `dagda/**/*_test.odin` must start
   with `#+test`. A new test file without it fails CI.
2. **The compiler honours the guard.** In a scratch copy of the tree, the
   script adds a file with a deliberate type error to `dagda` and to
   `dagda/sdlhost`:

   | Probe file | `odin check examples/counter` | `odin test` of the package |
   | --- | --- | --- |
   | With `#+test` | passes: the file is left out of the app | fails on the probe: the file is compiled |
   | Without `#+test` (control) | fails on the probe | — |

   The control shows the probe can tell the difference.

Every package with test files runs its suite under `odin test` in CI:

| Package | Linux | macOS | Windows |
| --- | --- | --- | --- |
| `dagda` | yes | yes | yes |
| `dagda/driver` | yes | yes | yes |
| `dagda/sdlhost` | yes | yes | yes |
| `dagda/controls` | yes | yes | yes |

Before #260, macOS ran only `dagda/sdlhost`, and Windows did not run
`dagda/controls`. Both gaps are now closed.

## Paired timings

[`bench.py`](bench.py) exports one Git revision twice into a scratch
directory. In the "with-tests" copy it removes the first line (`#+test`) of
each `dagda/**/*_test.odin`; that is the only difference. For
`examples/paragraph-interleaving` it then times:

- `odin check`;
- an `-o:minimal` build, with `-thread-count:4` and Odin's `-show-timings`
  phases.

Both variants run in each pair, and the variant that goes first alternates
from pair to pair. Pair 0 is a warm-up: it is recorded but not summarised.

```sh
bash scripts/setup-odin.sh
python3 docs/benchmarks/test-guards/bench.py --pairs 9 --cpus 0-3 > linux.jsonl
python3 docs/benchmarks/test-guards/bench.py --summarize linux.jsonl
```

`--cpus` pins the compiler with `taskset` (Linux only). Leave it out
elsewhere. `--revision` measures another commit.

### Linux x86-64, revision `6f31604`

The raw records are in [linux-x86_64.jsonl](linux-x86_64.jsonl).

- **Machine.** 12th Gen Intel Core i7-1270P, 16 logical CPUs, Omarchy
  Linux 7.2.15-4. The compiler was Odin dev-2026-12-nightly:709b1cf,
  pinned to CPUs 0-3.
- **Measured pairs.** Eight, after the warm-up pair.
- **Load.** This is a shared development machine. The load average rose
  from 5.0 to 16.2 during the run, and three other Odin processes were
  running at the end.

| Operation | Measure (median) | With tests | Guarded | Change |
| --- | --- | ---: | ---: | ---: |
| check | wall s | 0.937 | 0.712 | −24.0% |
| check | type check ms | 663 | 486 | −26.7% |
| check | parse ms | 219 | 175 | −20.3% |
| build | wall s | 7.159 | 6.964 | −2.7% |
| build | type check ms | 681 | 528 | −22.5% |
| build | parse ms | 224 | 175 | −22.0% |

**Check.** The guarded tree was faster in all 8 measured pairs. The median
paired difference was −0.214 s, and the per-pair differences ranged from
−0.178 to −0.236 s.

**Build.** The guarded tree was faster in 6 of 8 pairs, with a median paired
difference of −0.20 s. Two pairs ran under contention:

- one guarded build took 16.8 s;
- in another pair, the guarded build was 0.51 s slower.

The build's type-check and parse phases were each about 22% shorter. The
build's total is dominated by code generation and linking, which the guard
does not change: test procedures were never emitted.

### Earlier measurement, v0.11.0 trees

[v0.11.0-pairs.jsonl](v0.11.0-pairs.jsonl) holds the raw records of the
first measurement. [v0.11.0-bench.py](v0.11.0-bench.py) is the script that
produced them. It ran on the same machine and compiler, pinned to four
CPUs, with other agents active.

- **What it compared.** Two detached v0.11.0 trees. The only difference
  was the `dagda/` part of #262, which added the guards.
- **Pairs.** Six measured pairs after one warm-up pair, in alternating order.
- **Results (medians).**
  - check: 0.961 s with tests, 0.761 s guarded;
  - `-o:minimal` build: 7.661 s with tests, 7.112 s guarded.

That script expects the two trees to exist. `bench.py` replaces it by
building both variants from one checkout.

### Not measured here

The issue's own numbers come from an Apple M4. There, a 163 ms type check
fell to 82 ms when the test files were removed, out of an 857 ms total.
This dataset has no macOS or Windows timings.
