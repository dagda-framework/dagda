"""Measure a Linux app from outside, the same way for every framework.

The Linux counterpart of probe.swift, used by measure.py and agent.py.

Every app runs in a private headless sway (a Wayland compositor with one
1920x1080 60 Hz output and no screen), so it never opens a window on the
desktop, every app gets the same output, and no window is ever occluded.
Each app is started in its own systemd user scope, and its cgroup is the
process tree: it holds every process the app starts, including WebKit's
sandboxed helpers and processes that have exited (for CPU).

- memory: PSS from /proc/PID/smaps_rollup, summed over the cgroup's
  processes. PSS splits each shared page between the processes mapping
  it, so a library shared with the rest of the desktop counts only its
  share. USS (private pages) and RSS are recorded too.
- GPU memory: drm-resident-* from each DRM file's fdinfo, once per client.
- CPU: usage_usec from the cgroup's cpu.stat.
- windows: sway's tree, toplevels owned by a process in the cgroup.
"""
import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import tempfile
import time
from pathlib import Path

IPC_MAGIC = b"i3-ipc"
IPC_RUN_COMMAND = 0
IPC_GET_TREE = 4

# The grid every benchmark app asks for: 4 per row, 380 by 240 apart, from
# (40, 60). Wayland clients cannot place their own windows, so the probe
# moves them there once they appear.
GRID_X0, GRID_Y0, GRID_DX, GRID_DY, GRID_COLS = 40, 60, 380, 240, 4

SWAY_CONFIG = """\
output HEADLESS-1 resolution 1920x1080@60Hz position 0 0 scale 1
for_window [all] floating enable, border none
focus_on_window_activation none
"""


def runtime_dir():
    return os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"


