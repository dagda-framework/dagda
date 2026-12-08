import json
import os
from pathlib import Path
import subprocess
import sys
import time
root = Path(sys.argv[1])
odin = str((root/"review/.tools/odin-dev-2026-12/odin").resolve())
for i in range(7):
    variants = ["with-tests", "guarded"] if i % 2 == 0 else ["guarded", "with-tests"]
    for name in variants:
        for mode in ("check","build"):
            cmd = ["taskset","-c","0-3",odin,mode,"examples/paragraph-interleaving","-collection:dagda=.","-thread-count:4"]
            if mode == "build":
                cmd.append("-o:minimal")
                cmd.append("-out:" + str(root/("bench-"+name)))
            start = time.monotonic()
            subprocess.run(cmd,cwd=root/name,check=True,stdout=subprocess.DEVNULL)
            print(json.dumps(dict(pair=i, variant=name, operation=mode, wall_s=round(time.monotonic()-start,4))),flush=True)
