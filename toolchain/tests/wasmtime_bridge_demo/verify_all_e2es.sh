#!/bin/sh
set -eu

DEMO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$DEMO_DIR/../.." && pwd)
TKY_BIN="$REPO_ROOT/_build/bin/tky"
WT_BIN=$(command -v wasmtime)
TKY_WASM="$REPO_ROOT/_build/wasm/tky.wasm"
RT_INC="${TKY_RT_INCLUDE_DIR:-$REPO_ROOT/crates/tky-runtime/csrc}"
RT_LIB="${TKY_RT_LIB_PATH:-$REPO_ROOT/_build/bridges/lib/libtky_rt.a}"
if [ -z "${TKY_RT_LIB_PATH:-}" ] && [ ! -f "$RT_LIB" ]; then
  RT_LIB="$REPO_ROOT/target/release/libtky_rt.a"
fi

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tky-wt-e2e.XXXXXX")
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "=== E2E 1: Node-free tky.wasm self-host emit-c on Wasmtime ==="
env -i PATH=/usr/bin:/bin HOME="$TMP_DIR" TKY_STD_DIR="$REPO_ROOT/std" RAYON_NUM_THREADS="${RAYON_NUM_THREADS:-1}" /bin/sh -c '
  if command -v node >/dev/null 2>&1; then
    echo "FAIL: node should not be on PATH=/usr/bin:/bin" >&2
    exit 1
  fi
  "$1" run -W component-model=y,tail-call=y,simd=y,max-memory-size=4294967296,max-wasm-stack=16777216,async-stack-size=33554432 \
    --dir "$3::/project" --dir "$4::/out" --dir "$TKY_STD_DIR::/std" --env TKY_STD_DIR=/std \
    "$2" emit-c /project /out/selfhost.c
' _ "$WT_BIN" "$TKY_WASM" "$DEMO_DIR/selfhost_fixture" "$TMP_DIR"
/usr/bin/clang -std=c11 -O2 -I"$RT_INC" "$TMP_DIR/selfhost.c" "$RT_LIB" -lpthread -o "$TMP_DIR/selfhost_bin"
E2E1_OUT=$("$TMP_DIR/selfhost_bin")
echo "E2E 1 stdout: $E2E1_OUT"
test "$E2E1_OUT" = "WASM_SELFHOST=42"
echo "[E2E 1 OK]"

echo "=== E2E 2: Async Fiber sleep on Node JSPI ==="
mkdir -p "$TMP_DIR/async_sleep"
cp "$DEMO_DIR/async_sleep_fixture/tky.mod" "$DEMO_DIR/async_sleep_fixture/tky.pkg" "$DEMO_DIR/async_sleep_fixture/main.tky" "$TMP_DIR/async_sleep/"
TKY_STD_DIR="$REPO_ROOT/std" "$TKY_BIN" build --target wasm-jspi --emit-js --no-cache "$TMP_DIR/async_sleep"
ASYNC_WASM="$TMP_DIR/async_sleep/_build/wasm/async_sleep_fixture.wasm"
test -s "$ASYNC_WASM"
ln -s "$REPO_ROOT/../node_modules" "$TMP_DIR/node_modules"
node "${ASYNC_WASM%.wasm}.mjs" > "$TMP_DIR/async.log"
grep -q 'ASYNC_SLEEP_OK=.*sum:2001000' "$TMP_DIR/async.log"
echo "[E2E 2 OK]"

echo "=== E2E 3: Build pure & evil check plugin .wasm artifacts ==="
mkdir -p "$TMP_DIR/pure_plugin" "$TMP_DIR/evil_plugin"
cp "$DEMO_DIR/pure_check_plugin/tky.mod" "$DEMO_DIR/pure_check_plugin/tky.pkg" "$DEMO_DIR/pure_check_plugin/main.tky" "$TMP_DIR/pure_plugin/"
cp "$DEMO_DIR/evil_fs_plugin/tky.mod" "$DEMO_DIR/evil_fs_plugin/tky.pkg" "$DEMO_DIR/evil_fs_plugin/main.tky" "$TMP_DIR/evil_plugin/"
TKY_STD_DIR="$REPO_ROOT/std" "$TKY_BIN" build --target wasm-jspi --no-cache "$TMP_DIR/pure_plugin"
TKY_STD_DIR="$REPO_ROOT/std" "$TKY_BIN" build --target wasm-jspi --no-cache "$TMP_DIR/evil_plugin"
PURE_WASM="$TMP_DIR/pure_plugin/_build/wasm/pure_check_plugin.wasm"
EVIL_WASM="$TMP_DIR/evil_plugin/_build/wasm/evil_fs_plugin.wasm"

