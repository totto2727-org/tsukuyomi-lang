#!/usr/bin/env bash
# Run the selected gates in one checkout and share a single cached CLI build.
set -euo pipefail
# Resolve caller-supplied paths before test.tkyx returns from toolchain/ to the root.
for name in TKY_TEST_BATCH_LOG_DIR TKY_VERIFY_RUN_DIR \
            TKY_PACKAGE_LANES TKY_PACKAGE_COMPILER TKY_PACKAGE_FIXED_PLAN TKY_PACKAGE_TIMINGS \
            TKY_CACHE_DIR TKYX_CACHE_DIR TKY_BOOTSTRAP_CLI TKY_COMMAND_SEED TKY_BIN \
            TKY_NATIVE_LIB_DIR TKY_RT_INCLUDE_DIR TKY_RT_LIB_PATH TKY_IBEX_BRIDGE_DIR TKY_IBEX_SOURCE; do
  case ${!name:-} in ""|/*) ;; *) export "$name=$PWD/${!name}" ;; esac
done
if [[ -f tky.mod && -f ../flake.nix ]]; then cd ..; fi
[[ -f toolchain/tky.mod && -f flake.nix ]] || { echo "Run at the repository root" >&2; exit 1; }
# Keep verification evidence outside the source and cache trees. A caller
# supplying its own log root retains control of its lifetime and location.
if [[ ${1:-} == verify ]]; then
  shift
  if [[ -z ${TKY_TEST_BATCH_LOG_DIR+x} ]]; then
    mkdir -p toolchain/_build/verify
    TKY_TEST_BATCH_LOG_DIR=$(mktemp -d "$PWD/toolchain/_build/verify/run.XXXXXXXX")
    export TKY_TEST_BATCH_LOG_DIR TKY_VERIFY_RUN_DIR="$TKY_TEST_BATCH_LOG_DIR"
    echo "Verification evidence: $TKY_TEST_BATCH_LOG_DIR" >&2
    {
      printf 'command'
      printf ' %q' "$@"
      printf '\nrevision %s\njobs %s\n' "${TKY_VERIFY_REVISION:-$(git rev-parse HEAD 2>/dev/null || echo unknown)}" "${TKY_JOBS:-auto}"
    } > "$TKY_TEST_BATCH_LOG_DIR/run.txt"
  fi
fi
(( $# )) || { echo "Usage: bash scripts/dev.sh TASK ..." >&2; exit 2; }

extra=()
shell=tools
case "$1" in
  packages)
    (( $# > 1 )) || { echo "Usage: bash scripts/dev.sh packages DIR ..." >&2; exit 2; }
    for dir in "${@:2}"; do
      [[ $dir =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]*(/[a-zA-Z0-9_][a-zA-Z0-9_-]*)*$ && -f $dir/tky.pkg ]] ||
        { echo "Expected a repository package directory: $dir" >&2; exit 2; }
    done
    extra=("${@:2}"); set -- packages ;;
  docs-deploy|test-e2e-qa|test-e2e-vm) extra=("${@:2}"); set -- "$1" ;;
esac
for task in "$@"; do
  case "$task" in
    check-js|check-ael|setup-js|fix) ;;
    test-e2e|workspace-test|test|test-tky|ci|ci-tky|demo-kotlin|demo-swift) shell=ci ;;
    test-e2e-vm|docs-deploy)
      (( $# == 1 )) || { echo "Run $task separately" >&2; exit 2; }
      if [[ $task == docs-deploy ]]; then shell=deploy; else shell=vm; fi ;;
    *) if [[ $shell == tools ]]; then shell=default; fi ;;
  esac
done
case "${TKY_DEV_ENV:-}:$shell" in
  "$shell:$shell"|default:tools|ci:default|ci:tools) ;;
  *) exec nix develop --no-update-lock-file ".#$shell" --command bash scripts/dev.sh "$@" ${extra[@]+"${extra[@]}"} ;;
esac

export TKY_REPO_ROOT="$PWD/toolchain" TKY_STD_DIR="$PWD/toolchain/std" PATH="$PWD/toolchain/_build/bin:$PATH"
in_toolchain() (cd ./toolchain && "$@")
export TKY_CACHE_DIR="${TKY_CACHE_DIR:-$PWD/toolchain/_build/cache}"
export TKYX_CACHE_DIR="${TKYX_CACHE_DIR:-$PWD/toolchain/_build/tkyx-cache}"
export TKY_FIBER_STACK_KB="${TKY_FIBER_STACK_KB:-65536}"
run_tky_tests() (
  cd toolchain
  log=$(mktemp "$PWD/_build/test-stderr.XXXXXXXX")
  trap 'rm -f "$log"' EXIT
  target=$1
  shift
  { tky test "$@" --timings --no-sync "$target" 2>&1 1>&3 | tee "$log" >&2; } 3>&1
  if grep -Fq 'PERCEUS RC LEAK' "$log"; then exit 1; fi
)
record_test_cli() {
  [[ -n ${TKY_VERIFY_RUN_DIR:-} && $TKY_VERIFY_RUN_DIR == "${TKY_TEST_BATCH_LOG_DIR:-}" ]] || return 0
  {
    printf 'compiler '
    if command -v sha256sum >/dev/null; then sha256sum "$TKY_BIN"
    elif command -v shasum >/dev/null; then shasum -a 256 "$TKY_BIN"
    else echo "$TKY_BIN"; fi
  } >> "$TKY_VERIFY_RUN_DIR/run.txt"
}
completed=" "
# Linux formal runs provision private source trees, bridges and dependencies.
# Reuse one compiler, never writable build products, across these trees.
isolated_packages() {
  python3 - "$TKY_PACKAGE_LANES" "$@" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import threading
import time

root = Path(sys.argv[1]).resolve(strict=True)
targets = list(dict.fromkeys(sys.argv[2:]))
lanes = sorted(p for p in root.iterdir() if p.name.isdecimal())
if not lanes or root == Path.cwd():
    sys.exit("Expected numbered private package lanes")
sources = [(lane / "src").resolve(strict=True) for lane in lanes]
if len(set(sources)) != len(lanes) or Path.cwd() in sources:
    sys.exit("Package lanes must have independent sources")
for lane, src in zip(lanes, sources):
    toolchain = src / "toolchain"
    if (src != lane / "src" or toolchain.is_symlink() or not (toolchain / "tky.mod").is_file()
            or (toolchain / "_build").is_symlink() or (toolchain / "_build/bin").is_symlink()
            or any(not (src / t / "tky.pkg").is_file() for t in targets)):
        sys.exit(f"Invalid package checkout: {lane}")

# Historical run_gate TSV rows give the combined check + test cost.
cost = {}
if os.getenv("TKY_PACKAGE_TIMINGS"):
    for row in Path(os.environ["TKY_PACKAGE_TIMINGS"]).read_text().splitlines():
        name, _, _, seconds, *_ = row.split("\t")
        kind, _, label = name.partition("-")
        # Late failures occupy the lane too. Always rerun both gates.
        if kind in ("check", "test"):
            cost[label] = cost.get(label, 0) + int(seconds)
pending = iter(sorted(targets, key=lambda t: -cost.get(t.replace("/", "-"), 0)))
# Optional rows are "lane<TAB>target" in the original assignment order.
# Replay the same measured costs without launching a second suite.
fixed = {}
if os.getenv("TKY_PACKAGE_FIXED_PLAN"):
    for row in Path(os.environ["TKY_PACKAGE_FIXED_PLAN"]).read_text().splitlines():
        lane, target = row.split("\t")
        if target in fixed or lane not in {p.name for p in lanes}:
            sys.exit("Invalid fixed package assignment")
        fixed[target] = lane
    if set(fixed) != set(targets):
        sys.exit("Fixed package assignment must cover exactly the requested targets")
logs = root / "results"
logs.mkdir(mode=0o700)
lock = threading.Lock()
failure = 0
started = {}
intervals = {}

def prepare(lane):
    src = lane / "src/toolchain"
    private = lane / "run"
    private.mkdir(mode=0o700)
    tmp = private / "tmp"
    tmp.mkdir()
    binary = src / "_build/bin/tky"
    binary.parent.mkdir(parents=True, exist_ok=True)
    with binary.open("xb") as out, open(os.environ["TKY_BIN"], "rb") as inp:
        shutil.copyfileobj(inp, out)
    binary.chmod(0o755)
    env = dict(os.environ, TKY_REPO_ROOT=str(src), TKY_STD_DIR=str(src / "std"),
               TKY_BIN=str(binary), PATH=str(binary.parent) + ":" + os.environ["PATH"],
               TKY_CACHE_DIR=str(private / "cache"), TKYX_CACHE_DIR=str(private / "tkyx"),
               XDG_CACHE_HOME=str(private / "xdg"), TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
    return src, binary, env, private

def worker(index, prepared):
    global failure
    try:
        run_lane(index, prepared)
    except Exception:
        with lock:
            failure = failure or 1
        raise

def run_lane(index, prepared):
    global failure
    src, binary, env, private = prepared
    if hasattr(os, "sched_setaffinity"):
        os.sched_setaffinity(0, cpus[index * jobs:(index + 1) * jobs])
    while True:
        with lock:
            if failure:
                return
            target = next(pending, None)
            if target is None:
                return
            log = logs / str(targets.index(target))
            started[target] = log
            claimed = time.monotonic_ns()
        package = os.path.relpath(src.parent / target, src)
        if "TKY_TEST_BATCH_LOG_DIR" not in os.environ or os.getenv("TKY_VERIFY_RUN_DIR"):
            evidence = Path(os.getenv("TKY_VERIFY_RUN_DIR", private)) / ("target-" + log.name)
            evidence.mkdir(mode=0o700)
            env["TKY_TEST_BATCH_LOG_DIR"] = str(evidence)
        with log.open("w+b") as out:
            for args in (["check", "--timings"], ["test", "--no-sync", "--timings"]):
                begin = int(time.time())
                offset = out.tell()
                rc = subprocess.run([binary, *args, package], cwd=src, env=env,
                                    stdout=out, stderr=subprocess.STDOUT).returncode
                if rc:
                    with lock:
                        failure = failure or (128 - rc if rc < 0 else rc)
                end = int(time.time())
                out.seek(offset)
                count = 0
                for line in out:
                    count += line.startswith(b"PASS ")
                    if b"PERCEUS RC LEAK" in line:
                        rc = 88
                with (private / "summary.tsv").open("a") as summary:
                    print(args[0] + "-" + target.replace("/", "-"), rc, count,
                          end - begin, begin, end, sep="\t", file=summary)
                if rc or args[0] == "test":
                    with lock:
                        intervals[target] = dict(lane=lanes[index].name, start_ns=claimed - epoch,
                                                 end_ns=time.monotonic_ns() - epoch, rc=rc)
                if rc:
                    with lock:
                        failure = failure or rc
                    return

jobs = int(os.environ.get("TKY_JOBS", "1"))
if hasattr(os, "sched_setaffinity"):
    cpus = sorted(os.sched_getaffinity(0))
    if jobs < 1 or jobs * len(lanes) > len(cpus):
        sys.exit("Insufficient CPUs for package lanes")
os.environ.update(TKY_JOBS=str(jobs), RAYON_NUM_THREADS=str(jobs))
prepared = [prepare(lane) for lane in lanes]
epoch = time.monotonic_ns()
with ThreadPoolExecutor(max_workers=len(lanes)) as pool:
    futures = [pool.submit(worker, i, item) for i, item in enumerate(prepared)]
    for future in futures:
        future.result()
report = dict(jobs_per_lane=jobs, lanes=[p.name for p in lanes], targets=intervals,
              wall_ns=time.monotonic_ns() - epoch, exit_code=failure)
if fixed and not failure and len(intervals) == len(targets):
    ends = {p.name: 0 for p in lanes}
    for target, lane in fixed.items():
        item = intervals[target]
        ends[lane] += item["end_ns"] - item["start_ns"]
    report["estimated_fixed_lane_ns"] = ends
(logs / "timing.json").write_text(json.dumps(report, indent=2) + "\n")
for target in targets:
    if target in started:
        print("==>", target, flush=True)
        with started[target].open("rb") as output:
            shutil.copyfileobj(output, sys.stdout.buffer)
sys.exit(failure)
PY
}

run_task() {
  local task=$1 script target lang package
  if [[ $completed == *" $task "* ]]; then return; fi
  echo "==> $task"
  case "$task" in
    packages)
      (( ${#extra[@]} )) || { echo "Run packages separately" >&2; exit 2; }
      # A formal caller can supply its already verified, same-input CLI.
      if [[ -n ${TKY_PACKAGE_LANES:-} && -n ${TKY_PACKAGE_COMPILER:-} ]]; then
        test -x "$TKY_PACKAGE_COMPILER"
        export TKY_BIN="$TKY_PACKAGE_COMPILER"
      else
        in_toolchain bash ../scripts/dev-cli.sh compiler-only
        export TKY_BIN="$TKY_REPO_ROOT/_build/bin/tky"
      fi
      record_test_cli
      if [[ -n ${TKY_PACKAGE_LANES:-} ]]; then
        isolated_packages "${extra[@]}"
        return
      fi
      for target in "${extra[@]}"; do
        if [[ $completed == *" pkg:$target "* ]]; then continue; fi
        echo "==> $target"
        # Inputs are checkout-relative, including projects outside toolchain/.
        case "$target" in
          toolchain/*) package=${target#toolchain/} ;;
          *) package=../$target ;;
        esac
        in_toolchain "$TKY_BIN" check "$package"
        in_toolchain "$TKY_BIN" test --timings --no-sync "$package"
        completed+="pkg:$target "
      done ;;
    dev)
      in_toolchain bash ../scripts/dev-cli.sh
      export TKY_BIN="$PWD/toolchain/_build/bin/tky"
      record_test_cli ;;
    setup-js)
      mkdir -p node_modules/@noble
      if [[ ! -e node_modules/@noble/hashes && ! -L node_modules/@noble/hashes ]]; then
        ln -s "$(dirname "$(dirname "$(dirname "${TKY_EFFECT_ENTRY:?}")")")/@noble/hashes" node_modules/@noble/hashes
      fi
      if [[ ! -e node_modules/effect && ! -L node_modules/effect ]]; then
        ln -s "$(dirname "$(dirname "${TKY_EFFECT_ENTRY:?}")")" node_modules/effect
      fi
      node --input-type=module -e '
        import { readFileSync } from "node:fs"
        import { expand } from "@noble/hashes/hkdf.js"
        if (typeof expand !== "function") throw Error("Expected @noble/hashes HKDF expand")
        import { Effect } from "effect"
        const pkg = JSON.parse(readFileSync("node_modules/effect/package.json", "utf8"))
        if (pkg.version !== "4.1.5" || !Effect) throw Error("Expected effect 4.1.5 in node_modules")
      ' ;;
    check-js) run_task setup-js; bash nix/check-js.sh ;;
    fix) run_task setup-js; bash nix/check-js.sh --fix ;;
    check-ael) AEL_NO_DAEMON=1 ael check ;;
    test-compat)
      run_task dev
      run_tky_tests ../docs/compatibility/slug ;;
    check-compat)
      run_task dev
      tkyx docs/compatibility/gen_compatibility_docs.tkyx --check ;;
    check-tky)
      run_task dev
      in_toolchain tky check .
      in_toolchain tkyx scripts/test.tkyx --help ;;
    check-prove)
      run_task dev
      fsl-testgen plugin-check fsl-testgen-target-tky
      for target in . std/ui ../examples/advanced_demo; do in_toolchain tky prove --no-sync "$target"; done ;;
    ibex-source)
      mkdir -p toolchain/_build
      if [[ ! -e toolchain/_build/ibex && ! -L toolchain/_build/ibex ]]; then
        ln -s "${TKY_IBEX_SOURCE:?}" toolchain/_build/ibex
      fi ;;
    workspace-test)
      run_task dev
      run_task setup-js
      run_task ibex-source
      local ci_done=0
      if [[ $completed == *" ci "* ]]; then ci_done=1; fi
      TKY_CI_DONE=$ci_done TKY_WORKSPACE_TEST=1 in_toolchain tkyx scripts/test.tkyx ;;
    check-rust)
      run_task ibex-source
      in_toolchain cargo fmt --all -- --check
      in_toolchain cargo clippy --locked --workspace --all-targets -- -D warnings -D unused -D dead_code
      in_toolchain cargo clippy --locked --manifest-path crates/tky-ibex-bridge/Cargo.toml --all-targets -- -D warnings -D unused -D dead_code ;;
    test-rust)
      run_task check-rust
      in_toolchain cargo test --locked --workspace
      for target in sqlite clipboard tls ui-layout wasmtime ibex; do
        in_toolchain cargo test --locked --manifest-path "crates/tky-$target-bridge/Cargo.toml" --lib
      done
      in_toolchain cargo test --locked --manifest-path crates/tky-unkernel-bridge/Cargo.toml --lib ;;
    demo-advanced|demo-ibex|demo-kotlin|demo-go|demo-swift)
      run_task dev
      in_toolchain bash ../nix/demo.sh "${task#demo-}" ;;
    test-tky)
      run_task check-tky
      run_task setup-js
      run_tky_tests . ;;
    test-e2e)
      run_task dev
      run_task setup-js
      run_task ibex-source
      for script in scripts/{e2e_host_qa,e2e_vm_qa}.tkyx; do in_toolchain tkyx "$script" --help; done
      run_task check-compat
      run_tky_tests . --e2e
      for target in ../projects/cli/{tdu,tfd} ../examples/{platform_stdlib_demo,sandbox_demo,domain_sql_ai_demo,domain_sql_ai_demo/wasm}; do
        run_tky_tests "$target" --e2e
      done
      for target in tls clipboard crypto; do
        in_toolchain cargo test --locked --manifest-path "crates/tky-$target-bridge/Cargo.toml" --lib --features e2e
      done
      in_toolchain node ../projects/vscode/test/verify_vscode_ext.mjs
      for lang in advanced ibex go kotlin; do run_task "demo-$lang"; done
      if [[ $(uname -s) == Darwin ]]; then
        run_task demo-swift
        in_toolchain bash tests/foreign_swift_kotlin_rt_check/run_swift_e2e.sh
      fi
      in_toolchain bash tests/foreign_swift_kotlin_rt_check/run_kotlin_e2e.sh
      in_toolchain tkyx tests/foreign_go_demo/verify_foreign_go.tkyx ;;
    check) for target in check-js check-rust check-tky check-prove check-ael test-compat; do run_task "$target"; done ;;
    test) run_task test-rust; run_task test-tky ;;
    ci-tky) for target in check-js check-ael test-compat check-prove test-tky; do run_task "$target"; done ;;
    ci) run_task check; run_task test ;;
    docs-api)
      run_task dev
      local prefix=${TKY_DOC_PREFIX:-/api}
      in_toolchain tky doc --html --url-format "${TKY_DOC_URL_FORMAT:-clean}" --include-std \
        --package std/ --mount-prefix "$prefix" --out "../docs/site/_site$prefix" . ;;
    docs-build)
      run_task dev
      run_task setup-js
      rm -rf docs/site/_site
      tky build --target web --emit-js docs/site/search
      TKY_DOC_WORKSPACE=. in_toolchain tky run --backend c cmd/docs_site -- ../docs/site
      node docs/site/search/verify.mjs
      node docs/site/verify_docs_site.mjs ;;
    docs-deploy)
      run_task docs-build
      wrangler deploy --config docs/site/wrangler.jsonc ${extra[@]+"${extra[@]}"} ;;
    test-e2e-snapshot)
      in_toolchain cargo test --locked --manifest-path crates/tky-unkernel-bridge/Cargo.toml --lib --features e2e live_vm_snapshot_save_load_exec_file_and_isolation ;;
    test-e2e-qa|test-e2e-vm)
      run_task dev
      if [[ $task == test-e2e-qa ]]; then
        run_task setup-js
        in_toolchain tkyx scripts/e2e_host_qa.tkyx ${extra[@]+"${extra[@]}"}
      else
        in_toolchain tkyx scripts/e2e_vm_qa.tkyx ${extra[@]+"${extra[@]}"}
      fi ;;
    *) echo "Unknown workspace task: $task" >&2; exit 2 ;;
  esac
  completed+="$task "
}
for task in "$@"; do run_task "$task"; done
