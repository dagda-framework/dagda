# Linux sweep, 2026-12-28

Same machine, harness and commands as [`linux-2026-12-27`](../linux-2026-12-27/README.md):

- **Machine:** an i7-1270P with 16 threads and 31 GiB of RAM, running Omarchy (Linux 7.3.10). The power profile was `power-saver`.
- **Display:** a private headless sway 1.12 with one 1920×1080 60 Hz output, through `linux_probe.py`.
- **Apps:** the same Electron 45.8.2 and Tauri 2 builds as the earlier run.
- **Dagda:** the `bench/desktop-compare` tree at `fe10cff`, which is main at `821f449` and includes #504 (idle appearance poll) and #505 (hover). Built with `-o:speed`.

| File | Command | Samples |
|---|---|---|
| `counter.jsonl` | `measure.py --samples 10` (one window) | 10 per app |
| `windows.jsonl` | `measure.py --samples 5 --windows 1,2,4,8` | 5 per app and count |
| `list.jsonl` | `measure.py --samples 5 --scene list --rows 10000,100000` | 5 per app and size |
| `agent.jsonl` | `agent.py --samples 5 --iterations 200` | 5 × 200 per app |

The sweep started once the 1-minute load average had stayed under 1.5 for 3 minutes. The median load over the samples was 1.5 for `counter`, 1.9 for `windows` and 1.6 for `list`. In the earlier run it was 15.8, 1.4 and 1.4. Each sample records `load_avg`.

## Changes from `linux-2026-12-27`

**Idle CPU** (ms per 10 s, `windows.jsonl`):

| Windows | Before | After |
|---|---|---|
| 1 | 8.8 | 3.9 |
| 8 | 71.1 | 9.2 |

**Memory** is unchanged within 2 MiB for every app.

**Launch and agent latency** for Dagda came out 5–15 % higher than in the earlier run, and Electron's agent latency rose too. A back-to-back run of the counter built at `81ba8b9` and at `fe10cff` gave the same figures within noise:

| Build | Press and see (ms) | Ready (ms) |
|---|---|---|
| `81ba8b9` | 0.80 | 154 |
| `fe10cff` | 0.77 | 144 |

So the difference between the two sweeps comes from the machine, not from Dagda.