# The native demo checks both plugin outcomes in E2E 5.
echo "=== E2E 4: wasm-cm Component Model execution ==="
TKY_STD_DIR="$REPO_ROOT/std" TKY_RT_INCLUDE_DIR="$RT_INC" TKY_RT_LIB_PATH="$RT_LIB" \
  "$TKY_BIN" build --no-cache -o "$TMP_DIR/cm_gen_bin" "$DEMO_DIR/cm_gen"
SHOWCASE_CM="$TMP_DIR/showcase.component.wasm"
"$TMP_DIR/cm_gen_bin" "$SHOWCASE_CM"

R_ADD=$("$WT_BIN" run --invoke 'add-ints(17, 25)' "$SHOWCASE_CM")
test "$R_ADD" = "42"
R_GREET=$("$WT_BIN" run --invoke 'greet("Tsukuyomi")' "$SHOWCASE_CM")
test "$R_GREET" = '"Hello, Tsukuyomi!"'
R_PT=$("$WT_BIN" run --invoke 'translate-point({x: 10, y: 20}, 5, -3)' "$SHOWCASE_CM")
test "$R_PT" = "{x: 15, y: 17}"
R_DIV_OK=$("$WT_BIN" run --invoke 'safe-divide(42, 6)' "$SHOWCASE_CM")
test "$R_DIV_OK" = "ok(7)"
R_DIV_ZERO=$("$WT_BIN" run --invoke 'safe-divide(42, 0)' "$SHOWCASE_CM")
test "$R_DIV_ZERO" = "err(div-by-zero)"
R_DIV_NEG=$("$WT_BIN" run --invoke 'safe-divide(-10, 2)' "$SHOWCASE_CM")
test "$R_DIV_NEG" = 'err(negative-input("negative dividend"))'
R_NOW=$("$WT_BIN" run --invoke 'monotonic-now()' "$SHOWCASE_CM")
test "$R_NOW" -ge 0
echo "E2E 4 results: add=$R_ADD greet=$R_GREET pt=$R_PT div=$R_DIV_OK|$R_DIV_ZERO|$R_DIV_NEG now=$R_NOW"
echo "[E2E 4 OK]"

echo "=== E2E 5: Symmetric Effect.provide + cached in-process demo + zero symbol leakage ==="
TKY_STD_DIR="$REPO_ROOT/std" TKY_RT_INCLUDE_DIR="$RT_INC" TKY_RT_LIB_PATH="$RT_LIB" \
  TKY_WT_PURE_PLUGIN_WASM="$PURE_WASM" TKY_WT_EVIL_PLUGIN_WASM="$EVIL_WASM" \
  "$TKY_BIN" test --all "$DEMO_DIR"
TKY_STD_DIR="$REPO_ROOT/std" TKY_RT_INCLUDE_DIR="$RT_INC" TKY_RT_LIB_PATH="$RT_LIB" \
  "$TKY_BIN" build --no-cache -o "$TMP_DIR/demo_bin" "$DEMO_DIR"
"$TMP_DIR/demo_bin" "$PURE_WASM" "$EVIL_WASM" "$SHOWCASE_CM" > "$TMP_DIR/demo.log"
cat "$TMP_DIR/demo.log"
grep -q 'live=0 diags=.*no-todo' "$TMP_DIR/demo.log"

TKY_STD_DIR="$REPO_ROOT/std" TKY_RT_INCLUDE_DIR="$RT_INC" TKY_RT_LIB_PATH="$RT_LIB" \
  "$TKY_BIN" build --no-cache -o "$TMP_DIR/host_only_bin" "$DEMO_DIR/minimal_host_only_app"
HOST_ONLY_OUT=$("$TMP_DIR/host_only_bin")
echo "host_only stdout: $HOST_ONLY_OUT"
test "$HOST_ONLY_OUT" = "HOST_ONLY=host_unavailable"
LEAK_HOST=$(nm "$TMP_DIR/host_only_bin" | grep -c "tky_wasmtime_" || true)
test "$LEAK_HOST" -eq 0
TKY_STD_DIR="$REPO_ROOT/std" "$TKY_BIN" build --target wasm-jspi --no-cache -o "$TMP_DIR/host_only.wasm" "$DEMO_DIR/minimal_host_only_app"
echo "host_only wasm built cleanly with zero native FFI"

TKY_STD_DIR="$REPO_ROOT/std" TKY_RT_INCLUDE_DIR="$RT_INC" TKY_RT_LIB_PATH="$RT_LIB" \
  "$TKY_BIN" build --no-cache -o "$TMP_DIR/parallel_demo_bin" "$REPO_ROOT/../examples/parallel_demo"
LEAK_PARALLEL=$(nm "$TMP_DIR/parallel_demo_bin" | grep -c "tky_wasmtime_" || true)
test "$LEAK_PARALLEL" -eq 0
echo "tky_wasmtime_ symbol counts: host_only=$LEAK_HOST parallel_demo=$LEAK_PARALLEL"
echo "[E2E 5 OK]"
echo "[ALL 5 WASMTIME BRIDGE E2ES PASSED]"
