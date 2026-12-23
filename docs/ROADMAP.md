# Tsukuyomi Deferred Engineering Roadmap

Registry of deferred engineering candidates kept out of current milestones so core invariants stay simple, verified, and fast. Accepted architecture decisions—including the [Zero-Cost Effect Abstraction (Effect Optimization Boundary Principle)](DECISIONS.md#zero-cost-effect-abstraction-effect-optimization-boundary-principle)—live in [docs/DECISIONS.md](DECISIONS.md).

All sandbox package references below use neutral post-rename naming (`std/sandbox*`).

## Deferred Candidates

| #   | Item                                                                                                                                                                                                                 | Related ADRs                                                                                                                                                                                                           | Status                          |
| --- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------- |
| 1   | [Higher-Kinded Types (`HKT`)](#1-higher-kinded-types-hkt)                                                                                                                                                            | [ADR 3](adr/2026-12-21-closed-anonymous-records-expr-quoting-and-sql.md)                                                                                                                                               | Deferred                        |
| 2   | [`tky ide hints --fn / --lines`](#2-tky-ide-hints---fn----lines)                                                                                                                                                     | [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md)                                                                                                                                                | Deferred                        |
| 3   | [Ultra-Large Monorepo Compiler Speedup Round 2](#3-ultra-large-monorepo-compiler-speedup-round-2)                                                                                                                    | [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md)                                                                                                                                                | Partially Implemented (Stage 1) |
| 4   | [HTTP/2 Multi-Core Scaling & Fiber Stack Pooling](#4-http2-multi-core-scaling-and-fiber-stack-pooling)                                                                                                               | [ADR 2](adr/2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md), [ADR 5](adr/2026-12-21-selective-rustls-syscall-std-and-user-first-docs.md)                                                               | Implemented (Stage 1)           |
| 5   | [MIR Continuation-Frame Transformation](#5-mir-continuation-frame-transformation)                                                                                                                                    | [ADR 2](adr/2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md), [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md)                                                                   | Deferred                        |
| 6   | [Optimization Round 3 Candidates](#6-optimization-round-3-candidates)                                                                                                                                                | [ADR 1](adr/2026-12-21-memory-safety-perceus-and-fiber-local.md), [ADR 2](adr/2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md), [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md) | Deferred                        |
| 7   | [Thread-Safe Parallel Data Structures](#7-thread-safe-parallel-data-structures)                                                                                                                                      | [ADR 1](adr/2026-12-21-memory-safety-perceus-and-fiber-local.md)                                                                                                                                                       | Deferred                        |
| 8   | [Chrome Extension (`Manifest V3` / `std/webext`)](#8-chrome-extension-manifest-v3--stdwebext)                                                                                                                        | [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md), [ADR 5](adr/2026-12-21-selective-rustls-syscall-std-and-user-first-docs.md)                                                                   | Deferred                        |
| 9   | [MIR Path Conditions to Z3 (SMT-LIB2) Branch Inversion & Coverage-Guided Fuzzing](#9-mir-path-conditions-to-z3-smt-lib2-branch-inversion--coverage-guided-fuzzing)                                                   | [ADR 6](adr/2026-12-21-todo-fsl-model-sync-and-minimal-scope.md)                                                                                                                                                       | Deferred                        |
| 10  | [Opt-in Termination Checking (`decreases`)](#10-opt-in-termination-checking-decreases)                                                                                                                               | [ADR 6](adr/2026-12-21-todo-fsl-model-sync-and-minimal-scope.md)                                                                                                                                                       | Deferred                        |
| 11  | [Test-Plan Regression Detection (`plan compare` / `--retain`)](#11-test-plan-regression-detection-plan-compare----retain)                                                                                            | [ADR 6](adr/2026-12-21-todo-fsl-model-sync-and-minimal-scope.md)                                                                                                                                                       | Deferred                        |
| 12  | [Test-Plan Redundant-Case Minimization (`plan reduce`)](#12-test-plan-redundant-case-minimization-plan-reduce)                                                                                                       | [ADR 6](adr/2026-12-21-todo-fsl-model-sync-and-minimal-scope.md)                                                                                                                                                       | Deferred                        |
| 13  | [Unobserved Gap Extraction & Prioritized Suggestions (`--unit-gaps` / `plan guide`)](#13-unobserved-gap-extraction--prioritized-suggestions---unit-gaps--plan-guide)                                                 | [ADR 6](adr/2026-12-21-todo-fsl-model-sync-and-minimal-scope.md)                                                                                                                                                       | Deferred                        |
| 14  | [Surviving Mutant Classification & Multi-Seed Counterexample Triage (`--explain-survivors` / `test triage`)](#14-surviving-mutant-classification--multi-seed-counterexample-triage---explain-survivors--test-triage) | [ADR 6](adr/2026-12-21-todo-fsl-model-sync-and-minimal-scope.md)                                                                                                                                                       | Deferred                        |
| 15  | [Quaternions, Matrices (`Mat2`/`Mat3`/`Mat4`/General) & Tensors](#15-quaternions-matrices-mat2mat3mat4general--tensors)                                                                                              | [ADR 1](adr/2026-12-21-memory-safety-perceus-and-fiber-local.md), [ADR 6](adr/2026-12-21-todo-fsl-model-sync-and-minimal-scope.md)                                                                                     | Deferred                        |
| 16  | [Polymorphic & Fast `F64` Complex Numbers (`Complex a` / `ComplexF64`)](#16-polymorphic--fast-f64-complex-numbers-complex-a--complexf64)                                                                             | [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md)                                                                                                                                                | Deferred                        |
| 17  | [Zero-Allocation `Result`-Style Fast Calling Convention for Capability-Free Fallible Functions](#17-zero-allocation-result-style-fast-calling-convention-for-capability-free-fallible-functions)                     | [ADR 4](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md), [Effect Boundary](DECISIONS.md#zero-cost-effect-abstraction-effect-optimization-boundary-principle)                                           | Deferred                        |
| 18  | [Static `Layer` Devirtualization & Inlining + Post-Inline Automatic Side-Effect Analysis](#18-static-layer-devirtualization--inlining--post-inline-automatic-side-effect-analysis)                                   | [ADR 2](adr/2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md), [Effect Boundary](DECISIONS.md#zero-cost-effect-abstraction-effect-optimization-boundary-principle)                                       | Deferred                        |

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

- **Summary:** Apply incremental compilation optimizations: semantic equivalence caching with `.tkyi` Early Cutoff (skip downstream rebuilds when public interfaces are unchanged), pipelined front-end checking across DAG levels, and load-adaptive worker thread arbitration.
- **Why Deferred:** Round 1 (`ec4b938` and `20f69a2`) already delivered transitive `std/` closure pruning, incremental per-package caching, `--timings`, and a user-level cross-worktree content-addressed cache. Round 2 complexity should target measured bottlenecks from 64-80-package DAG profiling rather than speculation.
- **Trade-offs / Risks:** Early Cutoff requires exact semantic equality hashing of `.tkyi` interfaces (including `@fiber_local`, refinements, and effect rows); any false positive causes stale binaries. Pipelined checking and adaptive thread scheduling increase scheduler and cache-invalidation complexity.
- **Re-evaluation Trigger:** 64-80-package DAG `--timings` measurements showing frontend checking, downstream invalidation cascades, or worker oversubscription exceeding link and `wasm-opt` overhead.
- **Stage 1 Status (`Partially Implemented (Stage 1)`):** Stage 1 (`ba194e5ea896c3dfc681d0504291d9712e7adc65`) landed per-package native incremental caching (including `std/` native dependencies) and per-package `.wbody` Wasm incremental build caching (`skipDce` for dev JSPI, bulk `dceCopyBytes`; see [Implemented (Stage 1 — Item 343)](#implemented-stage-1--item-343)). `.tkyi` Early Cutoff, frontend DAG pipelining, fast `discover_cache`, and monolithic `wasm-opt -O3` release link reduction remain deferred.

The following measurements predate [ADR 7](adr/2026-12-24-native-c11.md). Keep the original series separate from new C11 development and ThinLTO release runs.

### Baseline: 12-Package DAG Metrics (Round 1)

Measured in `tsukuyomi-benchmarks` against `tsukuyomi-lang@20f69a2` (Apple M1 Pro, 10 cores, `darwin arm64 27.2.0`, 5 timed iterations, 1 warmup, 12-package diamond DAG `p00_base`..`p11_app`):

| Target                                    | Cold (ms) | 1-Leaf Inc (ms) | Cache Hit (ms) | Cross-WT Hit (ms) | Speedup vs `f67a4f4` (94 pkg)                                   |
| ----------------------------------------- | --------: | --------------: | -------------: | ----------------: | --------------------------------------------------------------- |
| Tsukuyomi (native Cranelift dev)          |    548.68 |           77.01 |          18.66 |   66.09 (0 built) | Cold `4.95x` (`2715.39`), Inc `34.86x` (`2684.37`), Hit `5.89x` |
| Tsukuyomi (native C11 dev)                |    612.42 |          110.74 |          18.03 |   64.48 (0 built) | n/a (new Round 1 mode)                                          |
| Tsukuyomi (native C11 --release)          |    678.95 |          129.16 |          18.18 |   64.55 (0 built) | Cold `4.83x` (`3282.26`), Inc `25.26x` (`3263.12`), Hit `6.38x` |
| Tsukuyomi (wasm-jspi dev)                 |    437.63 |           42.68 |          17.32 |   39.46 (0 built) | n/a (new Round 1 mode)                                          |
| Tsukuyomi (wasm-jspi --emit-js --release) |    550.76 |          160.28 |          18.02 |  150.29 (0 built) | Cold `4.84x` (`2664.27`), Inc `16.46x` (`2638.36`), Hit `4.90x` |

Median-run `timingsMs` breakdown (Cold / 1-Leaf Inc / Cache Hit / Cross-WT Hit, ms):

| Target                                    | `discover_cache` |     `frontend` |        `mir_opt` |   `codegen_emit` |          `wasm_opt` |             `link` |             `total` |
| ----------------------------------------- | ---------------: | -------------: | ---------------: | ---------------: | ------------------: | -----------------: | ------------------: |
| Tsukuyomi (native Cranelift dev)          |  413 / 9 / 9 / 9 | 21 / 3 / 0 / 2 |   29 / 2 / 0 / 0 |   27 / 7 / 0 / 0 |       0 / 0 / 0 / 0 |   47 / 45 / 0 / 46 |   540 / 66 / 9 / 57 |
| Tsukuyomi (native C11 dev)                | 366 / 9 / 9 / 10 | 20 / 3 / 0 / 1 |   29 / 2 / 0 / 0 |   10 / 1 / 0 / 0 |       0 / 0 / 0 / 0 |  176 / 87 / 0 / 45 |  604 / 102 / 9 / 56 |
| Tsukuyomi (native C11 --release)          | 364 / 9 / 10 / 9 | 20 / 3 / 0 / 2 |   29 / 2 / 0 / 0 |   10 / 1 / 0 / 0 |       0 / 0 / 0 / 0 | 244 / 105 / 0 / 44 | 670 / 120 / 10 / 55 |
| Tsukuyomi (wasm-jspi dev)                 |  362 / 9 / 9 / 9 | 20 / 2 / 0 / 1 | 34 / 12 / 0 / 10 | 10 / 10 / 0 / 10 |       0 / 0 / 0 / 0 |      0 / 0 / 0 / 0 |   428 / 34 / 9 / 31 |
| Tsukuyomi (wasm-jspi --emit-js --release) |  363 / 9 / 9 / 9 | 20 / 2 / 0 / 2 |  35 / 12 / 0 / 9 |   9 / 10 / 0 / 9 | 111 / 117 / 0 / 111 |      0 / 0 / 0 / 0 | 541 / 151 / 9 / 141 |

Key Round 1 finding: warm `discover_cache` takes `9-10 ms` (Cold `362-413 ms` is one-time compiler binary content hashing). On 12 packages, 1-leaf incremental wall time is dominated by native linking (`45-105 ms`) and `wasm-opt` (`117 ms`), not frontend checking (`2-3 ms`).

### Verified 65-Package (27,339 LOC) Reachable DAG `--timings` Findings (Item 323)

Measured in `tsukuyomi-benchmarks` `main` @ `20735b72c0da6c0f1887533f249823c99ae95f11` against `tsukuyomi@f73442b1` (Apple M1 Pro, 10 cores, `darwin arm64 27.2.0`, 5 timed iterations, 1 warmup, 65 packages / 27,339 LOC, 100% reachable, checksum `salt=0`: `878816117`, `salt=1`: `475976139`):

| Target                                    | Packages | Cold (ms) | 1-Leaf Inc (ms) | Cache Hit (ms) | Cross-WT Hit (ms) | Dominant `--timings` Phase                                                                                                                                                                                |   Peak RSS |
| ----------------------------------------- | -------: | --------: | --------------: | -------------: | ----------------: | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------: |
| Tsukuyomi (native Cranelift dev)          |       65 |  2,354.83 |           236.3 |         131.62 |               n/a | Cold: `codegen_emit=659 ms` (28.2%), `mir_opt=587 ms`, `frontend=452 ms`, `link=61 ms`; Inc: `discover_cache=122 ms` (~53%), `link=63 ms`, `frontend=39 ms`, `codegen_emit=0 ms`                          | 728.83 MiB |
| Tsukuyomi (native C11 --release)          |       65 |   5,261.2 |          225.76 |         130.15 |               n/a | Cold: `link`/parallel `clang -O3` `2,591 ms` (49.4%), `discover_cache=1,435 ms`, `mir_opt=602 ms`, `frontend=455 ms`, `codegen_emit=148 ms`; Inc: `discover_cache=121 ms`, `link=52 ms`, `frontend=40 ms` | 114.84 MiB |
| Tsukuyomi (wasm-jspi dev)                 |       65 |  3,267.49 |        1,977.12 |         123.07 |               n/a | Cold: `codegen_emit=1,609 ms`, `mir_opt=657 ms`, `discover_cache=506 ms`, `frontend=453 ms`; Inc: `codegen_emit=1,620 ms`, `mir_opt=188 ms`, `discover_cache=113 ms`, `frontend=38 ms`                    |  88.19 MiB |
| Tsukuyomi (wasm-jspi --emit-js --release) |       65 |  5,444.07 |        4,135.92 |         124.31 |               n/a | Cold: `wasm_opt=2,259 ms`, `codegen_emit=1,617 ms`, `mir_opt=646 ms`, `frontend=452 ms`; Inc: `wasm_opt=2,148 ms`, `codegen_emit=1,609 ms`, `mir_opt=189 ms`, `discover_cache=113 ms`, `frontend=39 ms`   | 246.73 MiB |

Comparison baseline on the same 65-package DAG (recorded in `tsukuyomi-benchmarks`): reference native compiler (`7,882.61 ms` Cold / `7,598.93 ms` Inc) — Tsukuyomi Cranelift dev is **`3.35x` faster Cold** and **`32.2x` faster 1-Leaf Inc**.

- **Bottleneck diagnosis:** On native 1-leaf incremental builds (`225.76–236.3 ms`), per-package `.o` caching already skips 64/65 packages, making `discover_cache` (`119–122 ms`, ~53%) the dominant fixed floor while `frontend` is only `39–40 ms` and `codegen_emit` is `0 ms`. On C11 `--release` cold (`5,261.2 ms`), parallel `clang -O3` + link takes `2,591 ms` (49.4%). On Wasm JSPI incremental builds (`1,977.12 ms` dev / `4,135.92 ms` release), whole-module `codegen_emit` (`1,609–1,620 ms`) and Binaryen `wasm_opt` (`2,148 ms`) re-run across all 65 packages.
- **Early Cutoff & pipelining priority:** Highest-ROI **Item 327** targets are (1) fast `discover_cache` (eliminating the ~120 ms fixed floor on 65-package native incremental builds and cache hits) and (2) incremental Wasm emission (avoiding whole-module `codegen_emit` and full-module `wasm-opt` on 1-leaf edits). `.tkyi` Early Cutoff and frontend pipelining rank behind those two because `frontend` is already `39–40 ms` on 1-leaf edits.
- **Thread arbitration decision:** The original study retained the parallelism defaults for native Cranelift and C11 builds; revisit adaptive worker throttling only if cold RSS (`728.83 MiB` on Cranelift dev) or oversubscription exceeds workstation budgets after incremental Wasm and `discover_cache` speedups land.

## 4. HTTP/2 Multi-Core Scaling and Fiber Stack Pooling

- **Summary:** Reduce `h2` single-connection lock contention via sharded connection pools and a thin `rustls` + Tsukuyomi M:N Fiber server architecture. Pair this with a reusable Fiber stack pool and periodic `madvise` reclamation of unused stack pages.
- **Why Deferred:** Selective-link `crates/tky-tls-bridge` (`rustls` + `hyper`/`h2`) and fixed `PROT_NONE`-guarded `mmap` Fiber stacks already satisfy functional correctness and baseline server workloads with low code complexity.
- **Trade-offs / Risks:** Custom HTTP/2 multiplexing over raw `rustls` expands protocol-conformance and security surface area compared to `hyper`/`h2`. Stack pools risk retaining peak resident memory unless `madvise` policies and pool caps are tuned carefully.
- **Re-evaluation Trigger:** Load benchmarks showing multi-core HTTP/2 throughput saturation from `h2` lock contention, or RSS/mmap churn exceeding budget under high Fiber spawn rates.
- **Stage 1 Status (`Implemented (Stage 1)`):** Implemented in Stage 1 (`ba194e5ea896c3dfc681d0504291d9712e7adc65`) via sharded HTTP/2 multi-connection pooling (`TKY_TLS_H2_SHARDS`, default `8`), compact binary FFI wire framing, and 2-tier Fiber stack pooling (`TKY_FIBER_STACK_POOL`; see [Implemented (Stage 1 — Item 343)](#implemented-stage-1--item-343)). Remaining runtime scaling limits (blocking FFI pinning, global `run_mu` contention, and 2-VMA/Fiber guard-page ceilings) are recorded in [Stage 1 Quantified Structural Ceilings](#stage-1-quantified-structural-ceilings-oracle-linux-aarch64).

## 5. MIR Continuation-Frame Transformation

- **Summary:** Lower delimited one-shot effect continuations into explicit stackless MIR state-machine frames, enabling 1M+ ultra-low-memory Fibers and a unified async model on `wasm-core` without `--asyncify`.
- **Why Deferred:** Stackful `mmap` Fibers on native targets and native V8 JSPI on `wasm-jspi` provide robust execution today without rewriting the MIR lowering pass and all three codegen backends.
- **Trade-offs / Risks:** Full continuation-frame transformation impacts Perceus RC drop insertion across suspend points, debugger/stack-trace clarity, and C11/Wasm backend parity.
- **Re-evaluation Trigger:** Real workloads requiring hundreds of thousands of concurrent suspended Fibers, or a requirement to run async effects on `wasm-core` after WasmFX maturity evaluation.

## 6. Optimization Round 3 Candidates

- **Summary:** Bundle five targeted compiler and runtime optimizations for post-baseline throughput:
  1. Unboxed specialization for small records, `Array Int`, and `Option Int`.
  2. Escape analysis enabling stack allocation, scalar replacement, and zero RC traffic for non-escaping values.
  3. Measure incremental link time with cached C11 package objects. The native Cranelift JIT proposal is closed.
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

## 9. MIR Path Conditions to Z3 (SMT-LIB2) Branch Inversion & Coverage-Guided Fuzzing

- **Summary:** Lower MIR branch and guard path conditions to SMT-LIB2 queries backed by Z3 to invert hard-to-reach branches, synthesize targeted seed inputs, and pair them with coverage-guided fuzzing alongside `tky test --gen` (`fsl-testgen` + `.tky` constraint generators).
- **Why Deferred:** Lightweight `tky prove` (Fourier-Motzkin linear arithmetic in `compiler/prove/solver.tky`), co-located `*.fsl` model checking via `fslc`, and `tky test --gen` already deliver fast deterministic verification and `@oracle` test generation without pulling an external SMT solver binary into default builds or CI.
- **Trade-offs / Risks:** Introducing Z3 increases toolchain footprint, solver-timeout nondeterminism, and SMT encoding maintenance whenever MIR constructs evolve. Coverage-guided fuzzing also adds corpus curation and flaky-timeout risk for effectful or stateful packages.
- **Re-evaluation Trigger:** Real-world packages hitting branch-coverage plateaus where `where`/`requires`/`ensures` constraint sampling and `fsl-testgen` testplans fail to exercise deep nonlinear or multi-branch MIR paths.

## 10. Opt-in Termination Checking (`decreases`)

- **Summary:** Support an optional termination measure (`decreases <expr>`) on recursive functions checked by the contract solver so recursive calls must strictly decrease a well-founded measure.
- **Why Deferred:** The current Fourier-Motzkin linear integer arithmetic solver cannot cleanly cover non-linear termination measures (`n / 2`, bit shifts, or structural/container size decreases), and termination proofs do not directly feed MIR PGO bounds/div elimination optimizations.
- **Trade-offs / Risks:** Adding a partial linear-only `decreases` checker risks false rejections on idiomatic divide-and-conquer or container recursion and increases surface syntax/maintenance before a richer solver backend exists.
- **Re-evaluation Trigger:** Adoption of a richer SMT/Z3 backend (see §9) or explicit demand for verified terminating recursion in core algorithms.

## 11. Test-Plan Regression Detection (`plan compare` / `--retain`)

- **Summary:** Diff old vs new `testplan.json` before `fsl test sync` overwrites generated oracle suites to detect and optionally retain dropped reachable or forbidden transition cases or weakened assertions.
- **Why Deferred:** Current `tky fsl test sync` already ensures deterministic two-file separation and hash-cached regeneration from co-located `*.fsl` specs, keeping the core sync loop small and predictable.
- **Trade-offs / Risks:** Retaining stale cases across intentional model refactors can accumulate obsolete assertions or mask spec changes unless users curate retained snapshots carefully.
- **Re-evaluation Trigger:** Repeated regressions where `fslc` test-plan regeneration drops high-value transition cases during model refactoring across large stateful packages.

## 12. Test-Plan Redundant-Case Minimization (`plan reduce`)

- **Summary:** Combine `testplan.json` with per-case `compiler/coverage` hit records to minimize redundant conformance cases without losing line/branch coverage or fault detection.
- **Why Deferred:** Sharded native test batching reduces the number of test executables, so case-reduction tooling is not yet a primary bottleneck.
- **Trade-offs / Risks:** Coverage-equivalent minimization can inadvertently discard cases that distinguish distinct edge states or mutation faults unless paired with mutation survival checks.
- **Re-evaluation Trigger:** Conformance suite sizes or CI runtimes growing enough that redundant `testplan.json` walks dominate test wall time.

## 13. Unobserved Gap Extraction & Prioritized Suggestions (`--unit-gaps` / `plan guide`)

- **Summary:** Cross-reference `.tky` AST and types (all `match` arms, `Error` variants, parameter types), co-located `*.fsl` transitions, and `compiler/coverage` misses to suggest prioritized missing test cases within a budget.
- **Why Deferred:** Option A in-cache constraint test synthesis and `tky coverage` already cover routine `where`/`requires`/`ensures` boundaries and highlight uncovered lines without extra ranking heuristics.
- **Trade-offs / Risks:** Poor prioritization produces noisy suggestions on intentionally unreachable defensive branches, while AST/spec correlation requires ongoing maintenance as compiler metadata evolves.
- **Re-evaluation Trigger:** Large packages exhibiting persistent `Error`-variant or `match`-arm blind spots where manual coverage inspection becomes slow.

## 14. Surviving Mutant Classification & Multi-Seed Counterexample Triage (`--explain-survivors` / `test triage`)

- **Summary:** Cross-reference `compiler/mutate` survivors with `compiler/coverage` to separate uncovered lines from reached-but-weakly-asserted lines, plus process-isolated multi-seed counterexample collection.
- **Why Deferred:** Existing `compiler/mutate` and deterministic `@pbt` seed reproduction satisfy current verification needs while avoiding orchestration complexity around multi-process triage runs.
- **Trade-offs / Risks:** Process-isolated multi-seed execution multiplies CI/CPU cost and adds flakiness/classification noise for equivalent mutants.
- **Re-evaluation Trigger:** Systematic mutation-testing audits where triaging surviving mutants and rare seed-dependent failures manually becomes a recurring bottleneck.

## 15. Quaternions, Matrices (`Mat2`/`Mat3`/`Mat4`/General) & Tensors

- **Summary:** Add `Quaternion`, fixed-size matrices (`Mat2`, `Mat3`, `Mat4`), general dense/strided `Matrix`, and multi-dimensional `Tensor` types as future `std/math` or external library extensions built on the two-family polymorphic numeric system, portable SIMD, and `requires` dimension-refinement contracts.
- **Why Deferred:** Scalar numeric polymorphism (`Int a` / `Frac a`), fixed-width unboxed lowering across all three backends, and the 3-tier numerical safety model establish the prerequisite foundation without enlarging the core standard library before vector/SIMD stabilization completes.
- **Trade-offs / Risks:** Layout conventions (row-major vs column-major), slicing/aliasing under Perceus RC, and compile-time shape checking add API surface and optimization complexity.
- **Re-evaluation Trigger:** Concrete graphics, physics, robotics, or scientific workloads built in Tsukuyomi requiring linear algebra primitives beyond scalar and small vector helpers.

## 16. Polymorphic & Fast `F64` Complex Numbers (`Complex a` / `ComplexF64`)

- **Summary:** Alongside the existing arbitrary-precision `BigDecimal`-backed `Complex`, add a high-throughput `F64` / polymorphic `Complex a` representation for FFT and signal processing, covering overflow-safe `hypot`, Smith scaled complex division, C99 Annex G-compliant branch cuts, and elementary functions (`exp`, `log`, `sqrt`).
- **Why Deferred:** Preserving exact base-10 `Complex` semantics in `std/num` keeps current conformance clean while deferring binary IEEE 754 branch-cut edge-case tables and scaled division tuning until dedicated DSP/numeric demand arises.
- **Trade-offs / Risks:** Binary complex division, overflow/underflow scaling, and signed-zero branch cuts around `±Infinity` and `NaN` require careful cross-backend differential verification on C11 and Wasm.
- **Re-evaluation Trigger:** FFT, audio/DSP, control-theory, or numerical-simulation packages where `BigDecimal`-backed complex arithmetic becomes a performance bottleneck.

## 17. Zero-Allocation `Result`-Style Fast Calling Convention for Capability-Free Fallible Functions

- **Summary:** Lift the `compiler/mir/lower.tky` (`isPureEffects`) restriction (currently `errors == 0 && caps == 0`) so capability-free fallible functions (`A -> B ! [E]`, i.e., `caps == 0 && errors > 0`) lower internally to a zero-allocation, unboxed multi-value calling convention (2-register value plus error tag/payload, `Result`-equivalent) without passing an Effect capability environment (`MirFnParamRetMeta`), while keeping dead-code elimination (DCE) and SIMD autovectorization fail-closed whenever `MRaise` may occur. Implements Target 1 of the [Zero-Cost Effect Abstraction (Effect Optimization Boundary Principle)](DECISIONS.md#zero-cost-effect-abstraction-effect-optimization-boundary-principle).
- **Why Deferred:** Keeping initial fast-call lowering strictly limited to total pure functions (`errors == 0 && caps == 0`) stabilized MIR lowering and cross-backend ABI parity across C11 and Wasm before extending multi-value error returns.
- **Trade-offs / Risks:** Multi-value error-return ABIs must preserve exact Perceus RC ownership transfers on both normal and `MRaise` paths across C11 and Wasm (`wasm-core` / `wasm-jspi` / `wasm-cm`), and must never allow DCE or SIMD autovectorization to hoist, drop, or reorder a reachable `MRaise`.
- **Re-evaluation Trigger:** Profiling showing error-only Effect call overhead in hot parsing, numeric, or validation loops (`std/json`, `std/math`, `std/binary`, CLI tools) where capability-free `! [E]` functions dominate frame setup or heap-boxing traffic.

## 18. Static `Layer` Devirtualization & Inlining + Post-Inline Automatic Side-Effect Analysis

- **Summary:** Under `--release` whole-program compilation (without adding new surface syntax or user-written Capability annotations), when `main` or a `provide` scope resolves to a single concrete `Layer`, eliminate Capability op-table (vtable) passing and indirect dispatch by rewriting capability operation calls to direct calls and inlining small operation bodies. Post-inlining, existing MIR side-effect, DCE, and constant-folding analyses automatically inspect the inlined body (distinguishing empty `NoopTracer` or constant-returning `Config` from concrete `foreign` I/O or shared mutable operations) to eliminate no-ops and constant-fold safely—directly accelerating `std/http_server` handlers carrying `with { Tracer, Metrics, TimeSource }`. Implements Target 2 of the [Zero-Cost Effect Abstraction (Effect Optimization Boundary Principle)](DECISIONS.md#zero-cost-effect-abstraction-effect-optimization-boundary-principle).
- **Why Deferred:** Whole-program `Layer` specialization should remain cleanly separated from separate incremental `dev` compilation and runtime-branching `Layer` selection until differential tests verify semantic parity across backends.
- **Trade-offs / Risks:** Unsound devirtualization across runtime-branching `Layer` scopes or nested `provide` overrides would misroute capability calls, while overly aggressive inlining can inflate code size and `--release` C11/`wasm-opt` compile times.
- **Re-evaluation Trigger:** `--release` server or service benchmarks showing measurable indirect-dispatch or no-op capability overhead in `std/http_server` or Effect-heavy handler pipelines.

## Implemented (Stage 1 — Item 343)

Adopted optimizations moved from deferred to implemented in Stage 1 (verified on Oracle Linux `aarch64`, 2-vCPU Neoverse-N1, commit `ba194e5ea896c3dfc681d0504291d9712e7adc65`):

1. **HTTP/2 Sharded Multi-Connection Pool & Compact Binary FFI Wire Framing (§4):** Sharded HTTP/2 connection pool (`TKY_TLS_H2_SHARDS`, default `8`) paired with compact binary FFI wire framing (`tky_tls_http_send_bin`, `tky_tls_server_{poll,respond}_bin`), 16-shard server in-flight dispatch, `TCP_NODELAY`, adaptive `2 MiB` stream / `4 MiB` connection H2 windows, and `SIGPIPE` `SIG_IGN`. Oracle Linux `aarch64` (`TKY_FIBER_WORKERS=8`): HTTP/1.1 Server `c=32` `13,580.43 -> 16,506.01 req/s` (`+22%`), HTTP/2 Server `c=8` `8,193.81 -> 9,879.53 req/s` (`+21%`; `c=1024`: `4,338.45 req/s`, `0.0%` err, `35.61 MiB`), HTTP/1.1 Client `c=32` `7,462 -> 13,157 req/s` (`+76%`), and HTTP/2 Client `c=128` `4,953 -> 6,666 req/s` (`+35%`; `c=1024`: `7,627 req/s`).
2. **2-Tier Fiber Stack Pool (§4):** Reusable stack pool (`TKY_FIBER_STACK_POOL`, per-worker + global cache, `TKY_FIBER_STACK_KB >= 64`) and `64 KiB` Wasm child fiber stacks, delivering a `15.0x–25.7x` spawn+join churn speedup (`1,057,008.9 fibers/s` at `W=1`, `543,644.9 fibers/s` at `W=2`).
3. **Per-Package Native & `.wbody` Wasm Incremental Build Cache (§3):** Per-package native incremental cache (including `std/` native dependencies) plus per-package `.wbody` Wasm incremental build cache (`skipDce` for dev JSPI, bulk `dceCopyBytes`). Oracle Linux Stage 1: `http_app cranelift-dev` `2,294.7 -> 610.3ms` (`3.76x`, `17/17` cached), `http_app c-release` `19,130.1 -> 583.4ms` (`32.8x`, `17/17` cached), and `dag65 wasm-jspi-dev` `3,209.1 -> 703.4ms` (`4.56x`, `emit` `2,598 -> 155ms`, `65/65` cached).
4. **64 KiB Bump-Slab Chunk Allocator & Tail-Loop `tky_obj_drop_slow`:** Runtime allocation and drop-loop optimization (`w2_adt_memory` `c-release` `60.94 -> 42.45ms` / `-30.3%`, `-5.6 MiB`; `cranelift-dev` `76.21 -> 53.24ms` / `-30.1%`, `-5.6 MiB`).
5. **Zero-Buffer JSON String Parsing, Fast `MutableBuffer` Primitives & Fast `f64NormLoop`:** Zero-buffer JSON string parsing, `@mutableBuffer.pushStrSlice` / `@mutableBuffer.pushInt`, and fast `f64NormLoop` with `[2^50, 2^51)` boundary fix (`tjq_filter_20k` `191.82 -> 97.16ms` / `-49.3%`, `1.97x`).
6. **Batched `readDirLstat` (`@fs.listDirLstat`):** Batched directory listing with inline `lstat` metadata (`tky_fs_list_dir_lstat` / `@fs.listDirLstat`) for `std/fs_walk` and `tools/tdu`.

## Stage 1 Quantified Structural Ceilings (Oracle Linux aarch64)

Seven measured structural ceilings observed during Stage 1 profiling (`ba194e5ea896c3dfc681d0504291d9712e7adc65`, Oracle Linux `6.12.0-208.112.5.2.el10uek.aarch64`, 2-vCPU Neoverse-N1, `PAGESIZE=4096`):

1. **Blocking FFI Pinning on M:N OS Worker Threads:** Blocking FFI calls such as `pollLoopbackRequest` pin OS worker threads, requiring `W >= 8` when `tky_server` spawns `8` `serveLoop` fibers so remaining fibers are not starved.
2. **Global Scheduler `run_mu` Mutex Contention:** Fiber context-switch latency rises from `76.7 ns` at `W=1` (2 fibers) to `322.3–397.9 ns` at `W=2` under global `run_mu` lock contention.
3. **2-VMA/Fiber Guard-Page Ceiling:** Stackful Fibers allocate `2.00` VMAs per Fiber (stack + `PROT_NONE` guard page), capping live fibers at `~32,740` at default `vm.max_map_count=65,530` and `~524,260` at `vm.max_map_count=1,048,576` (`12.738 KiB/Fiber` / `1,277,648 KiB` RSS at `100,000` live fibers).
4. **Monolithic `wasm-opt -O3` Release Link Time:** Whole-module Binaryen `wasm-opt -O3` accounts for `27,912ms / 30,822ms` (`90.6%`) of `dag65 wasm-jspi-release`.
5. **`tawk` Tree-Walking VM Dispatch:** SIGPROF 3-layer profiling shows `74.7%` of time in the application tree-walking evaluator (`186.52ms` vs `awk 29.54ms`); a bytecode VM would close the `6.3x` gap vs `gawk`.
6. **`tjq` Multi-Layer Split & `tdu` 4-Worker Startup/Teardown `sys` Overhead:** `tjq` splits across `42.8%` app + `17.0%` `std:json` + `39.7%` rt/alloc, while `tdu` incurs `2.100ms` of 4-worker startup/teardown `sys` overhead vs `du` `0.35ms`.
7. **2-vCPU Hardware Saturation on Oracle Linux:** Stage 1 measurements saturated 2 vCPUs above `W=2` (`std/array` `parallelFill`/`parallelMap` reached `1.68x` / `1.79x` on `n=200,000`); the 10-core macOS Stage 2 sweep will measure scaling across `W=1,2,4,8,10`.

## Remaining Item 344 Structural Compiler Follow-Ups

Eight structural compiler and tooling follow-ups verified still open on `main`:

1. **`requires`/`ensures` Effect-Row Discard at Typecheck Time:** `checkRequiresExprs`/`checkEnsuresExprs` (`compiler/types/checker.tky:4475-4503`) discard `EffectRow` at typecheck time (accepted in dev mode, rejected fail-closed in `analyzeReleaseContracts`).
2. **Runtime Closure Currying:** Partial application through `MCallClosure` / multi-step curried calls.
3. **Polymorphic `Ref a` & Let-Polymorphism Value Restriction:** Required if local `let`-generalization is added in the future (currently `@ref.new` is `Int -> Ref` and local `StmtLet` is monomorphic).
4. **Higher-Order `TFn` Effect-Row Polymorphism:** `unifyTy` currently ignores effect rows on `TFn`.
5. **Wasm `MBinarySafe` Specialization:** `codegen_wasm.tky` / `codegen_wasm_fast.tky` currently lower `MBinarySafe` identically to `MBinary`.
6. **`tky fsl test sync <pkg>` Dependency Scoping:** `compiler/prove/fsl_test_sync.tky` currently walks non-std workspace dependencies instead of just `<pkg>`.
7. **`@fiber.forkDaemon` Builtin Absence:** Missing in `compiler/types/builtins.tky` (only `fork`, `all`, `zip`, `race`, `join` exist; referenced in `compiler/types/compiler_fiber_local_and_refinement.fsl`).
8. **Malformed `tky.pkg` Recovery Regression Test:** In-module regression test for malformed `tky.pkg` recovery inside `catch | IoError`.

## Related Documentation

- [Architecture Decision Index (`docs/DECISIONS.md`)](DECISIONS.md)
- [Ecosystem Compatibility Matrix (`docs/COMPATIBILITY.md`)](COMPATIBILITY.md)
- [External References & Exact Commit Hashes (`docs/REFERENCES.md`)](REFERENCES.md)
