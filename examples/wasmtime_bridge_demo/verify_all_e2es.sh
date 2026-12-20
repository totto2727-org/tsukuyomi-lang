#!/bin/sh
set -eu

DEMO_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$DEMO_DIR/../.." && pwd)
TKY_BIN="$REPO_ROOT/_build/bin/tky"
WT_BIN="$REPO_ROOT/crates/tky-wasmtime-bridge/target/release/tky-wasmtime-run"
TKY_WASM="$REPO_ROOT/_build/wasm/tky.wasm"
RT_INC="$REPO_ROOT/crates/tky-runtime/csrc"
RT_LIB="$REPO_ROOT/target/release/libtky_rt.a"

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tky-wt-e2e.XXXXXX")
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "=== E2E 1: Node-free tky.wasm self-host emit-c on Wasmtime ==="
env -i PATH=/usr/bin:/bin HOME="$TMP_DIR" TKY_STD_DIR="$REPO_ROOT/std" /bin/sh -c '
  if command -v node >/dev/null 2>&1; then
    echo "FAIL: node should not be on PATH=/usr/bin:/bin" >&2
    exit 1
  fi
  "$1" --print-stats "$2" -- emit-c "$3" "$4" 2>"$5"
' _ "$WT_BIN" "$TKY_WASM" "$DEMO_DIR/selfhost_fixture" "$TMP_DIR/selfhost.c" "$TMP_DIR/e2e1.stats"
cat "$TMP_DIR/e2e1.stats"
grep -q "live_allocations=0" "$TMP_DIR/e2e1.stats"
/usr/bin/clang -std=c11 -O2 -I"$RT_INC" "$TMP_DIR/selfhost.c" "$RT_LIB" -lpthread -o "$TMP_DIR/selfhost_bin"
E2E1_OUT=$("$TMP_DIR/selfhost_bin")
echo "E2E 1 stdout: $E2E1_OUT"
test "$E2E1_OUT" = "WASM_SELFHOST=42"
echo "[E2E 1 OK]"

echo "=== E2E 2: Async Fiber sleep & fuel auto-yield without JSPI/Asyncify ==="
mkdir -p "$TMP_DIR/async_sleep"
cp "$DEMO_DIR/async_sleep_fixture/tky.mod" "$DEMO_DIR/async_sleep_fixture/tky.pkg" "$DEMO_DIR/async_sleep_fixture/main.tky" "$TMP_DIR/async_sleep/"
TKY_STD_DIR="$REPO_ROOT/std" "$TKY_BIN" build --target wasm --no-cache "$TMP_DIR/async_sleep"
ASYNC_WASM="$TMP_DIR/async_sleep/_build/wasm/async_sleep_fixture.wasm"
E2E2_OUT=$("$WT_BIN" --fuel-yield 10000 --print-stats "$ASYNC_WASM" 2>"$TMP_DIR/e2e2.stats")
echo "E2E 2 stdout: $E2E2_OUT"
cat "$TMP_DIR/e2e2.stats"
printf '%s\n' "$E2E2_OUT" | grep -q "ASYNC_SLEEP_OK=.*sum:2001000"
grep -q "live_allocations=0" "$TMP_DIR/e2e2.stats"
echo "[E2E 2 OK]"

echo "=== E2E 3: Build pure & evil check plugin .wasm artifacts ==="
mkdir -p "$TMP_DIR/pure_plugin" "$TMP_DIR/evil_plugin"
cp "$DEMO_DIR/pure_check_plugin/tky.mod" "$DEMO_DIR/pure_check_plugin/tky.pkg" "$DEMO_DIR/pure_check_plugin/main.tky" "$TMP_DIR/pure_plugin/"
cp "$DEMO_DIR/evil_fs_plugin/tky.mod" "$DEMO_DIR/evil_fs_plugin/tky.pkg" "$DEMO_DIR/evil_fs_plugin/main.tky" "$TMP_DIR/evil_plugin/"
TKY_STD_DIR="$REPO_ROOT/std" "$TKY_BIN" build --target wasm --no-cache "$TMP_DIR/pure_plugin"
TKY_STD_DIR="$REPO_ROOT/std" "$TKY_BIN" build --target wasm --no-cache "$TMP_DIR/evil_plugin"
PURE_WASM="$TMP_DIR/pure_plugin/_build/wasm/pure_check_plugin.wasm"
EVIL_WASM="$TMP_DIR/evil_plugin/_build/wasm/evil_fs_plugin.wasm"

