#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../../toolchain" && pwd)"
export TKY_STD_DIR="$ROOT_DIR/std"
TKY_BIN="${ROOT_DIR}/_build/bin/tky"
TUI_WS="${SCRIPT_DIR}/build/tui_ws"
TUI_OUT="${SCRIPT_DIR}/build/tui"

rm -rf "${TUI_WS}" "${TUI_OUT}"
mkdir -p "${TUI_WS}" "${TUI_OUT}"

ln -s "${SCRIPT_DIR}/domain" "${TUI_WS}/domain"
ln -s "${SCRIPT_DIR}/ui" "${TUI_WS}/ui"
cp "${SCRIPT_DIR}/tui/tky.mod" "${TUI_WS}/tky.mod"
cp "${SCRIPT_DIR}/tui/tky.pkg" "${TUI_WS}/tky.pkg"
cp "${SCRIPT_DIR}/tui/main.tky" "${TUI_WS}/main.tky"

"${TKY_BIN}" build "${TUI_WS}" -o "${TUI_OUT}/pokedex_tui"
"${TUI_OUT}/pokedex_tui" "$@"
