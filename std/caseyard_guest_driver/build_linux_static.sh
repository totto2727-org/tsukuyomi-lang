#!/usr/bin/env bash
set -euo pipefail

DRIVER_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$DRIVER_DIR/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$DRIVER_DIR/target}"
OUT_BIN="${OUT_BIN:-$OUT_DIR/caseyard-guest-driver-linux-aarch64}"
TRIPLE="${TRIPLE:-aarch64-unknown-linux-musl}"
BACKEND="${TKY_BACKEND:-c}"

mkdir -p "$OUT_DIR" "$(dirname "$OUT_BIN")"

TKY_ARGS=(build --backend "$BACKEND" --release --triple "$TRIPLE" "$DRIVER_DIR" -o "$OUT_BIN")
if [ -n "${CC:-}" ]; then
  TKY_ARGS+=(--cc "$CC")
fi

export TKY_STD_DIR="$REPO_ROOT/std"
export TKY_RT_INCLUDE_DIR="$REPO_ROOT/crates/tky-runtime/csrc"
export TKY_RT_LIB_PATH="$REPO_ROOT/target/release/libtky_rt.a"
export TKY_CRANELIFT_EMIT_BIN="$REPO_ROOT/target/release/tky-cranelift-emit"

if [ -n "${CC:-}" ] || command -v zig >/dev/null 2>&1; then
  "$REPO_ROOT/_build/bin/tky" "${TKY_ARGS[@]}"
else
  /nix/var/nix/profiles/default/bin/nix shell nixpkgs#zig --command \
    "$REPO_ROOT/_build/bin/tky" "${TKY_ARGS[@]}"
fi

file "$OUT_BIN"
wc -c "$OUT_BIN"
