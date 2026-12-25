#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../../toolchain" && pwd)"
export TKY_STD_DIR="$ROOT_DIR/std"
TKY_BIN="${ROOT_DIR}/_build/bin/tky"
LIB_TKY_RT="${ROOT_DIR}/target/release/libtky_rt.a"
LIB_LAYOUT="${ROOT_DIR}/crates/tky-ui-layout-bridge/target/release/libtky_ui_layout_bridge.a"
RT_INC="${ROOT_DIR}/crates/tky-runtime/csrc"
JNI_BRIDGE_INC="${ROOT_DIR}/bridges/kotlin/csrc"
JNI_BRIDGE_C="${ROOT_DIR}/bridges/kotlin/csrc/tky_jni_bridge.c"
BRIDGE_KT_DIR="${ROOT_DIR}/bridges/kotlin/src"
NIX_BIN="/nix/var/nix/profiles/default/bin/nix"

ANDROID_WS="${SCRIPT_DIR}/build/android_ws"
ANDROID_OUT="${SCRIPT_DIR}/build/mobile/android"
IOS_WS="${SCRIPT_DIR}/build/ios_ws"
IOS_APP="${SCRIPT_DIR}/build/mobile/ios-simulator/Pokedex.app"

if [[ ! -f "${LIB_TKY_RT}" || ! -f "${LIB_LAYOUT}" ]]; then
  echo "ERROR: prebuilt runtime or layout bridge missing" >&2
  exit 1
fi

rm -rf "${ANDROID_WS}" "${ANDROID_OUT}" "${IOS_WS}" "${IOS_APP}"
mkdir -p "${ANDROID_WS}" "${ANDROID_OUT}/classes" "${IOS_WS}" "${IOS_APP}"

# --- Target 3a: Android Kotlin/JNI + Signed JAR ---
ln -s "${SCRIPT_DIR}/domain" "${ANDROID_WS}/domain"
ln -s "${SCRIPT_DIR}/ui" "${ANDROID_WS}/ui"
cp "${SCRIPT_DIR}/mobile/android_tky.mod" "${ANDROID_WS}/tky.mod"
cp "${SCRIPT_DIR}/mobile/android_tky.pkg" "${ANDROID_WS}/tky.pkg"
cp "${SCRIPT_DIR}/mobile/android_main.tky" "${ANDROID_WS}/main.tky"

"${TKY_BIN}" build --emit-header "${ANDROID_WS}"

