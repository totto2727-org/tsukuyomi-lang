#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

CARGO_BIN="${CARGO:-/Users/totto2727/.cargo/bin/cargo}"
NODE_BIN="${TKY_NODE:-/Users/totto2727/.local/share/vite-plus/bin/node}"
AEL_BIN="/nix/store/aza2wns7ag6vdcd3jp5p9z19md7lwvb3-ael-0.2.0-unstable-2026-12-15/bin/ael"
TKY_BIN="$REPO_ROOT/_build/bin/tky"

if [ ! -x "$TKY_BIN" ] || [ ! -f "$REPO_ROOT/_build/wasm/tsukuyomi.wasm" ]; then
  "$REPO_ROOT/scripts/bootstrap.sh"
fi

export TKY_RT_INCLUDE_DIR="$REPO_ROOT/crates/tky-runtime/csrc"
export TKY_RT_LIB_PATH="$REPO_ROOT/target/release/libtky_rt.a"
export TKY_STD_DIR="$REPO_ROOT/std"
export TKY_CRANELIFT_EMIT_BIN="$REPO_ROOT/target/release/tky-cranelift-emit"
export TKY_NODE="$NODE_BIN"

check_no_leak() {
  local label="$1"
  shift
  local err_file
  err_file="$(mktemp "${TMPDIR:-/tmp}/tky-err-XXXXXX")"
  if ! "$@" 2>"$err_file"; then
    cat "$err_file" >&2
    rm -f "$err_file"
    echo "FAIL: $label" >&2
    exit 1
  fi
  if grep -q "PERCEUS RC LEAK" "$err_file"; then
    cat "$err_file" >&2
    rm -f "$err_file"
    echo "FAIL: Perceus RC leak in $label" >&2
    exit 1
  fi
  rm -f "$err_file"
}

echo "==> [1/6] Zero allow(...) check across crates/ compiler/ cmd/ std/ examples/"
if grep -rn --exclude-dir=target --exclude-dir=_build --exclude-dir=node_modules 'allow(' crates/ compiler/ cmd/ std/ examples/; then
  echo "error: forbidden allow(...) found!" >&2
  exit 1
fi
echo "PASS: zero allow(...)"

echo "==> [2/6] Strict Clippy on tky-ibex-bridge and workspace"
"$CARGO_BIN" clippy --manifest-path crates/tky-ibex-bridge/Cargo.toml --all-targets -- -D warnings -D unused -D dead_code
"$CARGO_BIN" clippy --workspace --all-targets -- -D warnings -D unused -D dead_code

echo "==> [3/6] cargo test --workspace"
"$CARGO_BIN" test --workspace

echo "==> [4/6] Self-hosted compiler test suite (_build/bin/tky test .)"
check_no_leak "tky test ." "$TKY_BIN" test .

echo "==> [5/6] Full E2E verification driven by _build/bin/tky"
check_no_leak "parallel_demo test" "$TKY_BIN" test examples/parallel_demo
check_no_leak "parallel_demo run (1 worker)" env TKY_WORKERS=1 "$TKY_BIN" run examples/parallel_demo
check_no_leak "parallel_demo run (4 workers)" env TKY_WORKERS=4 "$TKY_BIN" run examples/parallel_demo
check_no_leak "parallel_demo cranelift (1 worker)" env TKY_WORKERS=1 "$TKY_BIN" run --backend cranelift examples/parallel_demo
check_no_leak "parallel_demo cranelift (4 workers)" env TKY_WORKERS=4 "$TKY_BIN" run --backend cranelift examples/parallel_demo

check_no_leak "advanced_demo prove" "$TKY_BIN" prove examples/advanced_demo
if [ ! -f examples/advanced_demo/rust_helper/target/release/librust_helper.a ]; then
  "$CARGO_BIN" build --release --manifest-path examples/advanced_demo/rust_helper/Cargo.toml
fi
check_no_leak "advanced_demo run" "$TKY_BIN" run examples/advanced_demo

check_no_leak "ibex_sideload_demo build" "$TKY_BIN" build examples/ibex_sideload_demo
check_no_leak "ibex_sideload_demo run (Node-free PATH)" env PATH=/usr/bin:/bin examples/ibex_sideload_demo/_build/ibex_sideload_demo
check_no_leak "schema_demo build" "$TKY_BIN" build examples/schema_demo
if nm examples/parallel_demo/_build/parallel_demo 2>/dev/null | grep -q tky_ibex_; then
  echo "FAIL: non-TS binary unexpectedly linked Ibex symbols!" >&2
  exit 1
fi
echo "PASS: non-TS binary omits Ibex"
for bin in examples/parallel_demo/_build/parallel_demo examples/schema_demo/_build/schema_demo; do
  if [ ! -f "$bin" ]; then
    echo "FAIL: expected binary missing for nm check: $bin" >&2
    exit 1
  fi
  if nm "$bin" 2>/dev/null | grep -Eq 'tky_swift_|tky_jni_|tky_ui_'; then
    echo "FAIL: non-UI/non-foreign binary unexpectedly linked Swift/JNI/UI symbols: $bin" >&2
    exit 1
  fi
done
echo "PASS: parallel_demo and schema_demo omit tky_swift_/tky_jni_/tky_ui_"

check_no_leak "wasm_jspi_demo run --target wasm" "$TKY_BIN" run --target wasm examples/wasm_jspi_demo
"$NODE_BIN" examples/wasm_jspi_demo/verify_js_consumer.mjs

check_no_leak "effect_stdlib_demo run C11" "$TKY_BIN" run examples/effect_stdlib_demo
check_no_leak "effect_stdlib_demo run cranelift" "$TKY_BIN" run --backend cranelift examples/effect_stdlib_demo
check_no_leak "effect_stdlib_demo run wasm" "$TKY_BIN" run --target wasm examples/effect_stdlib_demo

"$NODE_BIN" "$REPO_ROOT/scripts/test_e2e_checks.mjs"
"$NODE_BIN" "$REPO_ROOT/scripts/test_lsp.mjs"
"$NODE_BIN" "$REPO_ROOT/scripts/test_wasm_selfhost.mjs"

echo "==> [6/6] AEL lock & check"
AEL_NO_DAEMON=1 "$AEL_BIN" lock --no-daemon
AEL_NO_DAEMON=1 "$AEL_BIN" check --no-daemon --yes

echo "==> ALL GATES PASSED!"
