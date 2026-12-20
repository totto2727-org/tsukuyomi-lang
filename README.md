# Tsukuyomi (`tky`) — Compiler, Formal Verification, Self-Hosting & M:N Parallel Runtime

Tsukuyomi (`tky`) is a statically typed functional language with MoonBit-inspired packages and visibility (`pub` vs `pub(all)`), Haskell/ML offside-rule syntax, row-polymorphic typed errors and capabilities (`A ! E with R`), effectful/scoped `Layer`s with strict LIFO release, Evidence Passing, Perceus atomic reference counting, native formal methods (`tky prove`), opt-in local multi-shot continuations (POPL 2024 control-flow linearity + selective CPS), `TKY-ABI` zero-copy C/Rust FFI, embedded `expo/ibex` `foreign ts` native sideloading, an M:N multi-core stackful fiber runtime (C11 via `clang` and direct Cranelift machine code), a zero-LLVM direct WebAssembly backend with real `effect@4.1.5` V8 JSPI wrappers, a pure-Rust LSP server (`tky lsp`), a bundled `.tky` `std/` library, and a 100% `.tky` self-hosted compiler (`selfhost/`) achieving `Stage 1 == Stage 2` fixed-point bootstrap and single-file `tkyc.wasm`.

## Workspace Crates & Directories

- `crates/tky-pkg`: `tky.mod` & `tky.pkg` manifest parser (`c_sources`, `native_libs`), bundled `std/` auto-discovery, multi-file package discovery, topological sort, and import cycle detection.
- `crates/tky-syntax`: Indentation-sensitive (offside-rule) lexer, AST, and recursive-descent/Pratt parser (generic ADTs, refinements, contracts, `flow`, `multishot capability`, `effect layer`, `scoped layer`, `handle`, `foreign c|rust|ts`).
- `crates/tky-types`: Multi-file package name resolution (`@alias.symbol`), `pub` vs `pub(all)` visibility enforcement, Hindley-Milner / bidirectional type + row-effect checker (`A ! E with R`, `Layer<ROut, E, RIn>`, `catch` error subtraction, `Effect.provide`, `Effect.ensuring`, `Effect.onInterrupt`, `Effect.timeout`, `Effect.retry`, `Layer.provideMerge`, match exhaustiveness, POPL 2024 control-flow linearity, and static unused-code checks).
- `crates/tky-prove`: Native Fourier-Motzkin linear arithmetic contract/refinement prover (`where`, `requires`, `ensures`, boundary `decode` generation) and FSL 5 state-machine `flow` transpiler backed by `fslc verify`.
- `crates/tky-mir`: Core IR lowering with Evidence Passing, closure conversion, selective Perceus-RC CPS for `multishot` functions, reachability DCE, Perceus RC insertion, and compiler-inserted `tky_safepoint(ctx)` checks.
- `crates/tky-runtime`: C11 + `aarch64`/`x86_64` assembly M:N stackful fiber scheduler (`libtky_rt.a`) with `mmap` guard pages, post-switch enqueue safety, non-blocking timer min-heap, structured concurrency (`@fiber.zip`, `@fiber.all`, `@fiber.race`, `@fiber.fork`/`@fiber.join`), fiber-parking `Deferred`/`Queue`/`Semaphore`, uninterruptible `Scope.acquireRelease` LIFO finalizers (`cancel_mask_depth`), thread-safe Perceus RC with global leak counter (`tky_live_allocations()`), TSan fiber hooks, and `IBSL v1` 64-byte-aligned `Slab`.
- `crates/tky-codegen-c`: Emits strict warning-clean C11 (`-Wall -Wextra -Werror=unused-*`, optional `--emit-header` `<module>_abi.h` + static archive, optional `libtky_ibex.a` linking for `foreign ts`) adhering to `TKY-ABI`.
- `crates/tky-codegen-cranelift`: Direct `tky-mir -> CLIF -> Mach-O/ELF .o` native backend (`--backend cranelift`) with full runtime and stdlib parity.
- `crates/tky-codegen-wasm`: Zero-LLVM pure-Rust direct WebAssembly binary encoder with Perceus RC, `IBSL v1` linear-memory `Slab`, safepoints, fiber-parking sync primitives, and conditional `WrapperFeatures`-driven V8 JSPI (`WebAssembly.promising` / `Suspending`) + real `effect@4.1.5` `.mjs` / `.d.ts` wrappers (`SlabView`).
- `crates/tky-ibex-bridge`: Optional staticlib (`libtky_ibex.a`) embedding `expo/ibex` for Node-free in-process `foreign ts` execution with zero-copy `IBSL v1` `Slab`, `.tky` `Layer` callbacks, and Ibex CapSec isolation.
- `crates/tky-lsp`: Pure-Rust JSON-RPC 2.0 stdio Language Server (`tky lsp`) with overlay diagnostics (types, effects, unused code, visibility, `tky-prove` contracts), `A ! E with R` / `Layer` / contract hover, and cross-package definition navigation.
- `crates/tky-cli`: `tky check`, `tky prove`, `tky build [--target native|wasm] [--backend c|cranelift] [--emit-header]`, `tky run [--target native|wasm] [--backend c|cranelift]`, `tky test`, and `tky lsp`.
- `std/`: Bundled pure-`.tky` standard packages (`@core`, `@option`, `@result` + generic `Option`/`Result` prelude ADTs), stripped automatically by MIR DCE when unused.
- `selfhost/`: 7-package 100% `.tky` self-hosted compiler (`pkg`, `syntax`, `types`, `mir`, `codegen_c`, `codegen_wasm`, `cmd/tkyc`) verified for `Stage 1 == Stage 2` byte-for-byte fixed point and compiled to single-file `tkyc.wasm`.

