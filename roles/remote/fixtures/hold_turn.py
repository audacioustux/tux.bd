"""Keep a real client's send turn until timeout or process death."""

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import remote

with remote.turn():
    print("in", flush=True)
    time.sleep(float(sys.argv[1]))
