#!/usr/bin/env bash
# Run from toolchain/ inside the dependency shell. Never build the release package here.
set -euo pipefail
# Preserve the checkout-root invocation and use the dispatcher's path setup.
if [[ -f toolchain/tky.mod && -f flake.nix ]]; then exec bash scripts/dev.sh dev; fi
[[ -f tky.mod && -f ../flake.nix ]] || { echo "Run at the repository root or in toolchain/" >&2; exit 1; }
: "${TKY_NATIVE_LIB_DIR:?}" "${TKY_RT_INCLUDE_DIR:?}" "${TKY_RT_LIB_PATH:?}"
out="$PWD/_build/dev/tools"
mkdir -p _build/bin "$out"
stage_dir=$(mktemp -d "$PWD/_build/dev/next.XXXXXXXX")
export stage_dir
trap 'rm -rf "$stage_dir"' EXIT
mkdir -p "$stage_dir/bin"

# A known native compiler wins. Only a cold checkout needs the pinned guest.
initial=${TKY_BOOTSTRAP_CLI:-}
if [[ -z $initial ]]; then
  if [[ -x _build/bin/tky ]]; then
    initial="$PWD/_build/bin/tky"
  elif [[ -x ${TKY_BIN:-} ]]; then
    initial=$TKY_BIN
  elif command -v tky >/dev/null; then
    initial=$(command -v tky)
  else
    seed=${TKY_COMMAND_SEED:-}
    if [[ -z $seed ]]; then
      seed=$(nix build --no-link --no-update-lock-file --print-out-paths ..#seed)
    fi
    bash ../nix/bootstrap-command.sh "$seed" "${TKY_HOST_TRIPLE:?}"
    initial="$stage_dir/bin/tky"
  fi
fi
[[ -x $initial ]] || { echo "Missing bootstrap compiler: $initial" >&2; exit 1; }

# Stable output names let the compiler reuse complete builds as well as objects.
# Publish from a separate directory so the compiler never writes over itself.
export TKY_BIN="$initial"
"$initial" build --backend c cmd/tky -o "$out/tky"
if [[ ${1:-} == compiler-only ]]; then
  test -x "$out/tky"
  cp "$out/tky" "$stage_dir/tky"
  mv -f "$stage_dir/tky" _build/bin/tky
  exit 0
fi
export TKY_BIN="$out/tky"
"$TKY_BIN" build --backend c cmd/tkyx -o "$out/tkyx"
"$TKY_BIN" build --backend c cmd/fsl_testgen_target_tky -o "$out/fsl-testgen-target-tky"
for tool in tky tkyx fsl-testgen-target-tky; do
  test -x "$out/$tool"
  cp "$out/$tool" "$stage_dir/$tool"
done
for tool in tky tkyx fsl-testgen-target-tky; do
  mv -f "$stage_dir/$tool" "_build/bin/$tool"
done
