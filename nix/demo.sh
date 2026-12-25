#!/usr/bin/env bash
# Build and run one demo in the checkout, using the selected dependency shell.
set -euo pipefail
lang=$1
case "$lang" in
  advanced) project=examples/advanced_demo ;;
  ibex) project=examples/ibex_sideload_demo ;;
  go) project=examples/foreign_go_demo/go_fixtures ;;
  kotlin) project=examples/foreign_swift_kotlin_demo/kotlin_demo ;;
  swift) project=examples/foreign_swift_kotlin_demo/swift_demo ;;
  *) echo "Unknown demo: $lang" >&2; exit 2 ;;
esac
dest="$PWD/_build/demos/$lang"
adapters="$dest/adapters"
if [[ $lang == swift || $lang == kotlin || $lang == go ]]; then
  bash nix/demo-bindings.sh "$lang" "$PWD/$project" "$adapters"
fi
bash nix/demo-link.sh "$lang" "$PWD/$project" "$adapters" "$dest"
"$dest/bin/demo"
