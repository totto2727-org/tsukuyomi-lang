#!/usr/bin/env bash
# Minimal launch shim: locate or bootstrap tkyx, then delegate to dev.tkyx.
set -euo pipefail
export TKY_CALLER_PWD="${TKY_CALLER_PWD:-$PWD}"
case "${TKYX_CACHE_DIR:-}" in ""|/*) ;; *) export TKYX_CACHE_DIR="$PWD/$TKYX_CACHE_DIR" ;; esac
case "${TKYX_BIN:-}" in ""|/*) ;; *) export TKYX_BIN="$PWD/$TKYX_BIN" ;; esac
if [[ -f tky.mod && -f ../flake.nix ]]; then cd ..; fi
[[ -f toolchain/tky.mod && -f flake.nix ]] || { echo "Run at the repository root" >&2; exit 1; }
export TKYX_CACHE_DIR="${TKYX_CACHE_DIR:-$PWD/toolchain/_build/tkyx-cache}"
tkyx="${TKYX_BIN:-}"
if [[ -z $tkyx && -x toolchain/_build/bin/tkyx ]]; then tkyx="$PWD/toolchain/_build/bin/tkyx"; fi
if [[ -z $tkyx ]]; then tkyx="$(command -v tkyx || true)"; fi
if [[ -z ${TKY_RT_LIB_PATH:-} && ( -z $tkyx || $tkyx == "$PWD/toolchain/_build/bin/tkyx" ) ]]; then
  exec nix develop --no-update-lock-file .#default --command bash scripts/dev.sh "$@"
fi
if [[ -z $tkyx ]]; then
  had_tky=0
  if [[ -x toolchain/_build/bin/tky ]]; then had_tky=1; fi
  (cd toolchain && bash ../scripts/dev-cli.sh bootstrap-tkyx) >&2
  tkyx="$PWD/toolchain/_build/bin/tkyx"
  if [[ $had_tky -eq 0 && -x toolchain/_build/bin/tky && -x toolchain/_build/bin/fsl-testgen-target-tky ]]; then
    export TKY_DEV_BOOTSTRAPPED=1
  fi
fi
mkdir -p -m 0700 "$TKYX_CACHE_DIR"
export TKY_STD_DIR="${TKY_STD_DIR:-$PWD/toolchain/std}" TKY_REPO_ROOT="${TKY_REPO_ROOT:-$PWD/toolchain}" TKY_FIBER_STACK_KB="${TKY_FIBER_STACK_KB:-65536}"
PATH="$PWD/toolchain/_build/bin:$PATH" exec "$tkyx" dev.tkyx "$@"
