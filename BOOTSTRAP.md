# Bootstrapping Tsukuyomi (`tky`) from Cold Source

Tsukuyomi is a **100% self-hosted compiler** written in `.tky` (`compiler/*` + `cmd/tky/`).
All 10 Stage 0 Rust compiler crates (`tky-pkg`, `tky-syntax`, `tky-types`, `tky-prove`, `tky-mir`, `tky-codegen-c`, `tky-codegen-cranelift`, `tky-codegen-wasm`, `tky-lsp`, `tky-cli`) have been removed from `HEAD`.

## Cold Git Bootstrap Chain

Cold bootstrapping walks the exact Git history chain from the frozen Rust Stage 0 anchor through the self-hosting cutover, the collection-unification bridge, and the schema/cache bridge to `HEAD`:

1. **`7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3`** (`stage0-rust-bootstrap`): Frozen Rust Stage 0 bootstrap compiler.
2. **`558b8b520f87bbbb11145e7ad5ac245514b079bb`** (`stage2-selfhost-cutover`): First 100% self-hosted `.tky` compiler (legacy `Vec`/`Buf`/1-arg `Map`).
3. **`03dc2d470e061dacec483566bf6817883e9854aa`** (collection bridge): Adds immutable-by-default `Array`/`Map k v`/`Set` with Perceus `rc == 1` COW in-place reuse and `MutableArray`/`MutableMap`/`MutableSet`/`MutableBuffer` while retaining legacy types so `stage2-selfhost-cutover` can compile it.
4. **`3723b1dd7c2017ddf3561557fb22d612dbce7a3e`** (schema & build cache bridge): Adds generic records, `deriving (Schema)`, content-hashed incremental build cache (`_build/cache/`), and `std/{json,nullable,nullish}` without generic `record Schema a` so `tky_stage2_bridge` can compile it.
5. **`HEAD`**: Adds `std/schema` (using generic `pub(all) record Schema a`), `examples/schema_demo`, and schema/cache E2E checks, verified via Stage A == Stage B byte-for-byte SHA-256 fixed point and single-file Wasm self-compilation.

Only 3 minimal native/bridge crates remain in `crates/` on `HEAD`:

- `crates/tky-runtime`: C11 + `aarch64`/`x86_64` assembly M:N stackful fiber runtime (`libtky_rt.a`)
- `crates/tky-cranelift-bridge`: Standalone Cranelift MIR-JSON -> `.o` emitter (`tky-cranelift-emit` + `libtky_cranelift_bridge.a`)
- `crates/tky-ibex-bridge`: Optional `expo/ibex` staticlib (`libtky_ibex.a`) for Node-free `foreign ts` native sideloading

## One-Line Cold Bootstrap

```sh
./scripts/bootstrap.sh
```

This script performs a complete, self-verifying cold bootstrap from git history:

1. Builds `crates/tky-runtime` (`target/release/libtky_rt.a`), `crates/tky-cranelift-bridge` (`target/release/tky-cranelift-emit`), and `crates/tky-ibex-bridge` (`libtky_ibex.a` if absent) on `HEAD`.
2. Materializes `7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3` (`stage0-rust-bootstrap`) in a temporary detached `git worktree` and builds Stage 0 `tky`.
3. Materializes `558b8b520f87bbbb11145e7ad5ac245514b079bb` (`stage2-selfhost-cutover`), `03dc2d470e061dacec483566bf6817883e9854aa` (collection bridge), and `3723b1dd7c2017ddf3561557fb22d612dbce7a3e` (schema & build cache bridge) in temporary detached worktrees, builds the bridge runtime, compiles `stage2-selfhost-cutover` with Stage 0 -> `_build/bootstrap/tky_stage1_cutover`, compiles the collection bridge with `tky_stage1_cutover` -> `_build/bootstrap/tky_stage2_bridge`, compiles the schema bridge with `tky_stage2_bridge` -> `_build/bootstrap/tky_stage3_schema_bridge`, and removes all temporary detached worktrees.
4. Clears `_build/cache` and compiles `HEAD` (`.`) with `_build/bootstrap/tky_stage3_schema_bridge` (`--no-cache`) -> **Stage A** (`_build/bootstrap/tky_stageA`).
5. Uses **Stage A** to emit `_build/bootstrap/stageA.c` and compile **Stage B** (`_build/bin/tky`, `--no-cache`), then uses **Stage B** to emit `_build/bootstrap/stageB.c`, asserting **byte-for-byte SHA-256 fixed-point equality** (`stageA.c == stageB.c`).
6. Runs `_build/bin/tky build --no-cache --target wasm .` to verify single-file self-compilation of the entire `.tky` compiler to `_build/wasm/tsukuyomi.wasm`.
