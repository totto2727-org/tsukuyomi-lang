#!/usr/bin/env bash
# Shared by the flake and the local compiler integration tests.
set -euo pipefail
lang=$1
project=$2
adapters=$3
dest=$4
: "${TKY_BIN:?}" "${TKY_NATIVE_LIB_DIR:?}"
mkdir -p "$dest/bin"
case "$lang" in
  swift)
    export TKY_NATIVE_LIBS="$TKY_NATIVE_LIB_DIR/tky_swift_bridge.o:$adapters/glue.o:$adapters/swift.o"
    : "${TKY_SWIFT_LIB_DIR:?}"
    ;;
  kotlin)
    export TKY_NATIVE_LIBS="$TKY_NATIVE_LIB_DIR/tky_jni_bridge.o:$adapters/glue.o"
    case "$(uname -s)" in Darwin) suffix=dylib ;; Linux) suffix=so ;; *) exit 2 ;; esac
    mkdir -p "$dest/lib"
    "$TKY_BIN" build "$project" -o "$dest/lib/libtky_kotlin_demo.$suffix"
    printf '#!%s\nexec "%s/bin/java" "-Djava.library.path=%s/lib" -cp "%s/bridge.jar:%s/kotlin-stdlib.jar" dev.tsukuyomi.generated.Kotlin_demoBridge "$@"\n' \
      "$BASH" "$JAVA_HOME" "$dest" "$adapters" "$KOTLIN_LIB" > "$dest/bin/demo"
    chmod +x "$dest/bin/demo"
    exit 0
    ;;
  go)
    export TKY_NATIVE_LIBS="$TKY_NATIVE_LIB_DIR/tky_go_bridge.o:$adapters/glue.o:$adapters/adapters.o:$adapters/libtky_go_bridge.a"
    ;;
  advanced|ibex) unset TKY_NATIVE_LIBS ;;
  *) echo "Unknown demo $lang" >&2; exit 2 ;;
esac
"$TKY_BIN" build "$project" -o "$dest/bin/demo"
