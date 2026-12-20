# Tsukuyomi (`tky`) — Stage 0 MVP Compiler & M:N Parallel Fiber Runtime

Tsukuyomi (`tky`) is a statically typed functional language with MoonBit-inspired packages and visibility (`pub` vs `pub(all)`), Haskell/ML offside-rule syntax, row-polymorphic typed errors and capabilities (`A ! E with R`), Evidence Passing, Perceus atomic reference counting, and a true M:N multi-core stackful fiber runtime compiled to native code via C11 (`clang`).

## Workspace Crates

- `crates/tky-pkg`: `tky.mod` & `tky.pkg` manifest parser, multi-file package discovery, topological sort, and import cycle detection.
- `crates/tky-syntax`: Indentation-sensitive (offside-rule) lexer, AST, and recursive-descent/Pratt parser.
- `crates/tky-types`: Multi-file package name resolution (`@alias.symbol`), `pub` vs `pub(all)` visibility enforcement, Hindley-Milner / bidirectional type + row-effect checker (`A ! E with R`, `catch` error subtraction, `capability`, `layer`, `Layer.provideMerge`, `Effect.provide`, match exhaustiveness).
- `crates/tky-mir`: Core IR lowering with Evidence Passing, closure conversion, Perceus RC insertion, and compiler-inserted `tky_safepoint(ctx)` checks.
- `crates/tky-runtime`: C11 + `aarch64`/`x86_64` assembly M:N stackful fiber scheduler (`libtky_rt.a`) with `mmap` guard pages, post-switch enqueue safety, non-blocking timer min-heap, structured concurrency (`@fiber.zip`, `@fiber.all`, `@fiber.fork`/`@fiber.join`), `Scope.acquireRelease` LIFO finalizers, thread-safe Perceus RC with global leak counter (`tky_live_allocations()`), and `IBSL v1` 64-byte-aligned `Slab`.
- `crates/tky-codegen-c`: Emits C11 (`_build/c/<module>.c` + `.h`) adhering to `TKY-ABI` and invokes `/usr/bin/clang -std=c11 -O2`.
- `crates/tky-cli`: `tky check`, `tky build`, `tky run`, and `tky test`.

## Built-in `@` Namespaces

- `@io`: `println`
- `@clock`: `sleepMs`, `nowMs`
- `@fiber`: `zip`, `all`, `fork`, `join`, `yieldNow`, `workerId`
- `@scope`: `acquireRelease`
- `@slab`: `fromList`, `len`, `get`
- `@int`: `toString`
- `@str`: `concat`
- `@list`: `map`, `fold`, `len`
- `@ref`: `new`, `get`, `set`, `inc`
- `@test`: `assertEq`, `assertTrue`
- `@rt`: `liveAllocations`

## Quick Start

```sh
cargo test --workspace
cargo run -p tky-cli -- test examples/parallel_demo
TKY_WORKERS=1 cargo run -p tky-cli -- run examples/parallel_demo
TKY_WORKERS=4 cargo run -p tky-cli -- run examples/parallel_demo
```
