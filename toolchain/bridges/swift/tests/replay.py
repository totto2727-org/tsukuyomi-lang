"""Pipe FSL 5 enabled traces into the real Swift and JNI C adapters."""
import json
from pathlib import Path
import subprocess
import sys

model = Path(__file__).with_name("completion.fsl")
doc = json.loads(subprocess.check_output(["fslc", "conformance", model]))
key = lambda state: json.dumps(state, sort_keys=True)
ids = {key(row["state"]): row["id"] for row in doc["states"]}
paths = {"s0": ""}
actions = {"success": "s", "failure": "f", "cancel": "c", "consume": "w"}
cases = []
for edge in doc["vectors"]:
    result = edge["outcome"]
    if result["kind"] != "ok":
        continue
    state = result["state"]
    trace = paths[edge["state"]] + actions[edge["action"]["name"]]
    paths.setdefault(ids[key(state)], trace)
    cases.append(f"{trace} {state['winner']}\n")
assert len(paths) == len(ids) and cases
subprocess.run([sys.argv[1]], input="".join(cases), text=True, check=True)
print(f"{len(cases)} enabled transitions, {len(paths)} states per adapter")
