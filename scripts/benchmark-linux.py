#!/usr/bin/env python3
"""Measure native fixture builds in disposable worktrees. Emit one JSON record per line."""
import argparse
from collections import Counter
from contextlib import contextmanager
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import select
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
# Use the same input, acknowledgement and inspection path as the editor acceptance test.
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "examples/composition-conflict/tests"))
from e2e_composition_conflict import DeadlineLineReader, send_control, stop_process, wait_for_role_text

FLAGS = ["-collection:dagda=.", "-o:minimal", "-thread-count:4"]
EDITS = {
    "counter": ("c.count += 1", "c.count += 2"),
    "paragraph-interleaving": ('"Report", "First paragraph"', '"report", "First paragraph"'),
}


def output(*args, cwd=ROOT):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def emit(**record):
    print(json.dumps(record, separators=(",", ":")), flush=True)


def allocated(path):
    return int(output("du", "-s", "-B1", "--", path).split()[0])


@contextmanager
def worktree(path, revision):
    subprocess.run(["git", "worktree", "add", "--quiet", "--detach", path, revision], cwd=ROOT, check=True)
    try:
        yield path
    finally:
        subprocess.run(["git", "worktree", "remove", "--force", path], cwd=ROOT, check=True)


def compile_env(home, tmp):
    cache = home / ".cache"
    cache.mkdir(parents=True, exist_ok=True)
    tmp.mkdir(parents=True, exist_ok=True)
    return dict(PATH=os.environ["PATH"], LANG="C", HOME=str(home), XDG_CACHE_HOME=str(cache), TMPDIR=str(tmp))


def tree_rss_bytes(pid):
    # Linux exposes child process IDs per calling thread. A linker can be
    # launched by any compiler thread. Count each address space only once.
    pending, seen, pages = [str(pid)], set(), 0
    while pending:
        current = pending.pop()
        if current in seen:
            continue
        seen.add(current)
        proc = Path("/proc") / current
        try:
            pages += int((proc / "statm").read_text().split()[1])
            for children in proc.glob("task/*/children"):
                try:
                    pending.extend(children.read_text().split())
                except (FileNotFoundError, ProcessLookupError):
                    pass
        except (FileNotFoundError, ProcessLookupError):
            pass  # A process or thread exited during this snapshot.
    return pages * os.sysconf("SC_PAGE_SIZE")


def competing_compilers():
    counts = Counter()
    for entry in Path("/proc").iterdir():
        if entry.name.isdecimal():
            try:
                name = (entry / "comm").read_text().strip()
            except (FileNotFoundError, ProcessLookupError, PermissionError):
                continue
            if name in {"odin", "clang", "gcc", "cc1", "ld", "ld.lld", "lld", "rustc"} or name.startswith("clang-"):
                counts[name] += 1
    return dict(counts)


def measure_build(command, tree, env):
    before = competing_compilers()
    load = os.getloadavg()
    start = time.monotonic()
    proc = subprocess.Popen(command, cwd=tree, env=env, stdout=sys.stderr, start_new_session=True)
    peak = 0
    try:
        # Wake as soon as the compiler exits, even between memory samples.
        with os.fdopen(os.pidfd_open(proc.pid), "rb", buffering=0) as pidfd:
            while True:
                peak = max(peak, tree_rss_bytes(proc.pid))
                if select.select([pidfd], [], [], 0.01)[0]:
                    break
        _, status, usage = os.wait4(proc.pid, 0)
        proc.returncode = os.waitstatus_to_exitcode(status)
        wall = time.monotonic() - start
        if proc.returncode:
            raise subprocess.CalledProcessError(proc.returncode, command)
    finally:
        if proc.returncode is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
    return dict(wall_s=round(wall, 6), user_s=round(usage.ru_utime, 6), system_s=round(usage.ru_stime, 6),
                sampled_tree_peak_rss_B=peak, largest_process_peak_rss_B=usage.ru_maxrss * 1024,
                loadavg_before=load, other_compilers_before=before, other_compilers_after=competing_compilers())


