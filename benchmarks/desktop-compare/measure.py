#!/usr/bin/env python3
"""Launch app bundles in turn and measure each from outside. Emit one JSON record per line.

    python3 benchmarks/desktop-compare/measure.py --app dagda=dist/Counter.app --app other=path/Other.app
    python3 benchmarks/desktop-compare/measure.py --windows 1,2,4,8 --app ...
    python3 benchmarks/desktop-compare/measure.py --scene list --rows 10000,100000 \\
        --app dagda=Dagda.app --app other-dom=Other.app,BENCH_LIST=dom ...

Every bundle is measured the same way by probe.swift: launch until its windows
are on screen, idle memory and CPU of the whole process tree, and bundle size.
On Linux, linux_probe.py does the same in a private headless sway, and each
--app is an executable (LABEL=PATH[,SIZE=DIR][,KEY=VALUE...]; SIZE names the
directory whose size is the app's size, default the executable alone).
With --windows, each app is launched with BENCH_WINDOWS set to each count in
turn and must open that many windows. With --scene list, each app shows a
list of BENCH_ROWS rows that scrolls itself on a fixed schedule, and each
sample adds the memory and CPU of that scroll. KEY=VALUE pairs after an
app's path, separated by commas, go into its environment.
"""
import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]

# The list starts scrolling this long after the app's clock starts, which is
# before its window appears, so the idle reading always comes first.
SCROLL_LEAD_S = 1.5
# The reading after the scroll comes this long after the scroll is due to end.
SCROLL_TAIL_S = 1.0


def emit(out, **record):
    out.write(json.dumps(record, separators=(",", ":")) + "\n")
    out.flush()


def probe(binary, *args):
    result = subprocess.run([str(binary), *map(str, args)], capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"probe {' '.join(map(str, args))}: {result.stderr.strip()}")
    return json.loads(result.stdout)


def build_probe(out_dir):
    out_dir.mkdir(parents=True, exist_ok=True)
    binary = out_dir / "desktop-compare-probe"
    subprocess.run(["swiftc", "-O", str(HERE / "probe.swift"), "-o", str(binary)], check=True)
    return binary


class MacProbe:
    """probe.swift: apps are .app bundles opened with open -n."""

    def __init__(self, build_dir):
        self.binary = build_probe(build_dir)

    def launch(self, app, timeout_s, windows, env):
        launched = probe(self.binary, "launch", app, timeout_s, windows, *env)
        return launched["pid"], launched

    def tree(self, handle):
        return probe(self.binary, "tree", handle)

    def stop(self, handle):
        return probe(self.binary, "stop", handle)

    def host(self):
        return mac_host()

    def close(self):
        pass


class LinuxProbe:
    """linux_probe.py: apps are executables run in a private headless sway."""

    def __init__(self, build_dir):
        import linux_probe
        self.lp = linux_probe
        self.sway = linux_probe.Sway()

    def launch(self, app, timeout_s, windows, env):
        a = self.lp.App(self.sway, app, env=[f"BENCH_WINDOWS={windows}", *env])
        try:
            return a, a.wait_windows(windows, timeout_s)
        except Exception as e:
            a.stop()
            raise RuntimeError(f"{app}: {e}") from None

    def tree(self, handle):
        return handle.tree()

    def stop(self, handle):
        return handle.stop()

    def host(self):
        return self.lp.host(self.sway)

    def close(self):
        self.sway.close()


def bundle_size(app):
    allocated = int(subprocess.check_output(["du", "-sk", str(app)], text=True).split()[0]) * 1024
    files = [app] if app.is_file() else [p for p in app.rglob("*") if p.is_file() and not p.is_symlink()]
    apparent = sum(p.stat().st_size for p in files)
    return dict(bundle_allocated_B=allocated, bundle_apparent_B=apparent)


def mac_host():
    def sysctl(key):
        return subprocess.check_output(["sysctl", "-n", key], text=True).strip()

    displays = subprocess.run(["system_profiler", "SPDisplaysDataType", "-json"], capture_output=True, text=True)
    return dict(
        macos=platform.mac_ver()[0],
        cpu=sysctl("machdep.cpu.brand_string"),
        memory_B=int(sysctl("hw.memsize")),
        logical_cpus=os.cpu_count(),
        load_avg=os.getloadavg(),
        displays=json.loads(displays.stdout or "{}").get("SPDisplaysDataType", []),
        swiftc=subprocess.check_output(["swiftc", "--version"], text=True, stderr=subprocess.STDOUT).splitlines()[0],
    )


