#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

STAGE0_SHA="7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3"
STAGE2_SHA="558b8b520f87bbbb11145e7ad5ac245514b079bb"
BRIDGE_SHA="03dc2d470e061dacec483566bf6817883e9854aa"
SCHEMA_BRIDGE_SHA="3723b1dd7c2017ddf3561557fb22d612dbce7a3e"
CARGO_BIN="${CARGO:-/Users/totto2727/.cargo/bin/cargo}"

STAGE0_WT=""
STAGE2_WT=""
BRIDGE_WT=""
SCHEMA_BRIDGE_WT=""

cleanup_worktrees() {
  for wt in "$SCHEMA_BRIDGE_WT" "$BRIDGE_WT" "$STAGE2_WT" "$STAGE0_WT"; do
    if [ -n "$wt" ] && [ -d "$wt" ]; then
      git -C "$REPO_ROOT" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"
    fi
  done
}
trap cleanup_worktrees EXIT

echo "==> [1/6] Building native runtime & Cranelift bridge on HEAD"
"$CARGO_BIN" build --release --workspace
RT_ARCHIVE="$(find "$REPO_ROOT/target/release/build" -path '*/tky-runtime-*/out/libtky_rt.a' | head -n 1)"
if [ -z "$RT_ARCHIVE" ] || [ ! -f "$RT_ARCHIVE" ]; then
  echo "error: libtky_rt.a not found under target/release/build" >&2
  exit 1
fi
cp "$RT_ARCHIVE" "$REPO_ROOT/target/release/libtky_rt.a"

if [ ! -f "$REPO_ROOT/crates/tky-ibex-bridge/target/release/libtky_ibex.a" ]; then
  echo "==> Building optional crates/tky-ibex-bridge (libtky_ibex.a)"
  "$CARGO_BIN" build --release --manifest-path "$REPO_ROOT/crates/tky-ibex-bridge/Cargo.toml"
fi

echo "==> [2/6] Materializing Stage 0 ($STAGE0_SHA) in temporary detached worktree"
STAGE0_WT="$(mktemp -d "${TMPDIR:-/tmp}/tky-stage0-XXXXXX")"
git -C "$REPO_ROOT" worktree add --detach "$STAGE0_WT" "$STAGE0_SHA"
(cd "$STAGE0_WT" && "$CARGO_BIN" build --release -p tky-cli)

echo "==> [3/6] Materializing cutover ($STAGE2_SHA), collection bridge ($BRIDGE_SHA) & schema bridge ($SCHEMA_BRIDGE_SHA)"
STAGE2_WT="$(mktemp -d "${TMPDIR:-/tmp}/tky-stage2-XXXXXX")"
BRIDGE_WT="$(mktemp -d "${TMPDIR:-/tmp}/tky-bridge-XXXXXX")"
SCHEMA_BRIDGE_WT="$(mktemp -d "${TMPDIR:-/tmp}/tky-schema-bridge-XXXXXX")"
git -C "$REPO_ROOT" worktree add --detach "$STAGE2_WT" "$STAGE2_SHA"
git -C "$REPO_ROOT" worktree add --detach "$BRIDGE_WT" "$BRIDGE_SHA"
git -C "$REPO_ROOT" worktree add --detach "$SCHEMA_BRIDGE_WT" "$SCHEMA_BRIDGE_SHA"

(cd "$BRIDGE_WT" && "$CARGO_BIN" build --release -p tky-runtime)
BRIDGE_RT_ARCHIVE="$(find "$BRIDGE_WT/target/release/build" -path '*/tky-runtime-*/out/libtky_rt.a' | head -n 1)"
if [ -z "$BRIDGE_RT_ARCHIVE" ] || [ ! -f "$BRIDGE_RT_ARCHIVE" ]; then
  echo "error: bridge libtky_rt.a not found under $BRIDGE_WT/target/release/build" >&2
  exit 1
fi
cp "$BRIDGE_RT_ARCHIVE" "$BRIDGE_WT/target/release/libtky_rt.a"

mkdir -p "$REPO_ROOT/_build/bootstrap" "$REPO_ROOT/_build/bin"

echo "==> Compiling cutover ($STAGE2_SHA) with Stage 0 -> _build/bootstrap/tky_stage1_cutover"
TKY_RT_INCLUDE_DIR="$BRIDGE_WT/crates/tky-runtime/csrc" \
TKY_RT_LIB_PATH="$BRIDGE_WT/target/release/libtky_rt.a" \
TKY_STD_DIR="$STAGE2_WT/std" \
  "$STAGE0_WT/target/release/tky" build "$STAGE2_WT"
