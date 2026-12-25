#!/usr/bin/env bash
# Link Stage A using the argument array emitted by the guest.
set -euo pipefail
seed=$1
triple=$2
digest=c3dfe180ae417eb089e77c20973ef6bf57468d91177db74906fd5dbcc597dced
printf '%s  %s\n' "$digest" "$seed" | sha256sum -c -
wasm-tools validate "$seed"
# The bridge bundle uses absolute symlinks outside its own preopen.
mkdir -p "$stage_dir/bridge"/{lib,include}
cp -L "$TKY_NATIVE_LIB_DIR"/* "$stage_dir/bridge/lib/"
cp -L "$TKY_RT_INCLUDE_DIR"/* "$stage_dir/bridge/include/"
wasmtime run -W component-model=y,tail-call=y,simd=y,max-memory-size=4294967296,max-wasm-stack=16777216,async-stack-size=33554432 \
  --dir "$PWD::/src" --dir "$stage_dir/bridge::/bridge" --dir "$stage_dir/bin::/out" \
  --env TKY_STD_DIR=/src/std --env TKY_REPO_ROOT=/src --env "TKY_TRIPLE=$triple" \
  --env TKY_NATIVE_LIB_DIR=/bridge/lib --env TKY_RT_INCLUDE_DIR=/bridge/include \
  --env TKY_RT_LIB_PATH=/bridge/lib/libtky_rt.a \
  "$seed" emit-c --triple "$triple" --emit-cc-args /out/cc.args /src/cmd/tky /out/compiler.c
test -s "$stage_dir/bin/compiler.c"
args=()
while IFS= read -r arg || [[ -n "$arg" ]]; do
  case "$arg" in
    /out/compiler.c) arg="$stage_dir/bin/compiler.c" ;;
    /bridge/*) arg="$stage_dir/bridge/${arg#/bridge/}" ;;
    /src/*) arg="$PWD/${arg#/src/}" ;;
    @*|-o*|-O*|/*|'') echo "Unexpected compiler argument: $arg" >&2; exit 1 ;;
  esac
  args+=("$arg")
done < "$stage_dir/bin/cc.args"
clang -O0 "${args[@]}" -o "$stage_dir/bin/tky"
rm "$stage_dir/bin/compiler.c" "$stage_dir/bin/cc.args"