E2E3_PLUGIN_OUT=$("$WT_BIN" --eval-plugin "$PURE_WASM" --input '{"text":"TODO fix"}' --print-stats 2>"$TMP_DIR/e2e3_pure.stats")
echo "E2E 3 pure cli: $E2E3_PLUGIN_OUT"
cat "$TMP_DIR/e2e3_pure.stats"
printf '%s\n' "$E2E3_PLUGIN_OUT" | grep -q "no-todo"
grep -q "live_allocations=0" "$TMP_DIR/e2e3_pure.stats"

if "$WT_BIN" --eval-plugin "$EVIL_WASM" --input '{}' 2>"$TMP_DIR/e2e3_evil.err"; then
  echo "FAIL: evil_fs_plugin should have been rejected" >&2
  exit 1
fi
cat "$TMP_DIR/e2e3_evil.err"
grep -q "fs_read_file" "$TMP_DIR/e2e3_evil.err"
echo "[E2E 3 CLI OK]"

echo "=== E2E 4: wasm-cm Component Model execution with live_allocations=0 ==="
mkdir -p "$TMP_DIR/cm_gen/compiler"
printf '%s\n' 'module "tsukuyomi"' 'version "0.2.0"' > "$TMP_DIR/cm_gen/tky.mod"
printf '%s\n' 'is_main true' 'import {' '  "tsukuyomi/compiler/wasm_cm" as @wasm_cm' '}' > "$TMP_DIR/cm_gen/tky.pkg"
printf '%s\n' \
  'pub fn main : Unit -> Unit ! Never with { Env, Fs, Io }' \
  'pub fn main () =' \
  '  let args = @env.args ()' \
  '  if @list.len args >= 1 then' \
  '    let outPath = @list.get args 0' \
  '    let buf = @wasm_cm.buildShowcaseComponent ()' \
  '    let _ = (@fs.writeBuffer outPath buf) |> catch | IoError { message } -> @io.eprintln message' \
  '    @io.println "CM_EMITTED"' \
  '  else ()' \
  > "$TMP_DIR/cm_gen/main.tky"
for sub in pkg syntax json ui_plan types mir codegen_wasm wasm_cm; do
  ln -s "$REPO_ROOT/compiler/$sub" "$TMP_DIR/cm_gen/compiler/$sub"
done
TKY_STD_DIR="$REPO_ROOT/std" TKY_RT_INCLUDE_DIR="$RT_INC" TKY_RT_LIB_PATH="$RT_LIB" \
  "$TKY_BIN" build --no-cache -o "$TMP_DIR/cm_gen_bin" "$TMP_DIR/cm_gen"
SHOWCASE_CM="$TMP_DIR/showcase.component.wasm"
"$TMP_DIR/cm_gen_bin" "$SHOWCASE_CM"

R_ADD=$("$WT_BIN" --component "$SHOWCASE_CM" --invoke 'add-ints(17, 25)' --print-stats 2>"$TMP_DIR/e2e4.stats")
test "$R_ADD" = "42"
grep -q "live_allocations=0" "$TMP_DIR/e2e4.stats"
R_GREET=$("$WT_BIN" --component "$SHOWCASE_CM" --invoke 'greet("Tsukuyomi")')
test "$R_GREET" = '"Hello, Tsukuyomi!"'
R_PT=$("$WT_BIN" --component "$SHOWCASE_CM" --invoke 'translate-point({x: 10, y: 20}, 5, -3)')
test "$R_PT" = "{x: 15, y: 17}"
R_DIV_OK=$("$WT_BIN" --component "$SHOWCASE_CM" --invoke 'safe-divide(42, 6)')
test "$R_DIV_OK" = "ok(7)"
R_DIV_ZERO=$("$WT_BIN" --component "$SHOWCASE_CM" --invoke 'safe-divide(42, 0)')
test "$R_DIV_ZERO" = "err(div-by-zero)"
R_DIV_NEG=$("$WT_BIN" --component "$SHOWCASE_CM" --invoke 'safe-divide(-10, 2)')
test "$R_DIV_NEG" = 'err(negative-input("negative dividend"))'
R_NOW=$("$WT_BIN" --component "$SHOWCASE_CM" --invoke 'monotonic-now()')
test "$R_NOW" -ge 0
echo "E2E 4 results: add=$R_ADD greet=$R_GREET pt=$R_PT div=$R_DIV_OK|$R_DIV_ZERO|$R_DIV_NEG now=$R_NOW"
echo "[E2E 4 OK]"

