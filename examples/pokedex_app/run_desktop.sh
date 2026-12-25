#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../../toolchain" && pwd)"
export TKY_STD_DIR="$ROOT_DIR/std"
TKY_BIN="${ROOT_DIR}/_build/bin/tky"
BUILD_DIR="${SCRIPT_DIR}/build/desktop"
WS_DIR="${SCRIPT_DIR}/build/desktop_ws"
APP_DIR="${SCRIPT_DIR}/build/Pokedex.app"
LIB_TKY_RT="${ROOT_DIR}/target/release/libtky_rt.a"
LIB_LAYOUT="${ROOT_DIR}/crates/tky-ui-layout-bridge/target/release/libtky_ui_layout_bridge.a"
RT_INC="${ROOT_DIR}/crates/tky-runtime/csrc"
SWIFT_BRIDGE_INC="${ROOT_DIR}/bridges/swift/include"
SWIFT_BRIDGE_C="${ROOT_DIR}/bridges/swift/csrc/tky_swift_bridge.c"
SWIFT_BRIDGE_SRC="${ROOT_DIR}/bridges/swift/src/TkySwiftBridge.swift"
APPKIT_HOST_SRC="${ROOT_DIR}/bridges/swift/src/TkyAppKitHost.swift"

RUN_MODE="smoke"
PASSTHRU_ARGS=()
for arg in "$@"; do
  case "${arg}" in
    --build-only)
      RUN_MODE="build-only"
      ;;
    --gui)
      RUN_MODE="gui"
      ;;
    --smoke)
      RUN_MODE="smoke"
      ;;
    *)
      PASSTHRU_ARGS+=("${arg}")
      ;;
  esac
done

if [[ ! -f "${LIB_TKY_RT}" || ! -f "${LIB_LAYOUT}" ]]; then
  echo "ERROR: prebuilt runtime or layout bridge missing" >&2
  exit 1
fi

rm -rf "${WS_DIR}" "${BUILD_DIR}" "${APP_DIR}"
mkdir -p "${WS_DIR}" "${BUILD_DIR}" "${APP_DIR}/Contents/MacOS"

cp -R "${SCRIPT_DIR}/domain" "${WS_DIR}/domain"
cp -R "${SCRIPT_DIR}/ui" "${WS_DIR}/ui"
cp "${SCRIPT_DIR}/desktop/tky.mod" "${WS_DIR}/tky.mod"
cp "${SCRIPT_DIR}/desktop/tky.pkg" "${WS_DIR}/tky.pkg"
cp "${SCRIPT_DIR}/desktop/main.tky" "${WS_DIR}/main.tky"

"${TKY_BIN}" build --emit-header "${WS_DIR}"

C_BUILD="${WS_DIR}/_build/c"
/usr/bin/clang -std=c11 -O2 -Wall -Wextra -Werror \
  -I"${RT_INC}" \
  -I"${SWIFT_BRIDGE_INC}" \
  -c "${SWIFT_BRIDGE_C}" \
  -o "${BUILD_DIR}/tky_swift_bridge.o"

/usr/bin/clang -std=c11 -O2 -Wall -Wextra -Werror \
  -I"${RT_INC}" \
  -I"${SWIFT_BRIDGE_INC}" \
  -I"${C_BUILD}" \
  -I"${SCRIPT_DIR}/desktop" \
  -c "${SCRIPT_DIR}/desktop/pokedex_desktop_bridge.c" \
  -o "${BUILD_DIR}/pokedex_desktop_bridge.o"

if [[ "$RUN_MODE" == "smoke" ]]; then
  /usr/bin/clang -std=c11 -Wall -Wextra -Werror \
    -I"$RT_INC" -I"$SWIFT_BRIDGE_INC" \
    "$SCRIPT_DIR/desktop/session_test.c" \
    "$BUILD_DIR/pokedex_desktop_bridge.o" \
    "$C_BUILD/libpokedex_app.a" "$LIB_LAYOUT" "$LIB_TKY_RT" \
    -lpthread -o "$BUILD_DIR/session_test"
  "$BUILD_DIR/session_test"
fi

MACOS_MIN="${MACOSX_DEPLOYMENT_TARGET:-$(xcrun --show-sdk-version)}"
ARCH="$(uname -m)"

/usr/bin/swiftc -swift-version 6 -O \
  -target "${ARCH}-apple-macosx${MACOS_MIN}" \
  -import-objc-header "${SCRIPT_DIR}/desktop/pokedex_desktop_bridge.h" \
  -I"${RT_INC}" \
  -I"${SWIFT_BRIDGE_INC}" \
  -I"${C_BUILD}" \
  -I"${SCRIPT_DIR}/desktop" \
  "${SWIFT_BRIDGE_SRC}" \
  "${APPKIT_HOST_SRC}" \
  "${SCRIPT_DIR}/desktop/PokedexAppKit.swift" \
  "${BUILD_DIR}/tky_swift_bridge.o" \
  "${BUILD_DIR}/pokedex_desktop_bridge.o" \
  "${C_BUILD}/libpokedex_app.a" \
  "${LIB_LAYOUT}" \
  "${LIB_TKY_RT}" \
  -framework AppKit \
  -framework Foundation \
  -lpthread \
  -o "${APP_DIR}/Contents/MacOS/pokedex"

cp "${SCRIPT_DIR}/desktop/Info.plist" "${APP_DIR}/Contents/Info.plist"

/usr/bin/codesign --force --sign - "${APP_DIR}"
/usr/bin/codesign --verify --deep --strict "${APP_DIR}"
echo "CODESIGN_DESKTOP=OK (${APP_DIR})"

case "${RUN_MODE}" in
  build-only)
    echo "Launch GUI with: open \"${APP_DIR}\""
    ;;
  gui)
    exec "${APP_DIR}/Contents/MacOS/pokedex" ${PASSTHRU_ARGS[@]+"${PASSTHRU_ARGS[@]}"}
    ;;
  smoke)
    exec "${APP_DIR}/Contents/MacOS/pokedex" --smoke ${PASSTHRU_ARGS[@]+"${PASSTHRU_ARGS[@]}"}
    ;;
esac
