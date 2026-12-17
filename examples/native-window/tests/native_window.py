"""Assert the platform-specific parts of the borrowed handle in a real callback."""
import subprocess
import sys

expected = {
    "dummy": "None window=false display=false xid=false",
    "cocoa": "Cocoa window=true display=false xid=false",
    "windows": "Win32 window=true display=false xid=false",
    "x11": "X11 window=false display=true xid=true",
    "wayland": "Wayland window=true display=true xid=false",
}
run = subprocess.run([sys.argv[1]], capture_output=True, text=True, timeout=15, check=True)
assert expected[sys.argv[2]] in run.stdout.splitlines(), (run.stdout, run.stderr)
print(run.stdout.strip())