class Sway:
    """A headless sway for the apps under test, and a client for its IPC."""

    def __init__(self):
        self.dir = Path(tempfile.mkdtemp(prefix="bench-sway."))
        (self.dir / "config").write_text(SWAY_CONFIG)
        rt = runtime_dir()
        before = set(os.listdir(rt))
        env = self._base_env()
        env.update(WLR_BACKENDS="headless", WLR_LIBINPUT_NO_DEVICES="1")
        self.log = open(self.dir / "sway.log", "wb")
        self.proc = subprocess.Popen(["sway", "-c", str(self.dir / "config")], env=env,
                                     stdout=self.log, stderr=subprocess.STDOUT, start_new_session=True)
        deadline = time.monotonic() + 10
        self.display = self.ipc_path = None
        while time.monotonic() < deadline and not (self.display and self.ipc_path):
            if self.proc.poll() is not None:
                raise RuntimeError(f"sway exited {self.proc.returncode}; see {self.dir / 'sway.log'}")
            for name in set(os.listdir(rt)) - before:
                if name.startswith("wayland-") and not name.endswith(".lock"):
                    self.display = name
                if name.startswith("sway-ipc.") and name.endswith(f".{self.proc.pid}.sock"):
                    self.ipc_path = os.path.join(rt, name)
            time.sleep(0.02)
        if not (self.display and self.ipc_path):
            self.close()
            raise RuntimeError("headless sway did not come up within 10 s")
        outputs = self.ipc(1)  # GET_OUTPUTS
        self.outputs = [dict(name=o["name"], mode=o.get("current_mode")) for o in outputs]

    @staticmethod
    def _base_env():
        env = dict(os.environ)
        for k in ("WAYLAND_DISPLAY", "DISPLAY", "SWAYSOCK", "HYPRLAND_INSTANCE_SIGNATURE", "I3SOCK"):
            env.pop(k, None)
        env.setdefault("XDG_RUNTIME_DIR", runtime_dir())
        env.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path={runtime_dir()}/bus")
        return env

    def app_env(self):
        """The environment an app under test runs in: this sway, no X server."""
        env = self._base_env()
        env.update(WAYLAND_DISPLAY=self.display, SWAYSOCK=self.ipc_path, XDG_SESSION_TYPE="wayland",
                   GDK_BACKEND="wayland", SDL_VIDEODRIVER="wayland", ELECTRON_OZONE_PLATFORM_HINT="wayland")
        return env

    def ipc(self, kind, payload=b""):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.connect(self.ipc_path)
            s.sendall(IPC_MAGIC + struct.pack("<II", len(payload), kind) + payload)
            head = _recv_exact(s, 14)
            length, _ = struct.unpack("<II", head[6:])
            return json.loads(_recv_exact(s, length))

    def windows(self, pids):
        """Mapped toplevels owned by any of pids, oldest first."""
        found = []

        def walk(node):
            if node.get("pid") in pids and node.get("type") in ("con", "floating_con"):
                r = node.get("rect", {})
                if r.get("width", 0) > 1 and r.get("height", 0) > 1:
                    found.append(node)
            for child in node.get("nodes", []) + node.get("floating_nodes", []):
                walk(child)

        walk(self.ipc(IPC_GET_TREE))
        return sorted(found, key=lambda n: n["id"])

    def place(self, windows):
        cmds = []
        for i, w in enumerate(windows):
            x = GRID_X0 + (i % GRID_COLS) * GRID_DX
            y = GRID_Y0 + (i // GRID_COLS) * GRID_DY
            cmds.append(f"[con_id={w['id']}] move absolute position {x} {y}")
        if cmds:
            self.ipc(IPC_RUN_COMMAND, "; ".join(cmds).encode())

    def close(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        self.log.close()
        shutil.rmtree(self.dir, ignore_errors=True)


def _recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise OSError("sway IPC closed")
        buf += chunk
    return buf


class App:
    """One app under test, started in its own systemd user scope."""

    def __init__(self, sway, exe, args=(), env=(), unit=None):
        self.sway = sway
        env_map = sway.app_env()
        for kv in env:
            k, _, v = kv.partition("=")
            env_map[k] = v
        unit = unit or f"bench-{os.getpid()}-{time.monotonic_ns()}"
        self.unit = unit
        cmd = ["systemd-run", "--user", "--scope", "--quiet", "--collect", f"--unit={unit}", "--", str(exe), *args]
        self.start = time.perf_counter()
        # systemd-run --scope execs the command, so this pid is the app's.
        log = os.environ.get("BENCH_APP_LOG")
        out = open(log, "ab") if log else subprocess.DEVNULL
        self.proc = subprocess.Popen(cmd, env=env_map, stdin=subprocess.DEVNULL, stdout=out, stderr=out)
        if log:
            out.close()
        self.pid = self.proc.pid
        # Every cgroup the app's processes are in. Chromium moves its main
        # process into a scope of its own (app-NAME-PID.scope) and leaves its
        # helpers in ours, so the app is the union.
        self.groups = {}
        self.members = set()
        self.own_cgroup = _cgroup_of(os.getpid())

    def elapsed(self):
        return time.perf_counter() - self.start

    def _refresh(self):
        candidates = {self.pid} | self.members
        for d in list(self.groups.values()):
            candidates |= _procs(d)
        for pid in candidates:
            path = _cgroup_of(pid)
            if path is None:
                continue
            ours = path.endswith(f"/{self.unit}.scope")
            # Before systemd-run has moved it the process is still in the
            # caller's cgroup, which may be a session scope: never count
            # that. A scope the app moved into counts only for a process
            # this app started.
            moved = (path != self.own_cgroup and "/app.slice/" in path and path.endswith(".scope")
                     and (pid == self.pid or pid in self.members))
            if ours or moved:
                self.groups.setdefault(path, Path("/sys/fs/cgroup") / path.lstrip("/"))
                self.members.add(pid)

    def pids(self):
        self._refresh()
        found = set()
        for d in self.groups.values():
            found |= _procs(d)
        if not self.groups and Path(f"/proc/{self.pid}").exists():
            found.add(self.pid)
        return found

    def wait_windows(self, n, timeout):
        """Seconds from start until n windows are mapped, then lay them out on the grid."""
        process_s = None
        while self.elapsed() < timeout:
            if self.proc.poll() is not None and not self.pids():
                raise RuntimeError(f"exited with {self.proc.returncode} before its windows appeared")
            if process_s is None and Path(f"/proc/{self.pid}").exists():
                process_s = self.elapsed()
            wins = self.sway.windows(self.pids())
            if len(wins) >= n:
                window_s = self.elapsed()
                self.sway.place(wins)
                return dict(pid=self.pid, process_s=process_s or window_s, window_s=window_s, windows=n)
            time.sleep(0.002)
        got = len(self.sway.windows(self.pids()))
        raise RuntimeError(f"{got} of {n} windows within {timeout} s")

    def tree(self):
        procs = [p for p in (_usage(pid) for pid in sorted(self.pids())) if p]
        if not procs:
            raise RuntimeError(f"pid {self.pid} is not running")
        cpu_s = sum(p["cpu_s"] for p in procs)
        cgroup_mem = None
        if self.groups:
            try:
                usec = mem = 0
                for d in self.groups.values():
                    stat = dict(l.split() for l in (d / "cpu.stat").read_text().splitlines())
                    usec += int(stat["usage_usec"])  # every process the scope ever held
                    mem += int((d / "memory.current").read_text())
                cpu_s, cgroup_mem = usec / 1e6, mem
            except (OSError, KeyError, ValueError):
                pass
        gpu, seen = 0, set()
        for p in procs:
            for client, resident in p.pop("drm"):
                if client not in seen:
                    seen.add(client)
                    gpu += resident
        return dict(
            pid=self.pid,
            responsible_lookup="cgroup" if self.groups else "pid",
            cgroups=sorted(self.groups),
            processes=procs,
            footprint_B=sum(p["pss_B"] for p in procs),
            pss_B=sum(p["pss_B"] for p in procs),
            uss_B=sum(p["uss_B"] for p in procs),
            rss_B=sum(p["rss_B"] for p in procs),
            gpu_B=gpu,
            cgroup_memory_B=cgroup_mem,
            cpu_s=cpu_s,
        )

    def stop(self):
        pids = self.pids()
        try:
            os.kill(self.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and self.pids():
            time.sleep(0.02)
        left = sorted(self.pids())
        if left:
            for d in self.groups.values():
                try:
                    (d / "cgroup.kill").write_text("1")
                except OSError:
                    pass
        for p in left:
            try:
                os.kill(p, signal.SIGKILL)
            except ProcessLookupError:
                pass
        try:
            self.proc.wait(5)
        except subprocess.TimeoutExpired:
            pass
        return dict(pid=self.pid, stopped=len(pids), killed=left)


def _cgroup_of(pid):
    try:
        return Path(f"/proc/{pid}/cgroup").read_text().strip().splitlines()[0].split("::", 1)[-1]
    except (OSError, IndexError):
        return None


def _procs(d):
    try:
        return {int(p) for p in (d / "cgroup.procs").read_text().split()}
    except OSError:
        return set()


def _usage(pid):
    base = Path(f"/proc/{pid}")
    try:
        name = (base / "comm").read_text().strip()
        rollup = {}
        for line in (base / "smaps_rollup").read_text().splitlines()[1:]:
            k, v, *_ = line.split()
            rollup[k.rstrip(":")] = int(v) * 1024
        fields = (base / "stat").read_text().rsplit(")", 1)[1].split()
        ticks = os.sysconf("SC_CLK_TCK")
        cpu_s = (int(fields[11]) + int(fields[12])) / ticks
    except (OSError, ValueError, IndexError):
        return None
    drm = []
    try:
        for fd in os.listdir(base / "fd"):
            try:
                if not os.readlink(base / "fd" / fd).startswith("/dev/dri/"):
                    continue
                info = dict(l.split(":", 1) for l in (base / "fdinfo" / fd).read_text().splitlines() if ":" in l)
            except OSError:
                continue
            client = info.get("drm-client-id", "").strip()
            resident = 0
            for k, v in info.items():
                if k.startswith("drm-resident-"):
                    resident += _kib(v)
            if client:
                drm.append((client, resident))
    except OSError:
        pass
    return dict(pid=pid, name=name, pss_B=rollup.get("Pss", 0),
                uss_B=rollup.get("Private_Clean", 0) + rollup.get("Private_Dirty", 0),
                rss_B=rollup.get("Rss", 0), cpu_s=cpu_s, drm=drm)


def _kib(value):
    parts = value.split()
    n = int(parts[0])
    unit = parts[1] if len(parts) > 1 else ""
    return n * {"": 1, "KiB": 1024, "MiB": 2**20, "GiB": 2**30}.get(unit, 1)


def host(sway):
    def read(path):
        try:
            return Path(path).read_text().strip()
        except OSError:
            return None

    cpu = next((l.split(":", 1)[1].strip() for l in (read("/proc/cpuinfo") or "").splitlines()
                if l.startswith("model name")), None)
    mem = next((int(l.split()[1]) * 1024 for l in (read("/proc/meminfo") or "").splitlines()
                if l.startswith("MemTotal")), None)
    os_release = dict(l.split("=", 1) for l in (read("/etc/os-release") or "").splitlines() if "=" in l)
    profile = subprocess.run(["powerprofilesctl", "get"], capture_output=True, text=True).stdout.strip() or None
    sway_version = subprocess.run(["sway", "--version"], capture_output=True, text=True).stdout.strip()
    return dict(
        os=os_release.get("PRETTY_NAME", "").strip('"'),
        kernel=os.uname().release,
        cpu=cpu,
        memory_B=mem,
        logical_cpus=os.cpu_count(),
        load_avg=os.getloadavg(),
        power_profile=profile,
        compositor=sway_version,
        outputs=sway.outputs,
        memory_metric="pss",
    )
