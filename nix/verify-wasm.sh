#!/usr/bin/env bash
# Validate the actual module that will be installed. A guest error or a leak
# must fail the build even when a different module layout would hide it.
set -euo pipefail
module=$1
project=$2
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

wasm-tools validate "$module"
wasm-tools component wit "$module" > "$work/world.wit"
grep -Fq 'export wasi:cli/run@0.2.0' "$work/world.wit"
wasm-tools print "$module" | awk '/\(import "tky_host"/ { bad=1 } /canon resource.drop/ { drops++ } END { exit (bad || !drops) }'

mkdir -p "$work/bridge/lib" "$work/bridge/include"
cp -L "$TKY_RT_LIB_PATH" "$work/bridge/lib/libtky_rt.a"
cp -L "$TKY_RT_INCLUDE_DIR"/* "$work/bridge/include/"
emit() {
  wasmtime run -W component-model=y,tail-call=y,simd=y,max-memory-size=4294967296,max-wasm-stack=16777216,async-stack-size=33554432 \
    --dir "$work/bridge::/bridge" --dir "$project::/project" --dir "$work::/out" --dir "$TKY_STD_DIR::/std" \
    --env TKY_STD_DIR=/std --env "TKY_TRIPLE=$TKY_TRIPLE" \
    --env TKY_RT_INCLUDE_DIR=/bridge/include --env TKY_RT_LIB_PATH=/bridge/lib/libtky_rt.a \
    "$module" emit-c "$@"
}
export TKY_TRIPLE=aarch64-unknown-linux-gnu
emit /project /out/out.c
test -s "$work/out.c"

# The guest must be able to describe a link without running the host compiler
# or probing the host OS. Exercise both target sources and a path with spaces.
check_args() {
  local args="$work/$1.args" source="$work/$1 output.c"
  shift
  emit "$@" --emit-cc-args "/out/${args##*/}" /project "/out/${source##*/}"
  cmp "$work/out.c" "$source"
  test -s "$source"
  for arg in -std=c11 -I /bridge/include "/out/${source##*/}" /bridge/lib/libtky_rt.a; do
    grep -Fxq -- "$arg" "$args"
  done
  if grep -Eq '^(-O|-o$|@)' "$args"; then exit 1; fi
}
export TKY_TRIPLE=aarch64-unknown-linux-gnu
check_args darwin --triple aarch64-apple-darwin
check_args linux
for flag in -D_GNU_SOURCE -fPIC -Wl,-z,noexecstack -ldl; do
  grep -Fxq -- "$flag" "$work/linux.args"
  if grep -Fxq -- "$flag" "$work/darwin.args"; then exit 1; fi
done
test "$(grep -Fxc -- -fuse-ld=mold "$work/linux.args")" = 1
if grep -Fq -- -fuse-ld= "$work/darwin.args"; then exit 1; fi
