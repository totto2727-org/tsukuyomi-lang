#!/usr/bin/env bash
# Validate the actual module that will be installed. A guest error or a leak
# must fail the build even when a different module layout would hide it.
set -euo pipefail
module=$1
project=$2
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT

emit() {
  "$TKY_WASMTIME_RUN_BIN" --print-stats "$1" -- emit-c "$project" "$work/out.c" 2>"$work/stats"
}

if ! emit "$module"; then
  if ! grep -Fq 'aarch64/inst/' "$work/stats" || ! grep -Fq 'pc_rel <= self.max_pos_range()' "$work/stats"; then
    cat "$work/stats" >&2
    exit 1
  fi
  echo 'Retrying the AArch64 branch-range failure with merged Wasm functions' >&2
  "$TKY_WASM_OPT" --enable-simd --enable-multivalue --enable-tail-call --enable-bulk-memory \
    --enable-sign-ext --enable-mutable-globals --duplicate-function-elimination \
    --merge-similar-functions "$module" -o "$work/merged.wasm"
  rm -f "$work/out.c"
  if ! emit "$work/merged.wasm"; then
    cat "$work/stats" >&2
    exit 1
  fi
fi
cat "$work/stats" >&2
grep -Fq 'exit_code=0 ' "$work/stats"
grep -Fq 'live_allocations=0 ' "$work/stats"
test -s "$work/out.c"
if [[ -f "$work/merged.wasm" ]]; then
  mv "$work/merged.wasm" "$module"
fi
