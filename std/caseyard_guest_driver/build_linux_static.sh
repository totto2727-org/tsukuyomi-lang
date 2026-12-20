#!/usr/bin/env bash
set -euo pipefail

DRIVER_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$DRIVER_DIR/../.." && pwd)"
OUT_DIR="$DRIVER_DIR/target"
OUT_C="$OUT_DIR/caseyard_guest_driver.c"
OUT_BIN="$OUT_DIR/caseyard-guest-driver-linux-aarch64"

mkdir -p "$OUT_DIR"

TKY_STD_DIR="$REPO_ROOT/std" "$REPO_ROOT/_build/bin/tky" emit-c "$DRIVER_DIR" "$OUT_C"

/nix/var/nix/profiles/default/bin/nix shell nixpkgs#zig --command \
  zig cc -target aarch64-linux-musl -static -std=c11 -O2 \
  -D_GNU_SOURCE -Wl,-z,noexecstack \
  -I "$REPO_ROOT/crates/tky-runtime/csrc" \
  "$OUT_C" \
  "$DRIVER_DIR/guest_sys.c" \
  "$REPO_ROOT/crates/tky-runtime/csrc/tky_rt.c" \
  "$REPO_ROOT/crates/tky-runtime/csrc/tky_ctx_switch.S" \
  -lpthread -o "$OUT_BIN"

file "$OUT_BIN"
wc -c "$OUT_BIN"
