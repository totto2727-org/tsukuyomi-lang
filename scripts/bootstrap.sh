#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

STAGE0_SHA="7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3"
CARGO_BIN="${CARGO:-/Users/totto2727/.cargo/bin/cargo}"

echo "==> [1/4] Building native runtime & Cranelift bridge on HEAD"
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

echo "==> [2/4] Materializing Stage 0 ($STAGE0_SHA) in temporary detached git worktree"
STAGE0_WT="$(mktemp -d "${TMPDIR:-/tmp}/tky-stage0-XXXXXX")"
cleanup_stage0() {
  if [ -n "${STAGE0_WT:-}" ] && [ -d "$STAGE0_WT" ]; then
    git -C "$REPO_ROOT" worktree remove --force "$STAGE0_WT" >/dev/null 2>&1 || rm -rf "$STAGE0_WT"
  fi
}
trap cleanup_stage0 EXIT

git -C "$REPO_ROOT" worktree add --detach "$STAGE0_WT" "$STAGE0_SHA"
(cd "$STAGE0_WT" && "$CARGO_BIN" build --release -p tky-cli)

mkdir -p "$REPO_ROOT/_build/bootstrap" "$REPO_ROOT/_build/bin"

export TKY_RT_INCLUDE_DIR="$REPO_ROOT/crates/tky-runtime/csrc"
export TKY_RT_LIB_PATH="$REPO_ROOT/target/release/libtky_rt.a"
export TKY_STD_DIR="$REPO_ROOT/std"
export TKY_CRANELIFT_EMIT_BIN="$REPO_ROOT/target/release/tky-cranelift-emit"

echo "==> Compiling HEAD (.) with Stage 0 -> Stage 1 (_build/bootstrap/tky_stage1)"
"$STAGE0_WT/target/release/tky" build "$REPO_ROOT"
cp "$REPO_ROOT/_build/tsukuyomi" "$REPO_ROOT/_build/bootstrap/tky_stage1"

echo "==> Removing temporary Stage 0 worktree"
cleanup_stage0
trap - EXIT

echo "==> [3/4] Stage 1 -> Stage 2 (_build/bin/tky) -> Stage 3 fixed-point check"
"$REPO_ROOT/_build/bootstrap/tky_stage1" emit-c "$REPO_ROOT" "$REPO_ROOT/_build/bootstrap/stage2.c"
"$REPO_ROOT/_build/bootstrap/tky_stage1" build "$REPO_ROOT" -o "$REPO_ROOT/_build/bin/tky"
"$REPO_ROOT/_build/bin/tky" emit-c "$REPO_ROOT" "$REPO_ROOT/_build/bootstrap/stage3.c"

SHA2="$(shasum -a 256 "$REPO_ROOT/_build/bootstrap/stage2.c" | awk '{print $1}')"
SHA3="$(shasum -a 256 "$REPO_ROOT/_build/bootstrap/stage3.c" | awk '{print $1}')"
SIZE2="$(wc -c < "$REPO_ROOT/_build/bootstrap/stage2.c" | tr -d ' ')"
echo "  stage2.c: $SIZE2 bytes  sha256=$SHA2"
echo "  stage3.c: sha256=$SHA3"
if [ "$SHA2" != "$SHA3" ] || ! cmp -s "$REPO_ROOT/_build/bootstrap/stage2.c" "$REPO_ROOT/_build/bootstrap/stage3.c"; then
  echo "error: Stage 2 != Stage 3 fixed-point mismatch!" >&2
  exit 1
fi
echo "  FIXED POINT VERIFIED (stage2.c == stage3.c)"

echo "==> [4/4] Self-compiling compiler to single-file Wasm (_build/wasm/tsukuyomi.wasm)"
"$REPO_ROOT/_build/bin/tky" build --target wasm "$REPO_ROOT"
WASM_SIZE="$(wc -c < "$REPO_ROOT/_build/wasm/tsukuyomi.wasm" | tr -d ' ')"
echo "  _build/wasm/tsukuyomi.wasm: $WASM_SIZE bytes"
echo "==> Bootstrap complete!"
