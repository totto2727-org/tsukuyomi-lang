#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
E2E_DIR="$ROOT_DIR/examples/foreign_swift_kotlin_rt_check/kotlin_e2e"
BUILD_DIR="$ROOT_DIR/examples/foreign_swift_kotlin_rt_check/build/kotlin_e2e"
RT_LIB="${TKY_RT_LIB_PATH:-$ROOT_DIR/_build/bridges/lib/libtky_rt.a}"
RT_INC="$ROOT_DIR/crates/tky-runtime/csrc"
BRIDGE_INC="$ROOT_DIR/bridges/kotlin/csrc"
BRIDGE_OBJ="${TKY_NATIVE_LIB_DIR:-$ROOT_DIR/_build/bridges/lib}/tky_jni_bridge.o"
BRIDGE_KT_DIR="$ROOT_DIR/bridges/kotlin/src"
OPS_C="$E2E_DIR/tky_kotlin_e2e_ops.c"
MAIN_KT="$E2E_DIR/KotlinE2EMain.kt"
NIX_BIN="/nix/var/nix/profiles/default/bin/nix"

if [[ ! -f "$RT_LIB" ]]; then
  echo "missing prebuilt runtime archive: $RT_LIB" >&2
  exit 1
fi

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/classes"

toolchain=(bash)
if ! command -v kotlinc >/dev/null || ! command -v javac >/dev/null; then
  toolchain=("$NIX_BIN" shell nixpkgs#jdk nixpkgs#kotlin --command bash)
fi
"${toolchain[@]}" -euo pipefail -c '
  ROOT_DIR="$1"
  BUILD_DIR="$2"
  RT_LIB="$3"
  RT_INC="$4"
  BRIDGE_INC="$5"
  BRIDGE_OBJ="$6"
  BRIDGE_KT_DIR="$7"
  OPS_C="$8"
  MAIN_KT="$9"

  JDK_HOME="${JAVA_HOME:-$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")}"
  KOTLIN_LIB="$(dirname "$(dirname "$(readlink -f "$(command -v kotlinc)")")")/lib"
  OS="$(uname -s)"

  if [[ "$OS" == "Darwin" ]]; then
    JNI_OS_INC="$JDK_HOME/include/darwin"
    SHARED_EXT="dylib"
    SHARED_FLAGS=(-dynamiclib -Wl,-install_name,@rpath/libtky_kotlin_e2e.dylib)
    CC="${CC:-/usr/bin/clang}"
  else
    JNI_OS_INC="$JDK_HOME/include/linux"
    SHARED_EXT="so"
    SHARED_FLAGS=(-shared -fPIC)
    CC="${CC:-clang}"
  fi

  OUT_LIB="$BUILD_DIR/libtky_kotlin_e2e.$SHARED_EXT"

  "$CC" -std=c11 -O2 -Wall -Wextra -Werror \
    -I"$RT_INC" \
    -I"$BRIDGE_INC" \
    -I"$JDK_HOME/include" \
    -I"$JNI_OS_INC" \
    "${SHARED_FLAGS[@]}" \
    -o "$OUT_LIB" \
    "$BRIDGE_OBJ" \
    "$OPS_C" \
    "$RT_LIB" \
    -lpthread

  kotlinc \
    "$BRIDGE_KT_DIR/TkyKotlinBridge.kt" \
    "$BRIDGE_KT_DIR/TkyAndroidViewHost.kt" \
    "$MAIN_KT" \
    -d "$BUILD_DIR/classes"

  OUTPUT="$(java \
    -Djava.library.path="$BUILD_DIR" \
    -cp "$BUILD_DIR/classes:$KOTLIN_LIB/kotlin-stdlib.jar" \
    dev.tsukuyomi.e2e.KotlinE2EMainKt)"
  echo "$OUTPUT"
  echo "$OUTPUT" | grep -qx "KOTLIN_E2E_LIVE_ALLOCATIONS=0"
' _ \
  "$ROOT_DIR" \
  "$BUILD_DIR" \
  "$RT_LIB" \
  "$RT_INC" \
  "$BRIDGE_INC" \
  "$BRIDGE_OBJ" \
  "$BRIDGE_KT_DIR" \
  "$OPS_C" \
  "$MAIN_KT"