## Formal Verification & Architecture Specs

- `specs/runtime_fiber_lifecycle.fsl` & `specs/runtime_perceus_rc.fsl`: FSL 5 specs verified with `fslc verify` (explicit + induction) and replayed against `libtky_rt.a` via `crates/tky-runtime/tests/formal_conformance.rs` (`specs/testplans/*.json`).
- `specs/mn_scheduler_wakeup.tla` & `.cfg`: TLA+ multi-worker scheduler specification checked with `tlc`.
- `crates/tky-runtime/tests/tsan_stress.c`: Multi-worker ThreadSanitizer stress harness.
- `.ael/`: AEL architecture and verifier bindings (`AEL_NO_DAEMON=1 ael check --no-daemon --yes`).
- `specs/VERIFICATION_REPORT.md`: Verification results and the 5 runtime concurrency bugs caught and fixed.

## Built-in Effect/Layer Forms & `@` Namespaces

- Effect & Layer forms: `capability`, `multishot capability`, `layer`, `effect layer`, `scoped layer`, `Layer.provideMerge`, `Effect.provide`, `Effect.ensuring`, `Effect.onInterrupt`, `Effect.timeout`, `Effect.retry`, `catch`, `raise`, `handle`, `flow`
- Built-in error types: `RefinementError` (`900001`), `IoError` (`900002`), `TsEvalError` (`900003`), `TimeoutError` (`900004`)
- `@io`: `println`
- `@clock`: `sleepMs`, `nowMs`, `timeout`
- `@fiber`: `zip`, `all`, `race`, `fork`, `join`, `yieldNow`, `workerId`
- `@scope`: `acquireRelease`
- `@schedule`: `recurs`, `spaced`, `exponential`, `maxRetries`
- `@deferred`: `make`, `succeed`, `await`
- `@queue`: `bounded`, `unbounded`, `offer`, `take`, `size`
- `@semaphore`: `make`, `withPermits`
- `@slab`: `fromList`, `len`, `get`
- `@int`: `toString`
- `@str`: `concat`, `len`, `byteAt`, `slice`, `fromByte`, `parseInt`, `contains`, `startsWith`, `endsWith`, `trim`, `split`
- `@buf`: `new`, `pushStr`, `pushByte`, `len`, `toString`
- `@vec`: `new`, `push`, `get`, `set`, `len`, `toList`
- `@map`: `new`, `set`, `getOr`, `has`, `remove`, `keys`
- `@list`: `map`, `fold`, `len`, `get`
- `@ref`: `new`, `get`, `set`, `inc`
- `@fs`: `readFile`, `writeFile`, `writeBuf`, `listDir`, `isDir`, `exists`, `mkdirAll`
- `@env`: `args`, `getOr`
- `@proc`: `run`
- `@test`: `assertEq`, `assertTrue`
- `@rt`: `liveAllocations`
- Bundled `std/` packages: `@core` (`identity`, `const`, `compose`, `minInt`, `maxInt`, `clampInt`), `@option` (`Option`, `isSome`, `isNone`, `getOrElse`, `map`, `flatMap`), `@result` (`Result`, `isOk`, `isErr`, `getOrElse`, `map`, `mapErr`, `flatMap`)

## Quick Start

```sh
cargo clippy --workspace --all-targets -- -D warnings -D unused -D dead_code
cargo test --workspace
cargo run -p tky-cli -- test examples/parallel_demo
TKY_WORKERS=4 cargo run -p tky-cli -- run examples/parallel_demo
TKY_WORKERS=4 cargo run -p tky-cli -- run --backend cranelift examples/parallel_demo
cargo run -p tky-cli -- prove examples/advanced_demo
cargo run -p tky-cli -- run examples/advanced_demo
cargo run -p tky-cli -- run examples/ibex_sideload_demo
cargo run -p tky-cli -- run examples/effect_stdlib_demo
cargo run -p tky-cli -- run --backend cranelift examples/effect_stdlib_demo
cargo run -p tky-cli -- run --target wasm examples/effect_stdlib_demo
cargo run -p tky-cli -- run --target wasm examples/wasm_jspi_demo
node examples/wasm_jspi_demo/verify_js_consumer.mjs
cargo run -p tky-cli -- lsp
```
