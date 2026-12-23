#!/usr/bin/env bash
# Build the demo-specific adapters after tky has emitted their text.
# The reusable host objects and runtime come from the bridges derivation.
set -euo pipefail
lang=$1
project=$2
dest=$3
: "${TKY_BIN:?}" "${TKY_REPO_ROOT:?}" "${TKY_RT_INCLUDE_DIR:?}"
cc=${CC:-clang}
mkdir -p "$dest"
"$TKY_BIN" build --emit-bindings "$dest" "$project"
includes=(-I"$TKY_RT_INCLUDE_DIR")
case "$lang" in
  swift)
    bridge="$TKY_REPO_ROOT/bridges/swift"
    includes+=(-I"$bridge/include")
    "$cc" -std=c11 -fPIC "${includes[@]}" -c "$dest/swift/tky_swift_glue.c" -o "$dest/glue.o"
    swiftc -swift-version 6 -O -parse-as-library -emit-object -whole-module-optimization \
      "${includes[@]}" -import-objc-header "$dest/swift/tky_swift_combined.h" \
      "$bridge/src/TkySwiftBridge.swift" "$project/Sources/HostApi.swift" \
      "$dest"/swift/TkySwiftGenerated_*.swift -o "$dest/swift.o"
    ;;
  kotlin)
    bridge="$TKY_REPO_ROOT/bridges/kotlin"
    case "$(uname -s)" in Darwin) os=darwin ;; Linux) os=linux ;; *) exit 2 ;; esac
    "$cc" -std=c11 -fPIC "${includes[@]}" -I"$bridge/csrc" \
      -I"$JAVA_HOME/include" -I"$JAVA_HOME/include/$os" \
      -c "$dest/kotlin/tky_kotlin_glue.c" -o "$dest/glue.o"
    kotlinc "$bridge/src/TkyKotlinBridge.kt" "$project/src/HostApi.kt" \
      "$dest"/kotlin/*Bridge.kt -d "$dest/bridge.jar"
    ;;
  go)
    work="$dest/go_bridge"
    (cd "$work/go_unified" && CGO_ENABLED=1 GOTOOLCHAIN=local go build -buildmode=c-archive -trimpath -o "$dest/libtky_go_bridge.a" .)
    includes+=(-I"$TKY_REPO_ROOT/bridges/go/include" -I"$work/c_shim" -I"$dest")
    flags=()
    while IFS= read -r flag; do
      if [[ -n $flag ]]; then flags+=("$flag"); fi
    done < "$work/c_shim/rename_flags.txt"
    "$cc" -std=c11 -fPIC "${includes[@]}" "${flags[@]}" -c "$work/c_shim/tky_go_unified.c" -o "$dest/glue.o"
    "$cc" -std=c11 -fPIC "${includes[@]}" -c "$work/c_shim/tky_go_direct_adapters.c" -o "$dest/adapters.o"
    ;;
  *) echo "Unknown binding language $lang" >&2; exit 2 ;;
esac
