#!/usr/bin/env python3
"""Stand in for SSH: each port has a separate worker home."""

import os
import sys
import time
from pathlib import Path

root = Path(os.environ["RT"])
port = sys.argv[sys.argv.index("-p") + 1]
far = root / ("far" if port == "22" else f"far{port}")
command = sys.argv[-1]
with far.with_suffix(".tries").open("a") as log:
    print(command, file=log)

if (root / "down").exists() or far.with_suffix(".down").exists():
    print("ssh: connect to host x port 1: Connection refused", file=sys.stderr)
    sys.exit(255)
if far.with_suffix(".drop").exists() and "-M" not in sys.argv and command != "room":
    # Answer the capacity probe, then disappear before the transfer.
    far.with_suffix(".down").touch()
    print("Connection closed by remote host", file=sys.stderr)
    sys.exit(255)
control = next(a.partition("=")[2] for a in sys.argv if a.startswith("ControlPath="))
if "-M" in sys.argv:
    Path(control).touch()
    time.sleep(3600)

for key in list(os.environ):
    if key.startswith("GIT_"):
        del os.environ[key]
os.environ.update(HOME=str(far), SSH_ORIGINAL_COMMAND=command)
with (root / "calls").open("a") as log:
    print(os.getpid(), command, file=log)
os.execv(sys.executable, [sys.executable, os.environ["SERVE"]])