# Linux readings beyond footprint and RSS, recorded when present.
EXTRA_MEMORY = ("uss_B", "gpu_B", "cgroup_memory_B")


def sample(backend, label, app, env, windows, idle_s, cpu_window_s, timeout_s, scroll_s=None):
    handle, launched = backend.launch(app, timeout_s, windows, env)
    extra = {}
    try:
        time.sleep(idle_s)
        rest = backend.tree(handle)
        start = rest
        if scroll_s is not None:
            time.sleep(SCROLL_LEAD_S + scroll_s / 2)
            mid = backend.tree(handle)
            time.sleep(scroll_s / 2 + SCROLL_TAIL_S)
            start = backend.tree(handle)
            extra = dict(
                scroll_s=scroll_s,
                scroll_footprint_B=mid["footprint_B"],
                scroll_processes=len(mid["processes"]),
                scroll_cpu_s=round(start["cpu_s"] - rest["cpu_s"], 6),
                after_scroll_footprint_B=start["footprint_B"],
                **{f"scroll_{k}": mid[k] for k in EXTRA_MEMORY if k in mid},
            )
        time.sleep(cpu_window_s)
        end = backend.tree(handle)
    finally:
        stopped = backend.stop(handle)
    return dict(
        app=label,
        windows=windows,
        process_s=round(launched["process_s"], 6),
        window_s=round(launched["window_s"], 6),
        idle_footprint_B=rest["footprint_B"],
        idle_rss_B=rest["rss_B"],
        idle_processes=len(rest["processes"]),
        idle_cpu_s=round(end["cpu_s"] - start["cpu_s"], 6),
        cpu_window_s=cpu_window_s,
        responsible_lookup=rest["responsible_lookup"],
        processes=rest["processes"],
        killed_after_sigterm=stopped["killed"],
        **{f"idle_{k}": rest[k] for k in EXTRA_MEMORY if k in rest},
        **extra,
    )


def summary(records, labels, axis, counts):
    mib = lambda b: b / 2**20
    gpu = all("idle_gpu_B" in r for r in records)
    rows = []
    for label in labels:
        base = None
        for n in counts:
            rs = [r for r in records if r["app"] == label and r[axis] == n]
            med = lambda k: statistics.median(r[k] for r in rs)
            fp = mib(med("idle_footprint_B"))
            line = (f"{label:<16} {n:>7} {med('window_s') * 1000:>9.1f} {fp:>10.1f} "
                    f"{mib(med('idle_rss_B')):>8.1f}")
            if gpu:
                line += f" {mib(med('idle_gpu_B')):>8.1f}"
            if axis == "rows":
                line += (f" {mib(med('scroll_footprint_B')):>10.1f} {med('scroll_cpu_s') * 1000:>10.1f}"
                         f" {med('idle_cpu_s') * 1000:>9.1f} {med('idle_processes'):>6.0f}")
            else:
                if n == counts[0]:
                    base = (n, fp)
                per = f"{(fp - base[1]) / (n - base[0]):>9.1f}" if n != base[0] else f"{'':>9}"
                line += f" {med('idle_cpu_s') * 1000:>9.1f} {med('idle_processes'):>6.0f} {per}"
            rows.append(line)
    head = f"{'app':<16} {axis:>7} {'window ms':>9} {'footprint':>10} {'rss MiB':>8}"
    if gpu:
        head += f" {'gpu MiB':>8}"
    if axis == "rows":
        head += f" {'scroll MiB':>10} {'scroll cpu':>10} {'idle cpu':>9} {'procs':>6}"
    else:
        head += f" {'cpu ms':>9} {'procs':>6} {'MiB/win':>9}"
    return "\n".join([head, *rows])