ANDROID_C_BUILD="${ANDROID_WS}/_build/c"
"${NIX_BIN}" shell nixpkgs#jdk nixpkgs#kotlin --command bash -euo pipefail -c '
  ANDROID_OUT="$1"
  ANDROID_C_BUILD="$2"
  RT_INC="$3"
  JNI_BRIDGE_INC="$4"
  JNI_BRIDGE_C="$5"
  JNI_OPS_C="$6"
  BRIDGE_KT_DIR="$7"
  MAIN_KT="$8"
  LIB_LAYOUT="$9"
  LIB_TKY_RT="${10}"
  shift 10

  JDK_HOME="$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")"
  KOTLIN_LIB="$(dirname "$(dirname "$(readlink -f "$(command -v kotlinc)")")")/lib"
  OS="$(uname -s)"
  if [[ "$OS" == "Darwin" ]]; then
    JNI_OS_INC="$JDK_HOME/include/darwin"
    SHARED_EXT="dylib"
    SHARED_FLAGS=(-dynamiclib -Wl,-install_name,@rpath/libtky_pokedex_android.dylib)
    CC="${CC:-/usr/bin/clang}"
  else
    JNI_OS_INC="$JDK_HOME/include/linux"
    SHARED_EXT="so"
    SHARED_FLAGS=(-shared -fPIC)
    CC="${CC:-clang}"
  fi

  OUT_LIB="$ANDROID_OUT/libtky_pokedex_android.$SHARED_EXT"
  "$CC" -std=c11 -O2 -Wall -Wextra -Werror \
    -I"$RT_INC" \
    -I"$JNI_BRIDGE_INC" \
    -I"$ANDROID_C_BUILD" \
    -I"$JDK_HOME/include" \
    -I"$JNI_OS_INC" \
    "${SHARED_FLAGS[@]}" \
    -o "$OUT_LIB" \
    "$JNI_BRIDGE_C" \
    "$JNI_OPS_C" \
    "$ANDROID_C_BUILD/libpokedex_app.a" \
    "$LIB_LAYOUT" \
    "$LIB_TKY_RT" \
    -lpthread

  kotlinc \
    "$BRIDGE_KT_DIR/TkyKotlinBridge.kt" \
    "$BRIDGE_KT_DIR/TkyAndroidViewHost.kt" \
    "$MAIN_KT" \
    -d "$ANDROID_OUT/classes"

  JAR_PATH="$ANDROID_OUT/pokedex-android.jar"
  KEYSTORE_PATH="$ANDROID_OUT/pokedex-debug.keystore"
  jar cfe "$JAR_PATH" dev.tsukuyomi.pokedex.PokedexAndroidMainKt -C "$ANDROID_OUT/classes" .

  keytool -genkeypair \
    -alias pokedex-debug \
    -keyalg RSA \
    -keysize 2048 \
    -validity 365 \
    -keystore "$KEYSTORE_PATH" \
    -storepass androiddebug \
    -keypass androiddebug \
    -dname "CN=Tsukuyomi Pokedex, OU=Examples, O=Tsukuyomi, C=JP" \
    >/dev/null 2>&1

  jarsigner \
    -keystore "$KEYSTORE_PATH" \
    -storepass androiddebug \
    -keypass androiddebug \
    "$JAR_PATH" \
    pokedex-debug

  jarsigner -verify -keystore "$KEYSTORE_PATH" "$JAR_PATH"
  echo "JARSIGNER_ANDROID=OK ($JAR_PATH)"

  OUTPUT="$(java \
    -Djava.library.path="$ANDROID_OUT" \
    -cp "$JAR_PATH:$KOTLIN_LIB/kotlin-stdlib.jar" \
    dev.tsukuyomi.pokedex.PokedexAndroidMainKt "$@")"
  echo "$OUTPUT"
  echo "$OUTPUT" | grep -qx "KOTLIN_E2E_LIVE_ALLOCATIONS=0"
' _ \
  "${ANDROID_OUT}" \
  "${ANDROID_C_BUILD}" \
  "${RT_INC}" \
  "${JNI_BRIDGE_INC}" \
  "${JNI_BRIDGE_C}" \
  "${SCRIPT_DIR}/mobile/pokedex_android_jni.c" \
  "${BRIDGE_KT_DIR}" \
  "${SCRIPT_DIR}/mobile/PokedexAndroidMain.kt" \
  "${LIB_LAYOUT}" \
  "${LIB_TKY_RT}" \
  "$@"

# --- Target 3b: iOS UIKit Safe-Area Command Host + codesigned ios-simulator .app ---
ln -s "${SCRIPT_DIR}/domain" "${IOS_WS}/domain"
ln -s "${SCRIPT_DIR}/ui" "${IOS_WS}/ui"
cp "${SCRIPT_DIR}/mobile/ios_tky.mod" "${IOS_WS}/tky.mod"
cp "${SCRIPT_DIR}/mobile/ios_tky.pkg" "${IOS_WS}/tky.pkg"
cp "${SCRIPT_DIR}/mobile/ios_main.tky" "${IOS_WS}/main.tky"

"${TKY_BIN}" build "${IOS_WS}" -o "${IOS_APP}/Pokedex"
cp "${SCRIPT_DIR}/mobile/ios_Info.plist" "${IOS_APP}/Info.plist"

/usr/bin/codesign --force --sign - "${IOS_APP}"
/usr/bin/codesign --verify --deep --strict "${IOS_APP}"
echo "CODESIGN_IOS_SIMULATOR=OK (${IOS_APP})"

"${IOS_APP}/Pokedex" "$@"
