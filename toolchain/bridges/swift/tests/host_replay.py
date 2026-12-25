"""Replay every enabled host edge from a fresh mount history on both hosts."""
import json
from pathlib import Path
import subprocess
import sys

model = Path(__file__).resolve().parents[2] / "host_lifecycle.fsl"
doc = json.loads(subprocess.check_output(["fslc", "conformance", model]))
ids = {json.dumps(row["state"], sort_keys=True): row["id"] for row in doc["states"]}
paths = {"s0": ""}
traces = []
for edge in doc["vectors"]:
    outcome = edge["outcome"]
    if outcome["kind"] != "ok":
        continue
    trace = paths[edge["state"]] + edge["action"]["name"][0]
    state = outcome["state"]
    paths.setdefault(ids[json.dumps(state, sort_keys=True)], trace)
    traces.append(f"{trace} {int(state['mounted'])} {state['clicks']}\n")
assert len(paths) == len(ids) and traces and sys.argv[1:]
subprocess.run(sys.argv[1:], input="".join(traces), text=True, check=True)
print(f"HostLifecycle: {len(traces)} enabled transitions, {len(paths)} states")
