#!/usr/bin/env bash
# Run the same adapter and link steps as the flake against a workspace compiler.
set -euo pipefail
lang=$1
export TKY_REPO_ROOT="$PWD/toolchain" TKY_BIN="$PWD/toolchain/_build/bin/tky"
case "$lang" in
  go) project="$PWD/toolchain/tests/foreign_go_demo/go_fixtures" ;;
  swift)
    project="$PWD/toolchain/tests/foreign_swift_kotlin_demo/swift_demo"
    export TKY_SWIFT_LIB_DIR="${TKY_SWIFT_LIB_DIR:-$(dirname "$(xcrun --find swiftc)")/../lib/swift/macosx}"
    ;;
  kotlin)
    project="$PWD/toolchain/tests/foreign_swift_kotlin_demo/kotlin_demo"
    export KOTLIN_LIB="${KOTLIN_LIB:-$(dirname "$(dirname "$(readlink -f "$(command -v kotlinc)")")")/lib}"
    ;;
  *) exit 2 ;;
esac
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT
bash nix/demo-bindings.sh "$lang" "$project" "$work/bindings"
bash nix/demo-link.sh "$lang" "$project" "$work/bindings" "$work/result"
"$work/result/bin/demo"
