# Bootstrapping Tsukuyomi (`tky`) from Cold Source

Tsukuyomi is a **100% self-hosted compiler** written in `.tky` (`compiler/*` + `cmd/*`).
All 10 Stage 0 Rust compiler crates (`tky-pkg`, `tky-syntax`, `tky-types`, `tky-prove`, `tky-mir`, `tky-codegen-c`, `tky-codegen-cranelift`, `tky-codegen-wasm`, `tky-lsp`, `tky-cli`) have been removed from `HEAD`.

## Cold Git Bootstrap Chain

Cold bootstrapping walks the Git history chain from the frozen Rust Stage 0 anchor through the self-hosting cutover and language bridge commits to `HEAD`:

1. **`7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3`** (`stage0Sha` / `stage0-rust-bootstrap`): Frozen Rust Stage 0 bootstrap compiler.
2. **`558b8b520f87bbbb11145e7ad5ac245514b079bb`** (`stage2Sha` / `stage2-selfhost-cutover`): First 100% self-hosted `.tky` compiler (legacy `Vec`/`Buf`/1-arg `Map`).
3. **`03dc2d470e061dacec483566bf6817883e9854aa`** (`bridgeSha`): Collection bridge adding immutable-by-default `Array`/`Map k v`/`Set` with Perceus `rc == 1` COW in-place reuse and `MutableArray`/`MutableMap`/`MutableSet`/`MutableBuffer`.
4. **`3723b1dd7c2017ddf3561557fb22d612dbce7a3e`** (`schemaBridgeSha`): Schema and build cache bridge adding generic records, `deriving (Schema)`, content-hashed incremental caching (`_build/cache/`), and `std/{json,nullable,nullish}` without generic `record Schema a`.
5. **`eeeb2c95b11d61b77fcb6b608b115eae3b3c08a0`** (`langBridgeSha`): Language-core integration bridge adding `TKY_MAX_CAPS=256`, closed anonymous records, expected-type pure `@quote.Expr` auto-quoting with `comptime` folding, `std/ui` static `view`, unified `compiler/cli_driver`, `cmd/tky_wasm`, and `AbiGo`/SIMD/LSP hooks so `HEAD` and the `cmd/tky` cutover can bootstrap cleanly from `schemaBridgeSha`.
6. **`HEAD`**: Compiles Stage A -> Stage B (`_build/bin/tky`) with byte-for-byte SHA-256 fixed-point verification (`stageA.c == stageB.c`) and emits `_build/wasm/tky.wasm`.

Seven native runtime and bridge crates exist under `crates/` on `HEAD`:

- `crates/tky-runtime`: C11 + `aarch64`/`x86_64` assembly M:N stackful fiber runtime (`libtky_rt.a`).
- `crates/tky-cranelift-bridge`: Standalone Cranelift MIR-JSON to `.o` emitter (`tky-cranelift-emit` + `libtky_cranelift_bridge.a`).
- `crates/tky-wasmtime-bridge`: Wasmtime 51 Core/Component host runner (`tky-wasmtime-run` + `libtky_wasmtime_bridge.a`) for `tky.wasm` and check-plugin sandboxing.
- `crates/tky-sqlite-bridge`: Selective `rusqlite` 0.41 C-ABI bridge (`libtky_sqlite_bridge.a`).
- `crates/tky-ui-layout-bridge`: Selective Taffy 0.15.1 layout, RGBA raster, and PNG C-ABI bridge (`libtky_ui_layout_bridge.a`).
- `crates/tky-unkernel-bridge`: Selective `unkernel-rs` 0.12.0 Sandbox VM C-ABI bridge (`libtky_unkernel_bridge.a`).
- `crates/tky-ibex-bridge`: Optional `expo/ibex` staticlib (`libtky_ibex.a`) for Node-free `foreign ts` native sideloading.

## One-Line Cold Bootstrap

```sh
./scripts/bootstrap.tkyx
```

Or run explicitly via `tkyx`:

```sh
tkyx ./scripts/bootstrap.tkyx
```

`scripts/bootstrap.tkyx` executes six self-verifying steps:

1. Builds `crates/tky-runtime` (`target/release/libtky_rt.a`), `crates/tky-cranelift-bridge` (`target/release/tky-cranelift-emit`), and optional `crates/tky-ibex-bridge` (`libtky_ibex.a` if absent) on `HEAD`.
2. Materializes `stage0Sha` (`7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3`) in a temporary detached `git worktree` and builds Stage 0 `tky`.
3. Materializes `stage2Sha`, `bridgeSha`, and `schemaBridgeSha` in temporary detached worktrees, builds `_build/bootstrap/tky_stage1_cutover`, `_build/bootstrap/tky_stage2_bridge`, and `_build/bootstrap/tky_stage3_schema_bridge`, and cleans up all temporary worktrees.
4. Clears `_build/cache` and compiles `HEAD` with `_build/bootstrap/tky_stage3_schema_bridge` (`--no-cache`) -> Stage A (`_build/bootstrap/tky_stageA`).
5. Emits `_build/bootstrap/stageA.c` with Stage A, builds Stage B (`_build/bin/tky`, `--no-cache`), emits `_build/bootstrap/stageB.c`, and asserts byte-for-byte SHA-256 equality (`stageA.c == stageB.c`).
6. Compiles the compiler to `_build/wasm/tky.wasm` (`--no-cache --target wasm-core`) and verifies it via `tky-wasmtime-run` with `live_allocations=0`.

## `tky.wasm` Wasmtime Seed Execution

The self-hosted Wasm compiler artifact is standardized as `tky.wasm` (`_build/wasm/tky.wasm` locally, `$out/share/tsukuyomi/wasm/tky.wasm` in Nix outputs).

Verify `_build/wasm/tky.wasm` directly via `tky-wasmtime-run`:

```sh
TKY_STD_DIR=/tmp/empty_std \
  ./crates/tky-wasmtime-bridge/target/release/tky-wasmtime-run \
  --print-stats ./_build/wasm/tky.wasm -- emit-c /path/to/workspace /tmp/out.c
```

The standalone E2E check runs this workflow against a temporary multi-package project and verifies `exit_code=0`, `live_allocations=0`, and zero `PERCEUS RC LEAK` warnings:

```sh
./scripts/test_wasm_selfhost.tkyx
```

## Pure Sandbox Nix Seed Builds (`package.nix`)

Inside `package.nix`, network access and Git history traversal are unavailable during builds. Pass one of two explicit seed inputs:

- **`seedWasm`**: A prebuilt `tky.wasm` executed inside the derivation by `tky-wasmtime-run --print-stats` to emit `seed.c`, which `clang` compiles into Stage A before running the `stageA.c == stageB.c` fixed-point check.
- **`seedC`**: A prebuilt C11 bootstrap stage file compiled directly into Stage A as a fallback when no `tky.wasm` seed is supplied.
