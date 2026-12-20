# Tsukuyomi (`tky`) — Stage 0 Compiler, Formal Verification & M:N Parallel Runtime

Tsukuyomi (`tky`) is a statically typed functional language with MoonBit-inspired packages and visibility (`pub` vs `pub(all)`), Haskell/ML offside-rule syntax, row-polymorphic typed errors and capabilities (`A ! E with R`), Evidence Passing, Perceus atomic reference counting, native formal methods (`tky prove`), opt-in local multi-shot continuations (POPL 2024 control-flow linearity + selective CPS), `TKY-ABI` zero-copy C/Rust FFI, an M:N multi-core stackful fiber runtime (C11 via `clang`), and a zero-LLVM direct WebAssembly backend with V8 JSPI and Effect TS wrappers.

## Workspace Crates

- `crates/tky-pkg`: `tky.mod` & `tky.pkg` manifest parser (`c_sources`, `native_libs`), multi-file package discovery, topological sort, and import cycle detection.
- `crates/tky-syntax`: Indentation-sensitive (offside-rule) lexer, AST, and recursive-descent/Pratt parser (refinements, contracts, `flow`, `multishot capability`, `handle`, `foreign`).
- `crates/tky-types`: Multi-file package name resolution (`@alias.symbol`), `pub` vs `pub(all)` visibility enforcement, Hindley-Milner / bidirectional type + row-effect checker (`A ! E with R`, `catch` error subtraction, `capability`, `layer`, `Layer.provideMerge`, `Effect.provide`, match exhaustiveness, POPL 2024 control-flow linearity).
- `crates/tky-prove`: Native Fourier-Motzkin linear arithmetic contract/refinement prover (`where`, `requires`, `ensures`, boundary `decode` generation) and FSL 5 state-machine `flow` transpiler backed by `fslc verify`.
- `crates/tky-mir`: Core IR lowering with Evidence Passing, closure conversion, selective Perceus-RC CPS for `multishot` functions, Perceus RC insertion, and compiler-inserted `tky_safepoint(ctx)` checks.
- `crates/tky-runtime`: C11 + `aarch64`/`x86_64` assembly M:N stackful fiber scheduler (`libtky_rt.a`) with `mmap` guard pages, post-switch enqueue safety, non-blocking timer min-heap, structured concurrency (`@fiber.zip`, `@fiber.all`, `@fiber.fork`/`@fiber.join`), uninterruptible `Scope.acquireRelease` LIFO finalizers (`cancel_mask_depth`), thread-safe Perceus RC with global leak counter (`tky_live_allocations()`), TSan fiber hooks, and `IBSL v1` 64-byte-aligned `Slab`.
- `crates/tky-codegen-c`: Emits C11 (`_build/c/<module>.c`, `.h`, and optional `--emit-header` `<module>_abi.h` + static archive) adhering to `TKY-ABI` and invokes `/usr/bin/clang -std=c11 -O2`.
- `crates/tky-codegen-wasm`: Zero-LLVM pure-Rust direct WebAssembly binary encoder with Perceus RC, `IBSL v1` linear-memory `Slab`, safepoints, and auto-generated V8 JSPI (`WebAssembly.promising` / `Suspending`) + Effect TS-compatible `.mjs` / `.d.ts` wrappers (`SlabView`).
- `crates/tky-cli`: `tky check`, `tky prove`, `tky build [--target native|wasm] [--emit-header]`, `tky run [--target native|wasm]`, and `tky test`.

## Formal Verification & Architecture Specs

- `specs/runtime_fiber_lifecycle.fsl` & `specs/runtime_perceus_rc.fsl`: FSL 5 specs verified with `fslc verify` (explicit + induction) and replayed against `libtky_rt.a` via `crates/tky-runtime/tests/formal_conformance.rs` (`specs/testplans/*.json`).
- `specs/mn_scheduler_wakeup.tla` & `.cfg`: TLA+ multi-worker scheduler specification checked with `tlc`.
- `crates/tky-runtime/tests/tsan_stress.c`: Multi-worker ThreadSanitizer stress harness.
- `.ael/`: AEL architecture and verifier bindings (`AEL_NO_DAEMON=1 ael check --no-daemon`).
- `specs/VERIFICATION_REPORT.md`: Verification results and the 5 runtime concurrency bugs caught and fixed.

## Built-in `@` Namespaces

- `@io`: `println`
- `@clock`: `sleepMs`, `nowMs`
- `@fiber`: `zip`, `all`, `fork`, `join`, `yieldNow`, `workerId`
- `@scope`: `acquireRelease`
- `@slab`: `fromList`, `len`, `get`
- `@int`: `toString`
- `@str`: `concat`
- `@list`: `map`, `fold`, `len`, `get`
- `@ref`: `new`, `get`, `set`, `inc`
- `@test`: `assertEq`, `assertTrue`
- `@rt`: `liveAllocations`

## Quick Start

```sh
cargo test --workspace
cargo run -p tky-cli -- test examples/parallel_demo
TKY_WORKERS=1 cargo run -p tky-cli -- run examples/parallel_demo
TKY_WORKERS=4 cargo run -p tky-cli -- run examples/parallel_demo
cargo run -p tky-cli -- prove examples/advanced_demo
cargo run -p tky-cli -- run examples/advanced_demo
cargo run -p tky-cli -- run --target wasm examples/wasm_jspi_demo
node examples/wasm_jspi_demo/verify_js_consumer.mjs
```
