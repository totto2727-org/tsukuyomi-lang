# Tsukuyomi (`tky`) — Self-Hosted Compiler, Formal Verification & M:N Parallel Runtime

Tsukuyomi (`tky`) is a statically typed, **100% self-hosted** functional language with MoonBit-inspired packages and visibility (`pub` vs `pub(all)`), Haskell/ML offside-rule syntax, row-polymorphic typed errors and capabilities (`A ! E with R`), effectful/scoped `Layer`s with strict LIFO release, Evidence Passing, Perceus atomic reference counting, native formal methods (`tky prove`), opt-in local multi-shot continuations (POPL 2024 control-flow linearity + selective CPS), `TKY-ABI` zero-copy C/Rust FFI, embedded `expo/ibex` `foreign ts` native sideloading, an M:N multi-core stackful fiber runtime (C11 via `clang` and direct Cranelift machine code), a zero-LLVM direct WebAssembly backend with real `effect@4.1.5` V8 JSPI wrappers, a pure-`.tky` LSP server (`tky lsp`), and a bundled `.tky` `std/` library.

The entire compiler (`compiler/*` + `cmd/tky/`) is written in `.tky`, achieves `stage2.c == stage3.c` byte-for-byte fixed-point self-hosting, and compiles itself to both a native binary (`_build/bin/tky`) and a single-file WebAssembly compiler (`_build/wasm/tsukuyomi.wasm`). All 10 Stage 0 Rust compiler crates have been removed from `HEAD` and archived at commit `7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3` (tag `stage0-rust-bootstrap`); see [BOOTSTRAP.md](BOOTSTRAP.md).

## Repository Layout

### Self-Hosted `.tky` Compiler (`tky.mod` = `"tsukuyomi"`)
- `compiler/pkg/`: `tky.mod` & `tky.pkg` manifest parser (`c_sources`, `native_libs`), bundled `std/` auto-discovery, multi-file package discovery, topological sort, and import cycle detection.
- `compiler/syntax/`: Indentation-sensitive (offside-rule) lexer, AST, and recursive-descent/Pratt parser (generic ADTs, refinements, contracts, `flow`, `multishot capability`, `effect layer`, `scoped layer`, `handle`, `foreign c|rust|ts`).
- `compiler/types/`: Multi-file package name resolution (`@alias.symbol`), `pub` vs `pub(all)` visibility enforcement, Hindley-Milner / bidirectional type + row-effect checker (`A ! E with R`, `Layer<ROut, E, RIn>`, `catch` error subtraction, `Effect.provide`, `Effect.ensuring`, `Effect.onInterrupt`, `Effect.timeout`, `Effect.retry`, `Layer.provideMerge`, match exhaustiveness, POPL 2024 control-flow linearity, and static unused-code checks).
- `compiler/json/`: Pure-`.tky` JSON AST, recursive-descent parser, escaped serializer, and object helpers.
- `compiler/prove/`: Pure-`.tky` Fourier-Motzkin linear integer arithmetic solver (`where`, `requires`, `ensures` obligations with counterexample witnesses) and FSL 5 state-machine `flow` transpiler backed by `fslc verify`.
- `compiler/mir/`: Core IR lowering with Evidence Passing, closure conversion, selective Perceus-RC CPS for `multishot` functions, reachability DCE, Perceus RC insertion, compiler-inserted `tky_safepoint(ctx)` checks, and `MirWireProgram` JSON serialization (`wire_json.tky`).
- `compiler/codegen_c/`: Emits strict warning-clean C11 (`-Wall -Wextra -Werror=unused-*`, optional `--emit-header` `<module>_abi.h` + static archive, optional `libtky_ibex.a` linking for `foreign ts`) adhering to `TKY-ABI`.
- `compiler/codegen_cranelift/`: Pure-`.tky` Cranelift backend driver invoking `tky-cranelift-emit` and linking `_build/cranelift/<mod>.o` with `libtky_rt.a`.
- `compiler/codegen_wasm/`: Zero-LLVM pure-`.tky` direct WebAssembly binary encoder with Perceus RC, `IBSL v1` linear-memory `Slab`, safepoints, fiber-parking sync primitives, and conditional `WrapperFeatures`-driven V8 JSPI (`WebAssembly.promising` / `Suspending`) + real `effect@4.1.5` `.mjs` / `.d.ts` wrappers (`SlabView`).
- `compiler/lsp/`: Pure-`.tky` JSON-RPC 2.0 `Content-Length` stdio Language Server (`tky lsp`) with in-memory overlay diagnostics (`pkg` + `syntax` + `types` + `prove`), `A ! E with R` / `Layer` / contract hover, and cross-package definition navigation.
- `cmd/tky/`: Full `tky` CLI (`check`, `prove`, `build`, `run`, `test`, `lsp`, `emit-c`).

