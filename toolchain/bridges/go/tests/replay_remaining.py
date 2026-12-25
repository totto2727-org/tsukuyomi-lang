"""Replay FSL 5 vectors omitted by the bounded plan. Run from toolchain/."""
import json
import os
import tempfile
from pathlib import Path
import subprocess

root = Path("compiler/foreign_go")
name = "foreign_go_cgo_ownership"
plan = json.loads((root / (name + ".testplan.json")).read_text())
doc = json.loads(subprocess.check_output([
    "fslc", "conformance", "--depth", str(plan["depth"]), root / (name + ".fsl")
]))
assert len(doc["vectors"]) == plan["selection_coverage"]["vectors_available"]
ids = {json.dumps(row["state"], sort_keys=True): row["id"] for row in doc["states"]}
paths = {"s0": []}


def encode(state):
    pairs = []
    for k, v in state.items():
        tag = "JInt" if isinstance(v, int) else "JString"
        pairs.append(f'("{k}", @json.{tag} {json.dumps(v)})')
    return "(@map.fromList [" + ", ".join(pairs) + "])"


cases = []
for i, edge in enumerate(doc["vectors"]):
    result = edge["outcome"]
    state = result["state"]
    action = edge["action"]["name"]
    setup = paths[edge["state"]]
    if result["kind"] == "ok" and json.dumps(state, sort_keys=True) in ids:
        paths.setdefault(ids[json.dumps(state, sort_keys=True)],
                         setup + [f'("{action}", @map.fromList [], {encode(state)})'])
    if f"v{i}" not in plan["selection_coverage"]["uncovered"]:
        continue
    label = f"ForeignGoCgoOwnership remaining v{i}"
    prefix = "fsl_" + name + "_"
    cases.append(f'test "{label}" =')
    cases.append(f'  {prefix}assertConfStatus "{label}" ({prefix}runPlanCase '
          f'({prefix}makeAdapter ()) "{label}" {encode(plan["initial"])} '
          f'(@array.fromList [{", ".join(setup)}]) "{action}" (@map.fromList []) '
          f'"{result["kind"]}" {encode(state)})\n')

assert len(cases) == 2 * len(plan["selection_coverage"]["uncovered"])
with tempfile.NamedTemporaryFile(mode="w", dir=root, prefix="remaining_", suffix="_test.tky") as test:
    test.write("\n".join(cases))
    test.flush()
    subprocess.run([os.getenv("TKY_BIN", "tky"), "test", str(root)], check=True)
