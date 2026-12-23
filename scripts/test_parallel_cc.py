"""Run with python3 scripts/test_parallel_cc.py path/to/tky [--bench]."""

from concurrent.futures import ThreadPoolExecutor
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


def run(root, tky, bench):
    clang = shutil.which("clang")
    assert clang
    cache = root / """-cache ' " 雪
line"""
    log = root / "log"
    mock = root / "cc"
    mock.write_text(f"#!{sys.executable}\n" + r'''
import os, sys
from pathlib import Path
args = sys.argv[1:]
if Path(sys.argv[0]).name == "zig" and "-c" in args:
    assert args[:4] == ["cc", "-target", "mock-target", "-leading-雪"], args
    args = args[4:]
if "-c" in args:
    source = Path(args[args.index("-c") + 1])
    obj = Path(args[args.index("-o") + 1])
    cache = Path(os.environ["TKY_CACHE_DIR"])
    assert source.is_file() and cache in source.parents and cache in obj.parents
    assert not any("mold" in arg for arg in args)
    name = source.name.split(".c")[0]
    with open(os.environ["LOG"], "a") as f:
        f.write(name + "\n")
    if os.environ["FAIL"]:
        obj.write_bytes(b"partial")
        sys.stdout.write("o" * 262144)
        sys.stderr.write("e" * 262144 + "failed-" + name + "\n")
        sys.exit(23)
os.execv(os.environ["REAL_CC"], [os.environ["REAL_CC"], *args])
''')
    mock.chmod(0o755)
    cc = clang if bench else str(mock)
    forbidden = [] if bench else ["sh", "xargs"]
    for tool in forbidden:
        trap = root / tool
        trap.write_text(f"#!{sys.executable}\nfrom pathlib import Path\n"
                        "Path(__file__).with_suffix('.called').touch()\nraise SystemExit(99)\n")
        trap.chmod(0o755)

    def build(project, jobs, fail=False):
        env = dict(os.environ, TKY_CACHE_DIR=str(cache), LOG=str(log),
                   PATH=str(root) + os.pathsep + os.environ["PATH"],
                   REAL_CC=clang, FAIL="yes" if fail else "")
        start = time.monotonic()
        p = subprocess.run([tky, "build", "--jobs", str(jobs), "--backend", "c",
                            "--cc", cc, str(project)], env=env, capture_output=True,
                           text=True, timeout=90)
        elapsed = time.monotonic() - start
        if fail:
            assert p.returncode and "23" in p.stderr, p.stderr[-1000:]
            return p.stderr
        assert p.returncode == 0, p.stderr[-2000:] + p.stdout[-1000:]
        return elapsed

    project = root / "project"
    fixture(project, 0)
    build(project, 1)
    if bench:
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
        return

    expected = log.read_text().splitlines()
    assert len(expected) >= 8 and len(set(expected)) == len(expected), expected
    shutil.rmtree(cache)
    log.unlink()
    errors = build(project, 4, True)
    assert sorted(log.read_text().splitlines()) == sorted(expected)
    positions = [errors.index("failed-" + name) for name in expected]
    assert positions == sorted(positions), positions
    assert not list(cache.glob("**/objs/*"))
    other = root / "other"
    fixture(other, 0)
    with ThreadPoolExecutor(2) as pool:
        list(pool.map(lambda p: build(p, 4), [project, other]))
    for p in [project, other]:
        assert subprocess.check_output([p / "_build/units"], timeout=10) == b"36\n"
    zig = root / "zig"
    shutil.copy(mock, zig)
    cc = str(zig) + " cc -target mock-target -leading-雪"
    fixture(project, 1)
    log.unlink()
    errors = build(project, 4, True)
    assert len(log.read_text().splitlines()) >= 8
    assert not list(root.glob("*.called"))
    assert errors.count("exit 23") >= 8, errors[-1000:]
    assert not list(root.rglob("c_units.nul*"))
    driver = (Path(__file__).resolve().parents[1] / "compiler/cli_driver/build_exec.tky").read_text()
    for token in ("xargs", '"/bin/sh"', "c_units.nul", "writeNulTriples"):
        assert token not in driver, token


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        run(Path(tmp), sys.argv[1], "--bench" in sys.argv)