### Minimal Native Runtime & Bridge Crates (`crates/`)
- `crates/tky-runtime`: C11 + `aarch64`/`x86_64` assembly M:N stackful fiber scheduler (`libtky_rt.a`) with `mmap` guard pages, post-switch enqueue safety, non-blocking timer min-heap, structured concurrency, fiber-parking `Deferred`/`Queue`/`Semaphore`, uninterruptible `Scope.acquireRelease` LIFO finalizers, thread-safe Perceus RC with global leak counter (`tky_live_allocations()`), TSan fiber hooks, and `IBSL v1` 64-byte-aligned `Slab`.
- `crates/tky-cranelift-bridge`: Standalone zero-`tky-*`-dependency Cranelift MIR-JSON -> native `.o` emitter (`tky-cranelift-emit` + `libtky_cranelift_bridge.a`).
- `crates/tky-ibex-bridge`: Optional staticlib (`libtky_ibex.a`) embedding `expo/ibex` for Node-free in-process `foreign ts` execution with zero-copy `IBSL v1` `Slab`, `.tky` `Layer` callbacks, and Ibex CapSec isolation.

### Standard Library, Specs & Scripts
- `std/`: Bundled pure-`.tky` standard packages (`@core`, `@option`, `@result` + generic `Option`/`Result` prelude ADTs), stripped automatically by MIR DCE when unused.
- `specs/` & `.ael/`: FSL 5 runtime specs (`runtime_fiber_lifecycle.fsl`, `runtime_perceus_rc.fsl`), TLA+ multi-worker scheduler spec (`mn_scheduler_wakeup.tla`), TSan stress harness, and AEL architecture checks.
- `scripts/bootstrap.sh` & `scripts/test.sh`: Cold git-history bootstrap (`7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3`) and full E2E verification suite.

## Quick Start

```sh
# 1. Cold bootstrap from git history (7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3) -> _build/bin/tky & _build/wasm/tsukuyomi.wasm
./scripts/bootstrap.sh

# 2. Run the full verification & E2E test suite
./scripts/test.sh

# 3. Direct CLI usage with the self-hosted compiler
./_build/bin/tky test .
./_build/bin/tky test examples/parallel_demo
TKY_WORKERS=4 ./_build/bin/tky run examples/parallel_demo
TKY_WORKERS=4 ./_build/bin/tky run --backend cranelift examples/parallel_demo
./_build/bin/tky prove examples/advanced_demo
./_build/bin/tky run examples/advanced_demo
./_build/bin/tky run examples/ibex_sideload_demo
./_build/bin/tky run examples/effect_stdlib_demo
./_build/bin/tky run --backend cranelift examples/effect_stdlib_demo
./_build/bin/tky run --target wasm examples/effect_stdlib_demo
./_build/bin/tky run --target wasm examples/wasm_jspi_demo
./_build/bin/tky lsp
```

## Built-in Effect/Layer Forms & `@` Namespaces

- Effect & Layer forms: `capability`, `multishot capability`, `layer`, `effect layer`, `scoped layer`, `Layer.provideMerge`, `Effect.provide`, `Effect.ensuring`, `Effect.onInterrupt`, `Effect.timeout`, `Effect.retry`, `catch`, `raise`, `handle`, `flow`
- Built-in error types: `RefinementError` (`900001`), `IoError` (`900002`), `TsEvalError` (`900003`), `TimeoutError` (`900004`)
- `@io`: `println`, `print`, `eprintln`, `readLine`, `readBytes`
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
- `@proc`: `run`, `capture`
- `@test`: `assertEq`, `assertTrue`
- `@rt`: `liveAllocations`
- Bundled `std/` packages: `@core`, `@option`, `@result`
