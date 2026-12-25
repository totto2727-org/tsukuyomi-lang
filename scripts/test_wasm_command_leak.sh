#!/bin/sh
# Exercise the guest RC failure path in a statistics-enabled Command.
# Usage: scripts/test_wasm_command_leak.sh compiler.wasm [guest arguments...]
set -eu
component=${1:?expected a statistics-enabled WASI Command}
shift
if [ "$#" -eq 0 ]; then set -- --help; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM

run_command() {
  wasmtime run -W component-model=y,tail-call=y,simd=y,max-memory-size=4294967296 "$@"
}

# Require a successful control with the same input before injecting the leak.
run_command "$component" "$@" > /dev/null
wasm-tools print "$component" -o "$tmp/control.wat"
# The shared prelude is the first core module. Resolve both exports in that
# module, since Binaryen can renumber functions. Drop just the returned pointer,
# leaving a single real RC object live when the adapter count is sampled.
LC_ALL=C awk '
  /^  \(core module / { module++ }
  module == 1 && $1 == "(export" && $3 == "(func" {
    if ($2 == "\"allocObj\"") alloc = $4 + 0
    if ($2 == "\"adapterAllocations\"") sample = $4 + 0
  }
  module == 1 && $1 == "(func" && $2 == "(;" sample ";)" && length(alloc) {
    if ($NF != "i64)") exit 2
    inject = 1
  }
  inject && $1 != "(func" && $1 != "(local" {
    print "      i32.const 24"
    print "      i32.const 8"
    print "      i32.const 1"
    print "      i32.const 0"
    print "      call " alloc
    print "      drop"
    inject = 0
    count++
  }
  { print }
  END { if (count != 1) exit 1 }
' "$tmp/control.wat" > "$tmp/leak.wat" || {
  echo "Cannot locate the shared prelude allocation and statistics functions" >&2
  exit 1
}
wasm-tools parse "$tmp/leak.wat" -o "$tmp/leak.wasm"
wasm-tools validate "$tmp/leak.wasm"
if run_command "$tmp/leak.wasm" "$@" > /dev/null 2>"$tmp/stderr"; then
  echo "Command succeeded with an outstanding RC allocation" >&2
  exit 1
fi
grep -Fx 'PERCEUS RC LEAK live_allocations=1' "$tmp/stderr" || {
  cat "$tmp/stderr" >&2
  exit 1
}
