#!/usr/bin/env bash
# Minimal pre-bootstrap shim: run from toolchain/ inside the dependency shell.
set -euo pipefail
caller_pwd="$PWD"
if [[ ${1:-} == --version ]]; then
  if [[ -f toolchain/tky.mod && -f flake.nix ]]; then cd toolchain; fi
elif [[ -f toolchain/tky.mod && -f flake.nix ]]; then
  exec bash scripts/dev.sh dev
fi
[[ -f tky.mod && -f ../flake.nix ]] || { echo "Run at the repository root or in toolchain/" >&2; exit 1; }
resolve_initial() {
  local init="${TKY_BOOTSTRAP_CLI:-}"
  if [[ -n $init && $init != /* ]]; then init="$caller_pwd/$init"; fi
  if [[ -z $init ]]; then
    if [[ -x _build/bin/tky ]]; then init="$PWD/_build/bin/tky"
    elif [[ -x ${TKY_BIN:-} ]]; then init="$TKY_BIN"
    elif command -v tky >/dev/null; then init="$(command -v tky)"
    else
      local seed="${TKY_COMMAND_SEED:-}" stage_a
      if [[ -n $seed ]]; then
        if [[ $seed != /* ]]; then seed="$caller_pwd/$seed"; fi
        stage_a=$(TKY_COMMAND_SEED="$seed" nix build --no-link --no-update-lock-file --print-out-paths --impure --expr 'let flake = builtins.getFlake ("path:" + toString ./..); in (flake.packages.${builtins.currentSystem}.tky.tsukuyomi.override { seedWasm = builtins.path { path = builtins.getEnv "TKY_COMMAND_SEED"; name = "tky-command.wasm"; }; }).stageA')
      else
        stage_a=$(nix build --no-link --no-update-lock-file --print-out-paths ..#tky.stageA)
      fi
      init="$stage_a/bin/tky"
    fi
  fi
  [[ -x $init ]] || { echo "Missing bootstrap compiler: $init" >&2; exit 1; }
  printf '%s\n' "$init"
}
if [[ ${1:-} == --version ]]; then
  initial="$(resolve_initial)"
  exec "$initial" --version
fi
: "${TKY_NATIVE_LIB_DIR:?}" "${TKY_RT_INCLUDE_DIR:?}" "${TKY_RT_LIB_PATH:?}"
mkdir -p _build/bin _build/dev/tools
tkyx="${TKYX_BIN:-}"
if [[ -z $tkyx && -x _build/bin/tkyx ]]; then tkyx="$PWD/_build/bin/tkyx"; fi
if [[ -z $tkyx ]]; then tkyx="$(command -v tkyx || true)"; fi
if [[ -n $tkyx ]]; then
  if [[ ${1:-} == bootstrap-tkyx ]]; then exit 0; fi
  exec "$tkyx" ../scripts/dev_cli.tkyx "$@"
fi
stage_dir=$(mktemp -d "$PWD/_build/dev/next.XXXXXXXX")
trap 'rm -rf "$stage_dir"' EXIT
mkdir -p "$stage_dir/bin"
initial="$(resolve_initial)"
export TKY_STD_DIR="$PWD/std" TKY_REPO_ROOT="$PWD" TKY_FIBER_STACK_KB="${TKY_FIBER_STACK_KB:-65536}"
export TKY_BIN="$initial"
if [[ ${1:-} == bootstrap-tkyx ]]; then
  if [[ ! -x _build/bin/tky ]]; then
    "$initial" build cmd/tky -o _build/dev/tools/tky
    cp _build/dev/tools/tky "$stage_dir/tky"
    mv -f "$stage_dir/tky" _build/bin/tky
  fi
  export TKY_BIN="$PWD/_build/bin/tky"
  "$TKY_BIN" build cmd/tkyx -o _build/dev/tools/tkyx
  cp _build/dev/tools/tkyx "$stage_dir/tkyx"
  mv -f "$stage_dir/tkyx" _build/bin/tkyx
  if [[ ! -x _build/bin/fsl-testgen-target-tky ]]; then
    "$TKY_BIN" build cmd/fsl_testgen_target_tky -o _build/dev/tools/fsl-testgen-target-tky
    cp _build/dev/tools/fsl-testgen-target-tky "$stage_dir/fsl-testgen-target-tky"
    mv -f "$stage_dir/fsl-testgen-target-tky" _build/bin/fsl-testgen-target-tky
  fi
  exit 0
fi
"$initial" build cmd/tkyx -o "$stage_dir/bin/tkyx"
"$stage_dir/bin/tkyx" ../scripts/dev_cli.tkyx "$@"
