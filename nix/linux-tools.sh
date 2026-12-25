#!/usr/bin/env bash
set -euo pipefail

# A source archive starts in toolchain/, while a checkout includes its parent.
if [[ -f toolchain/tky.mod ]]; then cd toolchain; fi

# Linux sandboxes lack the FHS paths used by the native CLI, the tkyx
# cache ownership check and test fixtures. Keep absolute paths, resolving
# only the known commands from the build inputs (including shell snippets).
tools=(cat chmod cp echo env find id ln mkdir mktemp mv pwd rm rmdir sh sleep test true wc)
files=(compiler/tkyx/{cache,runner}.tky compiler/wasm_release/wasm_release.tky
       compiler/cli_driver/{build_exec,check_exec}.tky compiler/coverage/analyze.tky)
if [[ ${1:-} == tests ]]; then
  tools+=(ar cc clang gzip tar unzip)
  mapfile -d '' -t files < <(find compiler std -name '*.tky' -print0)
fi
edits=()
for tool in "${tools[@]}"; do
  path=$(type -P "$tool")
  edits+=(-e "s|([\" (])(/usr)?/bin/$tool([\" ])|\\1$path\\3|g")
done
sed -E -i "${edits[@]}" "${files[@]}"
