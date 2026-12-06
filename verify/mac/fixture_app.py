"""Wrap a scratch fixture executable in a minimal .app and launch it through
LaunchServices (`open`), so it is a regular, normally activating app with its
own CFBundleIdentifier. Verification-only."""
import plistlib
import shutil
import subprocess
import time
from pathlib import Path


def make_app(binary, name, bundle_id, out_dir):
    app = Path(out_dir) / f"{name}.app"
    shutil.rmtree(app, ignore_errors=True)
    macos = app / "Contents" / "MacOS"
    macos.mkdir(parents=True)
    exe = macos / name
    shutil.copy2(binary, exe)
    plistlib.dump({
        "CFBundleExecutable": name,
        "CFBundleIdentifier": bundle_id,
        "CFBundleName": name,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.0.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "13.0",
        "NSHighResolutionCapable": True,
        "NSPrincipalClass": "NSApplication",
    }, open(app / "Contents" / "Info.plist", "wb"))
    sign = subprocess.run(["codesign", "--force", "--sign", "-", str(app)], capture_output=True, text=True, timeout=60)
    return app, exe, (sign.returncode, sign.stderr.strip())


def launch(app, exe, env, stdout_path, timeout=20):
    """`open -n` with env and stdout redirected; returns (pid, open_cmd)."""
    cmd = ["open", "-n", "-F", "--stdout", str(stdout_path), "--stderr", str(stdout_path)]
    for k, v in env.items():
        cmd += ["--env", f"{k}={v}"]
    cmd.append(str(app))
    subprocess.run(cmd, check=True, timeout=timeout)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        r = subprocess.run(["pgrep", "-n", "-f", str(exe)], capture_output=True, text=True)
        if r.stdout.strip():
            return int(r.stdout.strip()), cmd
        time.sleep(0.2)
    raise RuntimeError(f"{app} did not start: {cmd}")


class Proc:
    """Minimal Popen-like handle for a LaunchServices-launched pid."""

    def __init__(self, pid):
        self.pid = pid
        self.returncode = None

    def poll(self):
        if self.returncode is None and subprocess.run(["kill", "-0", str(self.pid)], capture_output=True).returncode != 0:
            self.returncode = -1
        return self.returncode

    def terminate(self):
        subprocess.run(["kill", "-TERM", str(self.pid)], capture_output=True)

    def kill(self):
        subprocess.run(["kill", "-KILL", str(self.pid)], capture_output=True)

    def wait(self, timeout):
        deadline = time.monotonic() + timeout
        while self.poll() is None:
            if time.monotonic() > deadline:
                raise subprocess.TimeoutExpired("fixture", timeout)
            time.sleep(0.1)
        return self.returncode
