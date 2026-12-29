# Linux sweep, 2026-12-27

- **Machine:** an i7-1270P with 16 threads and 31 GiB of RAM, running Omarchy (Linux 7.3.10). The power profile was `power-saver`.
- **Display:** every app ran in a private headless sway 1.12 with one 1920×1080 60 Hz output, through `linux_probe.py`.
- **Dagda:** the `bench/desktop-compare` tree at `81ba8b9`. That is main with #496 and #502, but without #504 (idle appearance poll) or #505 (hover). Built with `-o:speed`.
- **Electron 45.8.2** (`electron-packager`) and **Tauri 2** (`tauri build --no-bundle`, WebKitGTK 2.52) are built from `apps/` with each app's `build:linux` script.
- **Memory** is PSS summed over each app's processes, which means all the processes in its systemd scopes. `idle_gpu_B` comes from DRM fdinfo.

| File | Command | Samples |
|---|---|---|
| `counter.jsonl` | `measure.py --samples 10` (one window) | 10 per app |
| `windows.jsonl` | `measure.py --samples 5 --windows 1,2,4,8` | 5 per app and count |
| `list.jsonl` | `measure.py --samples 5 --scene list --rows 10000,100000` | 5 per app and size |
| `agent.jsonl` | `agent.py --samples 5 --iterations 200` | 5 × 200 per app |

The `.txt` files hold each run's median table.

**Load.** Another build ran on the machine during the `counter` run: the 1-minute load average had a median of 15.8 over its samples. Its launch and CPU figures are not comparable. Its memory figures are, since a busy CPU does not change what an idle app keeps resident. For launch time and idle CPU, use `windows.jsonl` at one window. There the median load was 1.4, and each sample records `load_avg`. The `list` run's median load was also 1.4.

**Since this run:**
- #504 lowered Dagda's idle CPU on Linux. With one window it went from 8.9 to 5.1 ms per 10 s, and with eight windows from 66.8 to 12.2 ms.
- #505 lowered the cost of a hover in large frames.

Neither is reflected in these files.