echo "=== E2E 5: Symmetric Effect.provide + cached in-process demo + zero symbol leakage ==="
TKY_STD_DIR="$REPO_ROOT/std" TKY_RT_INCLUDE_DIR="$RT_INC" TKY_RT_LIB_PATH="$RT_LIB" \
  TKY_WT_PURE_PLUGIN_WASM="$PURE_WASM" TKY_WT_EVIL_PLUGIN_WASM="$EVIL_WASM" \
  "$TKY_BIN" test "$DEMO_DIR"
TKY_STD_DIR="$REPO_ROOT/std" TKY_RT_INCLUDE_DIR="$RT_INC" TKY_RT_LIB_PATH="$RT_LIB" \
  "$TKY_BIN" build --no-cache -o "$TMP_DIR/demo_bin" "$DEMO_DIR"
"$TMP_DIR/demo_bin" "$PURE_WASM" "$EVIL_WASM" "$ASYNC_WASM" "$SHOWCASE_CM"

mkdir -p "$TMP_DIR/host_only/compiler"
cp "$DEMO_DIR/minimal_host_only_app/tky.mod" "$DEMO_DIR/minimal_host_only_app/tky.pkg" "$DEMO_DIR/minimal_host_only_app/main.tky" "$TMP_DIR/host_only/"
ln -s "$REPO_ROOT/compiler/wasm_runner" "$TMP_DIR/host_only/compiler/wasm_runner"
ln -s "$REPO_ROOT/compiler/wasm_runner_host" "$TMP_DIR/host_only/compiler/wasm_runner_host"
TKY_STD_DIR="$REPO_ROOT/std" TKY_RT_INCLUDE_DIR="$RT_INC" TKY_RT_LIB_PATH="$RT_LIB" \
  "$TKY_BIN" build --no-cache -o "$TMP_DIR/host_only_bin" "$TMP_DIR/host_only"
HOST_ONLY_OUT=$("$TMP_DIR/host_only_bin")
echo "host_only stdout: $HOST_ONLY_OUT"
test "$HOST_ONLY_OUT" = "HOST_ONLY=host_unavailable"
LEAK_HOST=$(nm "$TMP_DIR/host_only_bin" | grep -c "tky_wasmtime_" || true)
test "$LEAK_HOST" -eq 0
TKY_STD_DIR="$REPO_ROOT/std" "$TKY_BIN" build --target wasm --no-cache "$TMP_DIR/host_only"
echo "host_only wasm built cleanly with zero native FFI"

cp -R "$REPO_ROOT/examples/parallel_demo" "$TMP_DIR/parallel_demo"
TKY_STD_DIR="$REPO_ROOT/std" TKY_RT_INCLUDE_DIR="$RT_INC" TKY_RT_LIB_PATH="$RT_LIB" \
  "$TKY_BIN" build --no-cache -o "$TMP_DIR/parallel_demo_bin" "$TMP_DIR/parallel_demo"
LEAK_PARALLEL=$(nm "$TMP_DIR/parallel_demo_bin" | grep -c "tky_wasmtime_" || true)
test "$LEAK_PARALLEL" -eq 0
echo "tky_wasmtime_ symbol counts: host_only=$LEAK_HOST parallel_demo=$LEAK_PARALLEL"
echo "[E2E 5 OK]"
echo "[ALL 5 WASMTIME BRIDGE E2ES PASSED]"
