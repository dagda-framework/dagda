"""The same borrowed 2x surface reflects two steps of the caller's loop."""
import subprocess
import sys

output = subprocess.check_output([sys.argv[1]], timeout=10, text=True)
assert output.splitlines() == ["step 0: 220 110 40 255", "step 1: 42 177 80 255"], output
print(output.strip())
