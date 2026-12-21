# Tsukuyomi Deferred Engineering Roadmap

Registry of deferred engineering candidates kept out of current milestones so core invariants stay simple, verified, and fast. Accepted architecture decisions live in [docs/DECISIONS.md](DECISIONS.md).

All sandbox package references below use neutral post-rename naming (`std/sandbox*`).

## Deferred Candidates

| # | Item                                                                | Related ADRs                                                                                                                               | Status   |
| - | ------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ | -------- |
| 1 | [Higher-Kinded Types (`HKT`)](#1-higher-kinded-types-hkt)           | [ADR 3](adr/2026-12-21-closed-anonymous-records-expr-quoting-and-sql.md)                                                                   | Deferred |
| 2 | [`tky ide hints --fn / --lines`](#2-tky-ide-hints---fn----lines)   | [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md)                                                                    | Deferred |
| 3 | [Ultra-Large Monorepo Compiler Speedup Round 2](#3-ultra-large-monorepo-compiler-speedup-round-2) | [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md)                                                      | Deferred |
| 4 | [HTTP/2 Multi-Core Scaling & Fiber Stack Pooling](#4-http2-multi-core-scaling-and-fiber-stack-pooling) | [ADR 2](adr/2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md), [ADR 5](adr/2026-12-21-selective-rustls-syscall-std-and-user-first-docs.md) | Deferred |
| 5 | [MIR Continuation-Frame Transformation](#5-mir-continuation-frame-transformation) | [ADR 2](adr/2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md), [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md) | Deferred |
| 6 | [Optimization Round 3 Candidates](#6-optimization-round-3-candidates) | [ADR 1](adr/2026-12-21-memory-safety-perceus-and-fiber-local.md), [ADR 2](adr/2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md), [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md) | Deferred |
| 7 | [Thread-Safe Parallel Data Structures](#7-thread-safe-parallel-data-structures) | [ADR 1](adr/2026-12-21-memory-safety-perceus-and-fiber-local.md)                                                             | Deferred |
| 8 | [Chrome Extension (`Manifest V3` / `std/webext`)](#8-chrome-extension-manifest-v3--stdwebext) | [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md), [ADR 5](adr/2026-12-21-selective-rustls-syscall-std-and-user-first-docs.md) | Deferred |

---

## 1. Higher-Kinded Types (`HKT`)

- **Summary:** Extend the type representation with `TApp Ty Ty` and kind checking (`*` and `* -> *`) so type constructors can be abstracted generically across Effect, Stream, Collection, and Parser APIs.
- **Why Deferred:** Current Hindley-Milner inference, monomorphization, and Effect-native `std/` packages cover practical workloads cleanly without higher-order unification.
- **Trade-offs / Risks:** Higher-kinded unification complicates type inference, diagnostic quality, `tkyi` interface serialization, and self-hosted compiler complexity. It also interacts with `@fiber_local` propagation across uninstantiated type constructors.
- **Re-evaluation Trigger:** Concrete duplication across multiple `std/` or user libraries that cannot be eliminated with plain generics, closed anonymous records, or `Layer` composition.

## 2. `tky ide hints --fn / --lines`

- **Summary:** Add a scoped one-shot CLI query (`tky ide hints --fn <name>` and `--lines <start>-<end>`) that emits only non-trivial inferred type hints for targeted AI and editor inspection.
- **Why Deferred:** Existing `tky ide`, `tky info`, `tky explain`, and `tky lsp` cover interactive and diagnostic workflows while keeping CLI surface area small.
- **Trade-offs / Risks:** Poor filtering emits noisy redundant annotations on trivial bindings; overly aggressive filtering hides useful types on chained Effect pipelines or anonymous records.
- **Re-evaluation Trigger:** Repeated user or agent workflows requesting narrowed, token-efficient type inspection for large functions without running full LSP sessions.

## 3. Ultra-Large Monorepo Compiler Speedup Round 2

- **Summary:** Apply RustTurboQ-style incremental compilation optimizations: semantic equivalence caching with `.tkyi` Early Cutoff (skip downstream rebuilds when public interfaces are unchanged), pipelined front-end checking across DAG levels, and load-adaptive worker thread arbitration.
- **Why Deferred:** Round 1 (`ec4b938` and `20f69a2`) already delivered transitive `std/` closure pruning, incremental per-package caching, `--timings`, and a user-level cross-worktree content-addressed cache. Round 2 complexity should target measured bottlenecks from 64-80-package DAG profiling rather than speculation.
- **Trade-offs / Risks:** Early Cutoff requires exact semantic equality hashing of `.tkyi` interfaces (including `@fiber_local`, refinements, and effect rows); any false positive causes stale binaries. Pipelined checking and adaptive thread scheduling increase scheduler and cache-invalidation complexity.
- **Re-evaluation Trigger:** 64-80-package DAG `--timings` measurements showing frontend checking, downstream invalidation cascades, or worker oversubscription exceeding link and `wasm-opt` overhead.

### Baseline: 12-Package DAG Metrics (Round 1)

Measured in `tsukuyomi-benchmarks` against `tsukuyomi-lang@20f69a2` (Apple M1 Pro, 10 cores, `darwin arm64 27.2.0`, 5 timed iterations, 1 warmup, 12-package diamond DAG `p00_base`..`p11_app`):

| Target                                    | Cold (ms) | 1-Leaf Inc (ms) | Cache Hit (ms) | Cross-WT Hit (ms) | Speedup vs `f67a4f4` (94 pkg)                                   |
| ----------------------------------------- | --------: | --------------: | -------------: | ----------------: | --------------------------------------------------------------- |
| Tsukuyomi (native Cranelift dev)          |    548.68 |           77.01 |          18.66 |  66.09 (0 built)  | Cold `4.95x` (`2715.39`), Inc `34.86x` (`2684.37`), Hit `5.89x` |
| Tsukuyomi (native C11 dev)                |    612.42 |          110.74 |          18.03 |  64.48 (0 built)  | n/a (new Round 1 mode)                                          |
| Tsukuyomi (native C11 --release)          |    678.95 |          129.16 |          18.18 |  64.55 (0 built)  | Cold `4.83x` (`3282.26`), Inc `25.26x` (`3263.12`), Hit `6.38x` |
| Tsukuyomi (wasm-jspi dev)                 |    437.63 |           42.68 |          17.32 |  39.46 (0 built)  | n/a (new Round 1 mode)                                          |
| Tsukuyomi (wasm-jspi --emit-js --release) |    550.76 |          160.28 |          18.02 | 150.29 (0 built)  | Cold `4.84x` (`2664.27`), Inc `16.46x` (`2638.36`), Hit `4.90x` |

Median-run `timingsMs` breakdown (Cold / 1-Leaf Inc / Cache Hit / Cross-WT Hit, ms):

| Target                                    | `discover_cache`   | `frontend`     | `mir_opt`       | `codegen_emit`  | `wasm_opt`         | `link`             | `total`             |
| ----------------------------------------- | -----------------: | -------------: | --------------: | --------------: | -----------------: | -----------------: | ------------------: |
| Tsukuyomi (native Cranelift dev)          |  413 / 9 / 9 / 9   | 21 / 3 / 0 / 2 |  29 / 2 / 0 / 0 |  27 / 7 / 0 / 0 |   0 / 0 / 0 / 0    |   47 / 45 / 0 / 46 |  540 / 66 / 9 / 57  |
| Tsukuyomi (native C11 dev)                | 366 / 9 / 9 / 10   | 20 / 3 / 0 / 1 |  29 / 2 / 0 / 0 |  10 / 1 / 0 / 0 |   0 / 0 / 0 / 0    |  176 / 87 / 0 / 45 |  604 / 102 / 9 / 56 |
| Tsukuyomi (native C11 --release)          |  364 / 9 / 10 / 9  | 20 / 3 / 0 / 2 |  29 / 2 / 0 / 0 |  10 / 1 / 0 / 0 |   0 / 0 / 0 / 0    | 244 / 105 / 0 / 44 | 670 / 120 / 10 / 55 |
| Tsukuyomi (wasm-jspi dev)                 |  362 / 9 / 9 / 9   | 20 / 2 / 0 / 1 | 34 / 12 / 0 / 10 | 10 / 10 / 0 / 10 |   0 / 0 / 0 / 0    |   0 / 0 / 0 / 0    |  428 / 34 / 9 / 31  |
| Tsukuyomi (wasm-jspi --emit-js --release) |  363 / 9 / 9 / 9   | 20 / 2 / 0 / 2 | 35 / 12 / 0 / 9 |  9 / 10 / 0 / 9 | 111 / 117 / 0 / 111 |   0 / 0 / 0 / 0    | 541 / 151 / 9 / 141 |

Key Round 1 finding: warm `discover_cache` takes `9-10 ms` (Cold `362-413 ms` is one-time compiler binary content hashing). On 12 packages, 1-leaf incremental wall time is dominated by native linking (`45-105 ms`) and `wasm-opt` (`117 ms`), not frontend checking (`2-3 ms`).

### Pending Integration: 64-80-Package DAG `--timings` Findings (Item 323 -> Item 321)

Reserved for **Item 321** to insert verified results directly after **Item 323** finishes:

| Target                                    | Packages | Cold (ms) | 1-Leaf Inc (ms) | Cache Hit (ms) | Cross-WT Hit (ms) | Dominant `--timings` Phase | Peak RSS |
| ----------------------------------------- | -------: | --------: | --------------: | -------------: | ----------------: | -------------------------- | -------: |
| Tsukuyomi (native Cranelift dev)          |  pending |   pending |         pending |        pending |           pending | pending                    |  pending |
| Tsukuyomi (native C11 --release)          |  pending |   pending |         pending |        pending |           pending | pending                    |  pending |
| Tsukuyomi (wasm-jspi --emit-js --release) |  pending |   pending |         pending |        pending |           pending | pending                    |  pending |

- **Bottleneck diagnosis:** Pending Item 323 output.
- **Early Cutoff & pipelining priority:** Pending Item 323 output.
- **Thread arbitration decision:** Pending Item 323 output.

## 4. HTTP/2 Multi-Core Scaling and Fiber Stack Pooling

- **Summary:** Reduce `h2` single-connection lock contention via sharded connection pools and a thin `rustls` + Tsukuyomi M:N Fiber server architecture. Pair this with a reusable Fiber stack pool and periodic `madvise` reclamation of unused stack pages.
- **Why Deferred:** Selective-link `crates/tky-tls-bridge` (`rustls` + `hyper`/`h2`) and fixed `PROT_NONE`-guarded `mmap` Fiber stacks already satisfy functional correctness and baseline server workloads with low code complexity.
- **Trade-offs / Risks:** Custom HTTP/2 multiplexing over raw `rustls` expands protocol-conformance and security surface area compared to `hyper`/`h2`. Stack pools risk retaining peak resident memory unless `madvise` policies and pool caps are tuned carefully.
- **Re-evaluation Trigger:** Load benchmarks showing multi-core HTTP/2 throughput saturation from `h2` lock contention, or RSS/mmap churn exceeding budget under high Fiber spawn rates.

## 5. MIR Continuation-Frame Transformation

- **Summary:** Lower delimited one-shot effect continuations into explicit stackless MIR state-machine frames, enabling 1M+ ultra-low-memory Fibers and a unified async model on `wasm-core` without `--asyncify`.
- **Why Deferred:** Stackful `mmap` Fibers on native targets and native V8 JSPI on `wasm-jspi` provide robust execution today without rewriting the MIR lowering pass and all three codegen backends.
- **Trade-offs / Risks:** Full continuation-frame transformation impacts Perceus RC drop insertion across suspend points, debugger/stack-trace clarity, and Cranelift/C11/Wasm backend parity.
- **Re-evaluation Trigger:** Real workloads requiring hundreds of thousands of concurrent suspended Fibers, or a requirement to run async effects on `wasm-core` after WasmFX maturity evaluation.

## 6. Optimization Round 3 Candidates

- **Summary:** Bundle five targeted compiler and runtime optimizations for post-baseline throughput:
  1. Unboxed specialization for small records, `Array Int`, and `Option Int`.
  2. Escape analysis enabling stack allocation, scalar replacement, and zero RC traffic for non-escaping values.
  3. Incremental link-time reduction (Cranelift JIT execution for `tky run`/`tky test`, or direct `ld`/`lld` invocation).
  4. Always-non-atomic RC and loop-cached `data`/`len` pointers for provably `@fiber_local` types.
  5. Lightweight uniqueness annotation (`@unique`) to guarantee in-place updates without dynamic `rc == 1` branches.
- **Why Deferred:** Baseline native C11 `--release` is already `2.58x-6.71x` faster than plain TypeScript and `3.17x-24.34x` faster than `effect@4.1.5` (`tsukuyomi-benchmarks`), while remaining within `1.05x-1.25x` of Rust on `w1`..`w4`. Adding speculative optimizations before profiling real large applications adds soundness risk.
- **Trade-offs / Risks:** Escape analysis and non-atomic `@fiber_local` RC must remain strictly sound under closure captures, exception paths, and `Scope` finalizers; one misclassified escape causes use-after-free or data races. Direct `ld`/`lld` or JIT backends add platform-specific maintenance across macOS, Linux, and musl.
- **Re-evaluation Trigger:** Profiling of real Tsukuyomi applications or `std/sandbox*` / compiler workloads identifying boxing overhead, RC atomics, or link latency (`45-105 ms` on 12 packages) as primary bottlenecks.

## 7. Thread-Safe Parallel Data Structures

- **Summary:** Provide `AtomicIntArray` (`fetchAdd` / `CAS`) and `ConcurrentMap` as opaque, `Semaphore`/atomic-guarded thread-safe containers for parallel algorithms that cannot be expressed cleanly via immutable `std/array` parallel combinators (`parallelFill`, `parallelMap`, `parallelMapWithIndex`).
- **Why Deferred:** Pure map/fill/tabulate data parallelism covers most safe multi-core workloads today while keeping `@fiber_local` isolation simple and race-free.
- **Trade-offs / Risks:** Lock-free atomics and concurrent hash maps require careful memory-ordering proofs, ThreadSanitizer stress coverage, and Wasm shared-memory compatibility decisions.
- **Re-evaluation Trigger:** Verified use cases in compiler passes, indexing tools, or parallel analytics that show prohibitive merge overhead using chunk-local `MutableArray`/`MutableMap` plus reduction.

## 8. Chrome Extension (`Manifest V3` / `std/webext`)

- **Summary:** Add typed `Manifest V3` declarations, service-worker lifecycle support, message-passing Effect wrappers, and bundling hooks under `std/webext` targeting `wasm-core` / `wasm-jspi`.
- **Why Deferred:** Core language, runtime, CLI, `std/sandbox*`, and `docs-site/` stability take priority over browser-specific extension SDKs.
- **Trade-offs / Risks:** Browser extension APIs churn frequently across Chromium versions and impose strict CSP constraints on WebAssembly instantiation and worker lifetimes.
- **Re-evaluation Trigger:** Dedicated user demand to ship a production Chrome extension built in Tsukuyomi with `tky build --target wasm-jspi --emit-js`.

## Related Documentation

- [Architecture Decision Index (`docs/DECISIONS.md`)](DECISIONS.md)
- [Ecosystem Compatibility Matrix (`docs/COMPATIBILITY.md`)](COMPATIBILITY.md)
- [External References & Exact Commit Hashes (`docs/REFERENCES.md`)](REFERENCES.md)
