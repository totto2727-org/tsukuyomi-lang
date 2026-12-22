#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build/swift_e2e"
LIB_TKY_RT="${TKY_RT_LIB_PATH:-${ROOT_DIR}/target/release/libtky_rt.a}"
RT_INCLUDE="${ROOT_DIR}/crates/tky-runtime/csrc"
BRIDGE_INCLUDE="${ROOT_DIR}/bridges/swift/include"
BRIDGE_C="${ROOT_DIR}/bridges/swift/csrc/tky_swift_bridge.c"
BRIDGE_SWIFT="${ROOT_DIR}/bridges/swift/src/TkySwiftBridge.swift"
APPKIT_SWIFT="${ROOT_DIR}/bridges/swift/src/TkyAppKitHost.swift"
HARNESS_H="${SCRIPT_DIR}/swift_e2e/tky_swift_e2e_harness.h"
HARNESS_C="${SCRIPT_DIR}/swift_e2e/tky_swift_e2e_harness.c"
E2E_SWIFT="${SCRIPT_DIR}/swift_e2e/SwiftE2E.swift"

if [[ ! -f "${LIB_TKY_RT}" ]]; then
    echo "ERROR: prebuilt runtime not found at ${LIB_TKY_RT}" >&2
    exit 1
fi

rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}"

/usr/bin/clang -std=c11 -O2 -Wall -Wextra -Werror \
    -I"${RT_INCLUDE}" \
    -I"${BRIDGE_INCLUDE}" \
    -c "${BRIDGE_C}" \
    -o "${BUILD_DIR}/tky_swift_bridge.o"

/usr/bin/clang -std=c11 -O2 -Wall -Wextra -Werror \
    -I"${RT_INCLUDE}" \
    -I"${BRIDGE_INCLUDE}" \
    -I"${SCRIPT_DIR}/swift_e2e" \
    -c "${HARNESS_C}" \
    -o "${BUILD_DIR}/tky_swift_e2e_harness.o"

/usr/bin/swiftc -swift-version 6 -O \
    -import-objc-header "${HARNESS_H}" \
    -I"${RT_INCLUDE}" \
    -I"${BRIDGE_INCLUDE}" \
    -I"${SCRIPT_DIR}/swift_e2e" \
    "${BRIDGE_SWIFT}" \
    "${APPKIT_SWIFT}" \
    "${E2E_SWIFT}" \
    "${BUILD_DIR}/tky_swift_bridge.o" \
    "${BUILD_DIR}/tky_swift_e2e_harness.o" \
    "${LIB_TKY_RT}" \
    -framework AppKit \
    -framework Foundation \
    -lpthread \
    -o "${BUILD_DIR}/swift_e2e.out"

"${BUILD_DIR}/swift_e2e.out" "${ROOT_DIR}/bridges/ownership/plan.json"