def measure_runtime(tree, name, stage, client, sock, env):
    start = time.monotonic()
    proc = subprocess.Popen([tree / "build" / name, "--control-stdin", "--socket", sock],
                            cwd=tree, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    try:
        reader = DeadlineLineReader(proc.stdout)
        if reader.read_line("startup") != f"Listening {sock}":
            raise RuntimeError("missing driver startup acknowledgement")
        if name == "counter":
            send_control(proc, reader, "key tab")
            send_control(proc, reader, "key enter")
            role, expected = "counter.value", ("1" if stage == "clean" else "2")
        else:
            # The heading is the first canvas field. Append one character and
            # verify both the compiled initial value and its input handling.
            send_control(proc, reader, "click 60 36")
            send_control(proc, reader, "key end")
            send_control(proc, reader, "text !")
            role, expected = "heading", ("Report!" if stage == "clean" else "report!")
        wait_for_role_text(client, sock, role, expected)
        elapsed = time.monotonic() - start
        time.sleep(1)
        rollup = Path(f"/proc/{proc.pid}/smaps_rollup").read_text()
        rss = next(int(line.split()[1]) for line in rollup.splitlines() if line.startswith("Rss:")) * 1024
        send_control(proc, reader, "quit")
        if proc.wait(timeout=5):
            raise RuntimeError("fixture failed on shutdown")
        return dict(input_observed_s=round(elapsed, 6), observed_text=expected, idle_app_rss_B=rss)
    finally:
        stop_process(proc)


def linked_libraries(binary):
    # ldd lists the ELF interpreter and the transitive load-time library set.
    # Deduplicate hard links and resolved symlinks before summing bytes.
    libs = {}
    for line in output("ldd", binary).splitlines():
        if "=> not found" in line:
            raise RuntimeError(line)
        target = line.split("=>")[-1].strip().split()[0]
        if target.startswith("/"):
            path = Path(target).resolve(strict=True)
            stat = path.stat()
            libs[stat.st_dev, stat.st_ino] = (path.name, stat.st_size, stat.st_blocks * 512)
    return dict(libraries=sorted(item[0] for item in libs.values()), logical_B=sum(item[1] for item in libs.values()),
                allocated_B=sum(item[2] for item in libs.values()))


def measure_fixture(tree, name, compiler, shared_home, runtime_env, client, sock, repeat):
    build = tree / "build"
    env = compile_env(shared_home, build / "tmp")
    empty_build = allocated(build)
    source = tree / "examples" / name / "main.odin"
    executable = build / name
    args = ["build", f"examples/{name}", *FLAGS, f"-out:build/{name}"]
    for stage in ["clean", "edited"]:
        if stage == "edited":
            old, new = EDITS[name]
            content = source.read_text()
            if content.count(old) != 1:
                raise ValueError(f"one-line benchmark edit no longer matches {source}")
            source.write_text(content.replace(old, new))
        shared_before = allocated(shared_home)
        stats = measure_build([compiler, *args], tree, env)
        shared_after = allocated(shared_home)
        # Flush delayed allocation before stat/du on filesystems such as Btrfs.
        with executable.open("rb") as binary:
            os.fsync(binary.fileno())
        extra = output("git", "ls-files", "--others", "--", ".", ":(exclude)build", cwd=tree)
        if extra:
            raise RuntimeError(f"unaccounted checkout build outputs: {extra}")
        if repeat == 1 and stage == "clean":
            emit(record="linked_libraries", fixture=name, **linked_libraries(executable))
        emit(record="sample", sample=repeat, fixture=name, stage=stage, **stats, executable_B=executable.stat().st_size,
             checkout_retained_allocated_B=allocated(build) - empty_build,
             shared_home_before_B=shared_before, shared_home_after_B=shared_after,
             **measure_runtime(tree, name, stage, client, sock, runtime_env))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--samples", type=int, default=3, help="clean/edited pairs per fixture")
    parser.add_argument("--scratch", type=Path, help="existing parent directory for disposable worktrees")
    parser.add_argument("--revision", default="HEAD", help="committed source revision to measure")
    args = parser.parse_args()
    if platform.system() != "Linux" or not hasattr(os, "pidfd_open") or args.samples < 1:
        parser.error("requires Linux, Python with pidfd_open and a positive --samples")
    revision = output("git", "rev-parse", "--verify", f"{args.revision}^{{commit}}")
    pin = json.loads(output("git", "show", f"{revision}:dagda.lock"))["platforms"]["linux-amd64"]
    toolchain = (ROOT / ".tools" / f"odin-{pin['version']}").resolve(strict=True)
    compiler = toolchain / "odin"
    if output(compiler, "version").split()[-1] != pin["compiler_version"]:
        parser.error("installed Odin differs from the selected revision's pin")

    with tempfile.TemporaryDirectory(prefix="dagda-bench-", dir=args.scratch) as directory, \
         tempfile.TemporaryDirectory(prefix="dagda-sock-", dir="/tmp") as sockets:
        scratch = Path(directory).resolve()
        shared_home = scratch / "build-home"
        harness = scratch / "harness"
        runtime_env = dict(compile_env(harness / "home", harness / "tmp"),
                           SDL_VIDEODRIVER="dummy", SDL_AUDIODRIVER="dummy")
        sock = Path(sockets) / "app.sock"
        client = harness / "client"
        linker = output("clang", "-print-prog-name=ld")
        emit(record="environment", source=revision, started_utc=datetime.now(timezone.utc).isoformat(),
             odin_report=[line.strip() for line in output(compiler, "report").split("bug report:")[-1].strip().splitlines()],
             flags=FLAGS, sdl3_pkgconfig=output("pkg-config", "--modversion", "sdl3"),
             freetype_pkgconfig=output("pkg-config", "--modversion", "freetype2"),
             clang=output("clang", "--version").splitlines()[0],
             linker=output(linker, "--version").splitlines()[0], python=platform.python_version(),
             allowed_cpus=sorted(os.sched_getaffinity(0)), fs=output("stat", "-f", "-c", "%T", scratch),
             toolchain_allocated_B=allocated(toolchain), repeats=args.samples)
        for repeat in range(1, args.samples + 1):
            names = list(EDITS)
            if repeat % 2 == 0:
                names.reverse()
            for name in names:
                with worktree(scratch / f"{name}-{repeat}", revision) as tree:
                    if not client.exists():
                        subprocess.run([compiler, "build", "examples/dagda-client", *FLAGS, f"-out:{client}"],
                                       env=runtime_env, cwd=tree, stdout=sys.stderr, check=True)
                    measure_fixture(tree, name, compiler, shared_home, runtime_env, client, sock, repeat)
        emit(record="end", toolchain_allocated_B=allocated(toolchain), shared_home_B=allocated(shared_home))


if __name__ == "__main__":
    main()
