#!/usr/bin/env bash
# Run the selected gates in one checkout and share a single cached CLI build.
set -euo pipefail
[[ -f tky.mod && -f flake.nix ]] || { echo "Run at the repository root" >&2; exit 1; }
if [[ ${1:-} == verify ]]; then shift; fi
(( $# )) || { echo "Usage: bash scripts/dev.sh TASK ..." >&2; exit 2; }

extra=()
shell=tools
case "$1" in
  packages)
    (( $# > 1 )) || { echo "Usage: bash scripts/dev.sh packages DIR ..." >&2; exit 2; }
    for dir in "${@:2}"; do
      [[ $dir =~ ^[a-zA-Z0-9_][a-zA-Z0-9_-]*(/[a-zA-Z0-9_][a-zA-Z0-9_-]*)*$ && -f $dir/tky.pkg ]] ||
        { echo "Expected a repository package directory: $dir" >&2; exit 2; }
      # These package graphs include the live Swift emitter test.
      case "$OSTYPE:$dir" in
        linux*:compiler/foreign_emit|linux*:compiler/cli_driver|linux*:cmd/tky|linux*:cmd/tky_wasm) shell=ci ;;
      esac
    done
    extra=("${@:2}"); set -- packages ;;
  docs-deploy|test-e2e-qa|test-e2e-vm) extra=("${@:2}"); set -- "$1" ;;
esac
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

export TKY_REPO_ROOT="$PWD" TKY_STD_DIR="$PWD/std" PATH="$PWD/_build/bin:$PATH"
export TKY_CACHE_DIR="${TKY_CACHE_DIR:-$PWD/_build/cache}"
export TKYX_CACHE_DIR="${TKYX_CACHE_DIR:-$PWD/_build/tkyx-cache}"
export TKY_FIBER_STACK_KB="${TKY_FIBER_STACK_KB:-65536}"
completed=" "
run_task() {
  local task=$1 script target lang
  if [[ $completed == *" $task "* ]]; then return; fi
  echo "==> $task"
  case "$task" in
    packages)
      (( ${#extra[@]} )) || { echo "Run packages separately" >&2; exit 2; }
      bash scripts/dev-cli.sh compiler-only
      export TKY_BIN="$PWD/_build/bin/tky"
      for target in "${extra[@]}"; do
        if [[ $completed == *" pkg:$target "* ]]; then continue; fi
        echo "==> $target"
        "$TKY_BIN" check "$target"
        "$TKY_BIN" test --timings --no-sync "$target"
        completed+="pkg:$target "
      done ;;
    dev)
      bash scripts/dev-cli.sh
      export TKY_BIN="$PWD/_build/bin/tky" ;;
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
      tkyx scripts/gen_compatibility_docs.tkyx --check
      node docs-site/compatibility_slug.test.mjs ;;
    check-tky)
      run_task dev
      tky check .
      for script in scripts/{test,e2e_host_qa,e2e_vm_qa}.tkyx; do tkyx "$script" --help; done ;;
    check-prove)
      run_task dev
      fsl-testgen plugin-check fsl-testgen-target-tky
      for target in . std/ui examples/advanced_demo; do tky prove --no-sync "$target"; done ;;
    ibex-source)
      mkdir -p _build
      if [[ ! -e _build/ibex && ! -L _build/ibex ]]; then
        ln -s "${TKY_IBEX_SOURCE:?}" _build/ibex
      fi ;;
    workspace-test)
      run_task dev
      run_task setup-js
      run_task ibex-source
      local ci_done=0
      if [[ $completed == *" ci "* ]]; then ci_done=1; fi
      TKY_CI_DONE=$ci_done TKY_WORKSPACE_TEST=1 tkyx scripts/test.tkyx ;;
    check-rust)
      run_task ibex-source
      cargo fmt --all -- --check
      cargo clippy --locked --workspace --all-targets -- -D warnings -D unused -D dead_code
      cargo clippy --locked --manifest-path crates/tky-ibex-bridge/Cargo.toml --all-targets -- -D warnings -D unused -D dead_code ;;
    test-rust)
      run_task check-rust
      cargo test --locked --workspace
      for target in sqlite clipboard tls ui-layout wasmtime ibex; do
        cargo test --locked --manifest-path "crates/tky-$target-bridge/Cargo.toml" --lib
      done
      cargo test --locked --manifest-path crates/tky-unkernel-bridge/Cargo.toml --lib -- --skip live_vm_snapshot_save_load_exec_file_and_isolation ;;
    demo-advanced|demo-ibex|demo-kotlin|demo-go|demo-swift)
      run_task dev
      bash nix/demo.sh "${task#demo-}" ;;
    test-tky)
      run_task check-tky
      run_task setup-js
      # Preserve the workspace verifier's stderr leak check when CI runs the suite.
      (
        log=$(mktemp "$PWD/_build/test-stderr.XXXXXXXX")
        trap 'rm -f "$log"' EXIT
        { tky test --timings --no-sync . 2>&1 1>&3 | tee "$log" >&2; } 3>&1
        if grep -Fq 'PERCEUS RC LEAK' "$log"; then exit 1; fi
      )
      node editors/vscode/test/verify_vscode_ext.mjs
      for lang in advanced ibex go kotlin; do run_task "demo-$lang"; done
      if [[ $(uname -s) == Darwin ]]; then
        run_task demo-swift
        bash examples/foreign_swift_kotlin_rt_check/run_swift_e2e.sh
      fi
      bash examples/foreign_swift_kotlin_rt_check/run_kotlin_e2e.sh
      tkyx examples/foreign_go_demo/verify_foreign_go.tkyx ;;
    check) for target in check-js check-rust check-tky check-prove check-ael check-compat; do run_task "$target"; done ;;
    test) run_task test-rust; run_task test-tky ;;
    ci-tky) for target in check-js check-ael check-compat check-prove test-tky; do run_task "$target"; done ;;
    ci) run_task check; run_task test ;;
    docs-api)
      run_task dev
      local prefix=${TKY_DOC_PREFIX:-/api}
      tky doc --html --url-format "${TKY_DOC_URL_FORMAT:-clean}" --include-std \
        --package std/ --mount-prefix "$prefix" --out "docs-site/_site$prefix" . ;;
    docs-build)
      run_task dev
      run_task setup-js
      rm -rf docs-site/_site
      tky build --target web --emit-js docs-site/search
      tky run --backend c docs-site
      node docs-site/search/verify.mjs
      node docs-site/verify_docs_site.mjs ;;
    docs-deploy)
      run_task docs-build
      wrangler deploy --config docs-site/wrangler.jsonc ${extra[@]+"${extra[@]}"} ;;
    test-e2e-qa|test-e2e-vm)
      run_task dev
      if [[ $task == test-e2e-qa ]]; then
        run_task setup-js
        tkyx scripts/e2e_host_qa.tkyx ${extra[@]+"${extra[@]}"}
      else
        tkyx scripts/e2e_vm_qa.tkyx ${extra[@]+"${extra[@]}"}
      fi ;;
    *) echo "Unknown workspace task: $task" >&2; exit 2 ;;
  esac
  completed+="$task "
}
for task in "$@"; do run_task "$task"; done
