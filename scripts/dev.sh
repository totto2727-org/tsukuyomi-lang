#!/usr/bin/env bash
# Run the selected gates in one checkout and share a single cached CLI build.
set -euo pipefail
# Resolve caller-supplied paths before test.tkyx returns from toolchain/ to the root.
for name in TKY_CACHE_DIR TKYX_CACHE_DIR TKY_BOOTSTRAP_CLI TKY_COMMAND_SEED TKY_BIN \
            TKY_NATIVE_LIB_DIR TKY_RT_INCLUDE_DIR TKY_RT_LIB_PATH TKY_IBEX_BRIDGE_DIR TKY_IBEX_SOURCE; do
  case ${!name:-} in ""|/*) ;; *) export "$name=$PWD/${!name}" ;; esac
done
if [[ -f tky.mod && -f ../flake.nix ]]; then cd ..; fi
[[ -f toolchain/tky.mod && -f flake.nix ]] || { echo "Run at the repository root" >&2; exit 1; }
if [[ ${1:-} == verify ]]; then shift; fi
(( $# )) || { echo "Usage: bash scripts/dev.sh TASK ..." >&2; exit 2; }

extra=()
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
shell=tools
for task in "$@"; do
  case "$task" in
    check-js|check-ael|setup-js|fix) ;;
    workspace-test|test|test-tky|ci|ci-tky|demo-kotlin|demo-swift) shell=ci ;;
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
completed=" "
run_task() {
  local task=$1 script target lang package
  if [[ $completed == *" $task "* ]]; then return; fi
  echo "==> $task"
  case "$task" in
    packages)
      (( ${#extra[@]} )) || { echo "Run packages separately" >&2; exit 2; }
      in_toolchain bash ../scripts/dev-cli.sh compiler-only
      export TKY_BIN="$TKY_REPO_ROOT/_build/bin/tky"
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
      export TKY_BIN="$PWD/toolchain/_build/bin/tky" ;;
    setup-js)
      mkdir -p node_modules
      if [[ ! -e node_modules/effect && ! -L node_modules/effect ]]; then
        ln -s "$(dirname "$(dirname "${TKY_EFFECT_ENTRY:?}")")" node_modules/effect
      fi
      node --input-type=module -e '
        import { readFileSync } from "node:fs"
        import { Effect } from "effect"
        const pkg = JSON.parse(readFileSync("node_modules/effect/package.json", "utf8"))
        if (pkg.version !== "4.1.5" || !Effect) throw Error("Expected effect 4.1.5 in node_modules")
      ' ;;
    check-js) run_task setup-js; bash nix/check-js.sh ;;
    fix) run_task setup-js; bash nix/check-js.sh --fix ;;
    check-ael) AEL_NO_DAEMON=1 ael check ;;
    check-compat)
      run_task dev
      tkyx docs/compatibility/gen_compatibility_docs.tkyx --check
      node docs/site/compatibility_slug.test.mjs ;;
    check-tky)
      run_task dev
      in_toolchain tky check .
      for script in scripts/{test,e2e_host_qa,e2e_vm_qa}.tkyx; do in_toolchain tkyx "$script" --help; done ;;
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
      in_toolchain cargo test --locked --manifest-path crates/tky-unkernel-bridge/Cargo.toml --lib -- --skip live_vm_snapshot_save_load_exec_file_and_isolation ;;
    demo-advanced|demo-ibex|demo-kotlin|demo-go|demo-swift)
      run_task dev
      in_toolchain bash ../nix/demo.sh "${task#demo-}" ;;
    test-tky)
      run_task check-tky
      run_task setup-js
      # Preserve the workspace verifier's stderr leak check when CI runs the suite.
      (
        cd toolchain
        log=$(mktemp "$PWD/_build/test-stderr.XXXXXXXX")
        trap 'rm -f "$log"' EXIT
        { tky test --timings --no-sync . 2>&1 1>&3 | tee "$log" >&2; } 3>&1
        if grep -Fq 'PERCEUS RC LEAK' "$log"; then exit 1; fi
      )
      in_toolchain node ../projects/vscode/test/verify_vscode_ext.mjs
      for lang in advanced ibex go kotlin; do run_task "demo-$lang"; done
      if [[ $(uname -s) == Darwin ]]; then
        run_task demo-swift
        in_toolchain bash tests/foreign_swift_kotlin_rt_check/run_swift_e2e.sh
      fi
      in_toolchain bash tests/foreign_swift_kotlin_rt_check/run_kotlin_e2e.sh
      in_toolchain tkyx tests/foreign_go_demo/verify_foreign_go.tkyx ;;
    check) for target in check-js check-rust check-tky check-prove check-ael check-compat; do run_task "$target"; done ;;
    test) run_task test-rust; run_task test-tky ;;
    ci-tky) for target in check-js check-ael check-compat check-prove test-tky; do run_task "$target"; done ;;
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
