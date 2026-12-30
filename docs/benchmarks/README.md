# Native build and runtime footprint

The counter has a label and a button. The paragraph-interleaving editor has four field models, a canvas, per-field undo, IME handling, and a revision-checked rename action. Both use the native SDL host. Each sample builds the unmodified app in a fresh detached worktree, exercises it, changes one source line, and rebuilds and exercises it in the same worktree.

## Reproduce on Linux x86-64

Use Git, Python 3.10+ on Linux 5.3+ with readable procfs, GNU coreutils, pkg-config, Clang and a system linker. Install the native dependencies from the [first-app guide](../first-app.md). Run from the repository root with a scratch directory on the filesystem you want to measure. A default temporary directory may be RAM-backed.

```sh
bash scripts/setup-odin.sh
mkdir -p "$HOME/.cache"
python3 scripts/benchmark-linux.py --samples 3 --scratch "$HOME/.cache" > linux.jsonl
```

The default source revision is the current commit. To reproduce the published source revision, add `--revision 32f6bc822a402fd139262069384e6c28e1062a8b`. Output is JSON Lines, ending with an `end` record after every sample succeeds. The script removes its own worktrees, including temporary edits and outputs. Only the compiler setup and redirected results persist.

The measured compiler invocations are equivalent to the following commands in each worktree, with `ODIN` set to the absolute path of the installed compiler and `name` set to `counter` or `paragraph-interleaving`. The harness resolves the pinned Odin executable once and calls it directly. The compiler and system packages are installed before timing begins.

```sh
mkdir -p build/tmp
"$ODIN" build "examples/$name" -collection:dagda=. -o:minimal -thread-count:4 "-out:build/$name"
```

The warm edit changes `c.count += 1` to `c.count += 2`, or the initial heading string from `Report` to `report`. The prior executable stays in place and the same build command runs again. This measures the one-line edit/build loop with the compiler's ordinary developer settings. Odin's temporary objects are removed after each build. The reported edited time includes compilation and linking.

## What each number measures

- **Build wall and CPU.** A monotonic timer covers process launch through exit. Linux `wait4` supplies cumulative user and system CPU seconds for the compiler and the children it waited for, including the linker. Parallel CPU seconds can exceed wall seconds.
- **Peak build memory.** At roughly 10 ms intervals, the harness walks the compiler's threads and their child processes, sums each distinct process's resident pages, and records the largest sample. Samples can miss short peaks and count shared mappings in each process. The separate kernel `ru_maxrss` high-water mark is for the largest individual process. Its Linux KiB value is converted to bytes.
- **Disk left by the build.** The executable length is in bytes. Retained checkout allocation is GNU `du -s -B1 build` minus the initially empty output and temp directories. The script flushes the executable and checks for untracked build output elsewhere in the worktree, including ignored files. The edited value is the total left after replacement. Git metadata, tracked source, the probe executable, and the raw measurement log are outside the build output.
- **Shared disk.** All builds share the pinned compiler distribution and one initially empty private `HOME` and `XDG_CACHE_HOME`. Every checkout has its own `TMPDIR` inside `build`. The log records the private home's allocation before and after each build, the compiler installation at both ends of the run, and the distinct load-time shared libraries/interpreter resolved by `ldd` for each fixture. Library totals count each device/inode once and exclude development tools, fonts and optional runtime-loaded libraries. Both apps can share those files.
- **Startup through input.** Wall time begins before launching the app and ends when the external driver observes its updated model. Injected SDL events activate the counter with Tab and Enter. In the editor they click the heading, move to End, and append `!`. Startup includes test-control acknowledgements, driver process launch and inspection polling. The native software window uses SDL's dummy video/audio backends. Display-server startup, compositor presentation and physical input latency require a separate desktop run.
- **Idle runtime memory.** After observing the change, the harness sends no further input for one second and reads the app's `Rss` from Linux `smaps_rollup`. It includes resident shared mappings. The driver client has already exited.

## Linux baseline

The [raw repeated samples](linux-x86_64.jsonl) record every build and input check. The host was a 12th Gen Intel Core i7-1270P, 16 available logical CPUs, 31,747 MiB RAM, Omarchy Linux 7.2.15-4 and a disk-backed Btrfs home directory. AC power was connected and the CPU governor was `powersave`. Odin dev-2026-12-nightly:709b1cf ships LLVM 20.1.8. The host supplied Clang 23.1.3, GNU ld 2.47, glibc 2.44, SDL 3.4.18, FreeType 2.15.0 and Liberation fonts 2.1.5. The FreeType pkg-config module reports its interface version 26.7.20.

The harness built a separate driver client before the first sample. It ran fixture builds serially, alternating their order by repetition. The OS page cache was left intact across worktrees and stages. File residency was uncontrolled. Other release builds ran on the same development machine. The snapshots counted zero to five other Odin processes, so build-to-build wall time also reflects contention. The log includes the load averages and snapshots of common competing compiler processes immediately before and after each build. Processes that start and finish between snapshots can go unobserved.

Median of three independent worktrees per fixture. KiB and MiB use powers of two. Build CPU columns are seconds.

| Fixture | Build | Wall s | User s | System s | Tree peak MiB | Retained KiB | Input ms | Idle MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Counter | Clean | 6.35 | 11.41 | 2.74 | 683.7 | 1688.0 | 31.8 | 11.9 |
| Counter | Edited | 3.69 | 10.65 | 2.71 | 683.3 | 1688.0 | 26.7 | 11.9 |
| Editor | Clean | 3.62 | 10.13 | 2.60 | 687.2 | 1708.0 | 36.2 | 16.0 |
| Editor | Edited | 4.66 | 10.90 | 2.70 | 686.2 | 1708.0 | 32.7 | 16.1 |

The pinned compiler distribution occupied 258.86 MiB once. Both apps resolved the same ten system ELF files, totaling 8.24 MiB allocated on this host. Across all twelve builds the private shared build home grew by zero bytes. The checkout allocation in the table is the additional footprint per independent build.

Apple Silicon macOS and Windows x64 have no native benchmark samples in this dataset.

## Test suites out of app builds

[test-guards](test-guards/README.md) records how much of an app build the `dagda/` test suites cost before they were guarded with `#+test` (#260), with paired timings and the check that keeps them out.

## Code view 100,000-line frame budget

[code-view](code-view/README.md) documents the 16.67 ms p95 frame budget enforced in CI for cold jumps, scrolling, one-line edits, and unclosed block-comment edits on a 100,000-line syntax-highlighted file (#409).

## CI performance budgets

[Performance budgets](../perf-budgets.md) documents the repository budgets in `perf/budgets.json`, the pull-request gate (`perf/check_budgets.py`) run in `linux-tools`, and the deliberate slowdown test (#172).