def counts_arg(parser, flag, value):
    try:
        counts = sorted({int(n) for n in value.split(",")})
    except ValueError:
        parser.error(f"{flag} {value}: expected counts such as 1,2,4,8")
    if not counts or counts[0] < 1:
        parser.error(f"{flag}: counts start at 1")
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", action="append", required=True,
                        metavar="LABEL=PATH.app[,KEY=VALUE...] (Linux: LABEL=EXE[,SIZE=DIR][,KEY=VALUE...])")
    parser.add_argument("--samples", type=int, default=10)
    parser.add_argument("--scene", choices=["counter", "list"], default="counter")
    parser.add_argument("--windows", default="1", help="comma-separated window counts, such as 1,2,4,8")
    parser.add_argument("--rows", default="10000", help="list scene: comma-separated row counts")
    parser.add_argument("--scroll", type=float, default=5.0, help="list scene: seconds of scrolling")
    parser.add_argument("--scroll-speed", type=int, default=4000, help="list scene: points per second")
    parser.add_argument("--warmup", type=int, default=1, help="unrecorded launches of each app first")
    parser.add_argument("--idle", type=float, default=5.0, help="seconds after the window appears before reading memory")
    parser.add_argument("--cpu-window", type=float, default=10.0, help="seconds of idle CPU to measure")
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--settle", type=float, default=2.0, help="seconds between launches")
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build")
    args = parser.parse_args()
    linux = sys.platform.startswith("linux")
    if sys.platform != "darwin" and not linux:
        parser.error("this harness measures macOS app bundles or Linux executables")

    apps, sizes = [], {}
    for spec in args.app:
        label, _, rest = spec.partition("=")
        path, *env = rest.split(",")
        app = Path(path).resolve()
        size = [e for e in env if e.startswith("SIZE=")]
        env = [e for e in env if not e.startswith("SIZE=")]
        ok = (os.access(app, os.X_OK) and app.is_file()) if linux else (app / "Contents/Info.plist").is_file()
        if not label or not ok or any("=" not in e for e in env):
            parser.error(f"--app {spec}: expected " + ("LABEL=EXE[,SIZE=DIR][,KEY=VALUE...]" if linux
                                                         else "LABEL=PATH.app[,KEY=VALUE...]"))
        sizes[label] = Path(size[-1].split("=", 1)[1]).resolve() if size else app
        apps.append((label, app, env))

    if args.scene == "list":
        axis, counts = "rows", counts_arg(parser, "--rows", args.rows)
    else:
        axis, counts = "windows", counts_arg(parser, "--windows", args.windows)

    def run(label, app, env, n, idle_s, cpu_window_s):
        if axis == "windows":
            return sample(backend, label, app, env, n, idle_s, cpu_window_s, args.timeout)
        env = [*env, "BENCH_SCENE=list", f"BENCH_ROWS={n}", *scroll_env(idle_s)]
        r = sample(backend, label, app, env, 1, idle_s, cpu_window_s, args.timeout, args.scroll)
        r.update(rows=n, scroll_speed=args.scroll_speed)
        return r

    def scroll_env(idle_s):
        return [f"BENCH_SCROLL_AT_MS={int((idle_s + SCROLL_LEAD_S) * 1000)}",
                f"BENCH_SCROLL_MS={int(args.scroll * 1000)}", f"BENCH_SCROLL_PX_S={args.scroll_speed}"]

    out = sys.stdout
    backend = (LinuxProbe if linux else MacProbe)(args.build_dir)
    try:
        measure(args, apps, sizes, axis, counts, run, backend, out)
    finally:
        backend.close()


def measure(args, apps, sizes, axis, counts, run, backend, out):
    rev = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    emit(out, type="start", time=datetime.now(timezone.utc).isoformat(), dagda_revision=rev, host=backend.host(),
         samples=args.samples, warmup=args.warmup, idle_s=args.idle, cpu_window_s=args.cpu_window,
         scene=args.scene, **({"row_counts": counts, "scroll_s": args.scroll, "scroll_speed": args.scroll_speed}
                              if axis == "rows" else {"window_counts": counts}))
    for label, app, env in apps:
        emit(out, type="bundle", app=label, path=str(app), env=env, size_path=str(sizes[label]),
             **bundle_size(sizes[label]))

    for _ in range(args.warmup):
        for label, app, env in apps:
            run(label, app, env, counts[-1], 0.5, 0.1)
            time.sleep(args.settle)

    records = []
    runs = [(label, app, env, n) for n in counts for label, app, env in apps]
    for i in range(args.samples):
        # Rotate the order so no app or count always runs first or last.
        order = runs[i % len(runs):] + runs[: i % len(runs)]
        for label, app, env, n in order:
            r = run(label, app, env, n, args.idle, args.cpu_window)
            r.update(type="sample", index=i, load_avg=os.getloadavg())
            emit(out, **r)
            records.append(r)
            time.sleep(args.settle)

    emit(out, type="end", time=datetime.now(timezone.utc).isoformat())
    if axis == "rows":
        note = (" scroll MiB is the footprint halfway through the scroll, scroll cpu the CPU ms"
                " from the idle reading to just after the scroll, idle cpu the ms over --cpu-window after it")
    else:
        note = " MiB/win is the footprint added per window over the smallest count"
    print(f"\nMedians (footprint and rss in MiB, summed over the process tree;{note})", file=sys.stderr)
    print(summary(records, [label for label, _, _ in apps], axis, counts), file=sys.stderr)


if __name__ == "__main__":
    main()
