"""Run with python3 scripts/bench_parallel_cc.py path/to/tky."""

import os
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
import tempfile
import time


def fixture(project, revision):
    project.mkdir(exist_ok=True)
    (project / "tky.mod").write_text('module "units"\nversion "0.1.0"\n')
    imports, calls = [], []
    for i in range(8):
        name = f"leaf{i}"
        leaf = project / name
        leaf.mkdir(exist_ok=True)
        (leaf / "tky.pkg").write_text("is_main false\n")
        (leaf / "lib.tky").write_text(
            f"pub fn add : Int -> Int\npub fn add x = x + {i + revision}\n"
        )
        imports.append(f'  "units/{name}" as @{name}\n')
        calls.append(f"(@{name}.add 1)")
    (project / "tky.pkg").write_text("is_main true\nimport {\n" + "".join(imports) + "}\n")
    (project / "main.tky").write_text(
        "pub fn main () = @io.println (@int.toString (" + " + ".join(calls) + "))\n"
    )


def run(root, tky):
    clang = shutil.which("clang")
    assert clang
    cache = root / """-cache ' " 雪
line"""

    def build(project, jobs):
        env = dict(os.environ, TKY_CACHE_DIR=str(cache),
                   NIX_CC_USE_RESPONSE_FILE="0", NIX_LD_USE_RESPONSE_FILE="0")
        start = time.monotonic()
        p = subprocess.run([tky, "build", "--jobs", str(jobs), "--backend", "c",
                            "--cc", clang, str(project)], env=env, capture_output=True,
                           text=True, timeout=90)
        elapsed = time.monotonic() - start
        assert p.returncode == 0, p.stderr[-2000:] + p.stdout[-1000:]
        return elapsed

    project = root / "project"
    fixture(project, 0)
    build(project, 1)
    samples = {j: [] for j in [1, 2, 4, 0]}
    for i in range(20):
        jobs = list(samples)[i % 4]
        fixture(project, i + 1)
        before = set(cache.rglob("*.o"))
        elapsed = build(project, jobs)
        count = len(set(cache.rglob("*.o")) - before)
        assert count >= 8, count
        samples[jobs].append(elapsed)
    for jobs, values in samples.items():
        print(jobs or "auto", statistics.median(values), values)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        run(Path(tmp), sys.argv[1])
