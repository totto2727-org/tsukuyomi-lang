# Bootstrapping Tsukuyomi (`tky`) from Cold Source

Tsukuyomi is a **100% self-hosted compiler** written in `.tky` (`compiler/*` + `cmd/tky/`).
All 10 Stage 0 Rust compiler crates (`tky-pkg`, `tky-syntax`, `tky-types`, `tky-prove`, `tky-mir`, `tky-codegen-c`, `tky-codegen-cranelift`, `tky-codegen-wasm`, `tky-lsp`, `tky-cli`) have been removed from `HEAD`.

## Frozen Stage 0 Bootstrap Anchor

The last commit containing the Rust Stage 0 bootstrap compiler lives purely in git history:

- **Git tag**: `stage0-rust-bootstrap`
- **Commit SHA**: `7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3`

Only 3 minimal native/bridge crates remain in `crates/` on `HEAD`:

- `crates/tky-runtime`: C11 + `aarch64`/`x86_64` assembly M:N stackful fiber runtime (`libtky_rt.a`)
- `crates/tky-cranelift-bridge`: Standalone Cranelift MIR-JSON -> `.o` emitter (`tky-cranelift-emit` + `libtky_cranelift_bridge.a`)
- `crates/tky-ibex-bridge`: Optional `expo/ibex` staticlib (`libtky_ibex.a`) for Node-free `foreign ts` native sideloading

## One-Line Cold Bootstrap

```sh
./scripts/bootstrap.sh
```

This script performs a complete, self-verifying cold bootstrap from git history:

1. Builds `crates/tky-runtime` (`target/release/libtky_rt.a`), `crates/tky-cranelift-bridge` (`target/release/tky-cranelift-emit`), and `crates/tky-ibex-bridge` (`libtky_ibex.a` if absent).
2. Materializes `7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3` (`stage0-rust-bootstrap`) in a clean temporary detached `git worktree`, builds Stage 0 `tky`, compiles `HEAD` (`.`) into **Stage 1** (`_build/bootstrap/tky_stage1`), and immediately deletes the temporary Stage 0 worktree.
3. Uses **Stage 1** to emit `_build/bootstrap/stage2.c` and compile **Stage 2** (`_build/bin/tky`), then uses **Stage 2** to emit `_build/bootstrap/stage3.c`, asserting **byte-for-byte SHA-256 fixed-point equality** (`stage2.c == stage3.c`).
4. Runs `_build/bin/tky build --target wasm .` to verify single-file self-compilation of the entire `.tky` compiler to `_build/wasm/tsukuyomi.wasm`.

## Manual Detached-Worktree Bootstrap

If you want to run each stage manually:

```sh
# 1. Build native runtime & Cranelift bridge on HEAD
cargo build --release --workspace
cp target/release/build/tky-runtime-*/out/libtky_rt.a target/release/libtky_rt.a

# 2. Materialize Stage 0 from git history into a temporary detached worktree
STAGE0_WT="$(mktemp -d)"
git worktree add --detach "$STAGE0_WT" 7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3
(cd "$STAGE0_WT" && cargo build --release -p tky-cli)

# 3. Compile HEAD with Stage 0 -> Stage 1, then remove the Stage 0 worktree
mkdir -p _build/bootstrap _build/bin
TKY_RT_INCLUDE_DIR="$PWD/crates/tky-runtime/csrc" \
TKY_RT_LIB_PATH="$PWD/target/release/libtky_rt.a" \
TKY_STD_DIR="$PWD/std" \
  "$STAGE0_WT/target/release/tky" build .
cp _build/tsukuyomi _build/bootstrap/tky_stage1
git worktree remove --force "$STAGE0_WT"

# 4. Stage 1 -> Stage 2 -> Stage 3 fixed point
./_build/bootstrap/tky_stage1 emit-c . _build/bootstrap/stage2.c
./_build/bootstrap/tky_stage1 build . -o _build/bin/tky
./_build/bin/tky emit-c . _build/bootstrap/stage3.c
cmp -s _build/bootstrap/stage2.c _build/bootstrap/stage3.c

# 5. Self-compile the compiler to single-file Wasm
./_build/bin/tky build --target wasm .
```