cp "$STAGE2_WT/_build/tsukuyomi" "$REPO_ROOT/_build/bootstrap/tky_stage1_cutover"

echo "==> Compiling collection bridge ($BRIDGE_SHA) with cutover -> _build/bootstrap/tky_stage2_bridge"
TKY_RT_INCLUDE_DIR="$BRIDGE_WT/crates/tky-runtime/csrc" \
TKY_RT_LIB_PATH="$BRIDGE_WT/target/release/libtky_rt.a" \
TKY_STD_DIR="$BRIDGE_WT/std" \
  "$REPO_ROOT/_build/bootstrap/tky_stage1_cutover" build "$BRIDGE_WT" -o "$REPO_ROOT/_build/bootstrap/tky_stage2_bridge"

echo "==> Compiling schema bridge ($SCHEMA_BRIDGE_SHA) with collection bridge -> _build/bootstrap/tky_stage3_schema_bridge"
TKY_RT_INCLUDE_DIR="$REPO_ROOT/crates/tky-runtime/csrc" \
TKY_RT_LIB_PATH="$REPO_ROOT/target/release/libtky_rt.a" \
TKY_STD_DIR="$SCHEMA_BRIDGE_WT/std" \
  "$REPO_ROOT/_build/bootstrap/tky_stage2_bridge" build "$SCHEMA_BRIDGE_WT" -o "$REPO_ROOT/_build/bootstrap/tky_stage3_schema_bridge"

echo "==> Removing temporary detached bootstrap worktrees"
cleanup_worktrees
STAGE0_WT=""
STAGE2_WT=""
BRIDGE_WT=""
SCHEMA_BRIDGE_WT=""
trap - EXIT

export TKY_RT_INCLUDE_DIR="$REPO_ROOT/crates/tky-runtime/csrc"
export TKY_RT_LIB_PATH="$REPO_ROOT/target/release/libtky_rt.a"
export TKY_STD_DIR="$REPO_ROOT/std"
export TKY_CRANELIFT_EMIT_BIN="$REPO_ROOT/target/release/tky-cranelift-emit"

rm -rf "$REPO_ROOT/_build/cache"

echo "==> [4/6] Compiling HEAD (.) with schema bridge -> Stage A (_build/bootstrap/tky_stageA)"
"$REPO_ROOT/_build/bootstrap/tky_stage3_schema_bridge" build --no-cache "$REPO_ROOT" -o "$REPO_ROOT/_build/bootstrap/tky_stageA"

echo "==> [5/6] Stage A -> Stage B (_build/bin/tky) byte-for-byte fixed-point check"
"$REPO_ROOT/_build/bootstrap/tky_stageA" emit-c "$REPO_ROOT" "$REPO_ROOT/_build/bootstrap/stageA.c"
"$REPO_ROOT/_build/bootstrap/tky_stageA" build --no-cache "$REPO_ROOT" -o "$REPO_ROOT/_build/bin/tky"
"$REPO_ROOT/_build/bin/tky" emit-c "$REPO_ROOT" "$REPO_ROOT/_build/bootstrap/stageB.c"

SHAA="$(shasum -a 256 "$REPO_ROOT/_build/bootstrap/stageA.c" | awk '{print $1}')"
SHAB="$(shasum -a 256 "$REPO_ROOT/_build/bootstrap/stageB.c" | awk '{print $1}')"
SIZEA="$(wc -c < "$REPO_ROOT/_build/bootstrap/stageA.c" | tr -d ' ')"
echo "  stageA.c: $SIZEA bytes  sha256=$SHAA"
echo "  stageB.c: sha256=$SHAB"
if [ "$SHAA" != "$SHAB" ] || ! cmp -s "$REPO_ROOT/_build/bootstrap/stageA.c" "$REPO_ROOT/_build/bootstrap/stageB.c"; then
  echo "error: Stage A != Stage B fixed-point mismatch!" >&2
  exit 1
fi
echo "  FIXED POINT VERIFIED (stageA.c == stageB.c)"

echo "==> [6/6] Self-compiling compiler to single-file Wasm (_build/wasm/tsukuyomi.wasm)"
"$REPO_ROOT/_build/bin/tky" build --no-cache --target wasm "$REPO_ROOT"
WASM_SIZE="$(wc -c < "$REPO_ROOT/_build/wasm/tsukuyomi.wasm" | tr -d ' ')"
echo "  _build/wasm/tsukuyomi.wasm: $WASM_SIZE bytes"
echo "==> Bootstrap complete!"
