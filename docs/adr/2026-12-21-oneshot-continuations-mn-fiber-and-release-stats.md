---
confirmed: false
scope: general
---

# ADR: One-Shot Continuations, Stackful M:N Fibers, and Release Diagnostic Counter Elimination

- **Filed at:** 2026-12-21
- **Decision owner:** totto2727
- **Origin:** Tsukuyomi architecture design & dogfooding waves
- **Storage path:** docs/adr/2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md

## Context

Algebraic effect handlers interact directly with Perceus reference counting, LIFO `Scope` finalizers, and M:N Fiber scheduling. Supporting multi-shot delimited continuations in the core runtime forces stack copying, complicates linear resource finalization, and doubles retention accounting for every captured frame.

On native targets, stackful Fibers also expose subtle compiler optimization hazards. At `-O1` and `-O2`, Clang/LLVM can cache a `_Thread_local` pointer in a callee-saved register across a Fiber context switch; after a Fiber migrates to another OS worker thread, that stale pointer corrupts the scheduler stack. Finally, always-on runtime allocation, RC, and COW diagnostic counters add measurable hot-path overhead to `--release` binaries.

## Decision

The core runtime restricts algebraic effect handlers (`handle`) to one-shot and tail-resumptive continuations only. Double resumption raises `TKY-EFF-004` statically where detectable and traps at runtime via a consumed flag. Multi-shot continuations are removed from core; userland backtracking and non-determinism use the pure `Expr t` CPS DSL in `std/quote` (demonstrated in `examples/quote_nondet_demo`).

Native Fibers execute on a work-sharing M:N scheduler (`crates/tky-runtime/csrc/tky_rt.c`) formally verified by `specs/mn_scheduler_wakeup.tla` and `specs/runtime_fiber_lifecycle.fsl`. Each Fiber allocates a fixed anonymous `mmap` stack (`64 MiB` default main stack via `TKY_MAIN_STACK_MB`, `2 MiB` default worker stack via `TKY_FIBER_STACK_KB`) protected by a bottom `PROT_NONE` guard page via `mprotect` so overflows fault deterministically. Generated code passes an explicit `TkyFiberCtx*` carrying `cancelled`, `_Atomic uint32_t cancel_mask_depth` (masking cancellation inside uninterruptible `Scope` finalizers), `worker_id`, `fuel`, and `reductions`.

Worker lookup uses an explicit LLVM TLS-hoisting barrier instead of plain `_Thread_local`: `g_worker_key` is a POSIX `pthread_key_t` accessed only through `__attribute__((noinline)) tky_current_worker()`, paired with `__attribute__((noinline)) fiber_yield_to_sched()`. This invariant is verified race-free under ThreadSanitizer (`specs/VERIFICATION_REPORT.md`).

Compile-time diagnostic counters are eliminated in `--release` builds with `-DTKY_RT_STATS=0`. Development and `tky test` builds retain `-DTKY_RT_STATS=1` to assert `live_allocations == 0` and inspect RC/COW reuse counts. Build cache keys include the `TKY_RT_STATS` setting (`compiler/cache/rt_stats_cache_test.tky`) so dev and release object files never mix.

<!-- prettier-ignore-start -->

| Option | Summary | Result | Rationale |
| --- | --- | --- | --- |
| One-shot/tail-resumptive continuations + fixed `mmap`/`PROT_NONE` M:N Fibers + `pthread_key_t` barrier + `TKY_RT_STATS` split | Simple linear resumption, guarded `mmap` stacks, explicit `TkyFiberCtx*`, `noinline` TLS lookup, and `-DTKY_RT_STATS=0` in release. | Chosen | Preserves deterministic `Scope` cleanup and Perceus RC soundness, eliminates cross-migration TLS corruption, and removes diagnostic counter overhead from release builds. |
| Multi-shot stack-copying continuations in core | Clone or replay captured Fiber stacks for repeated `k` invocations. | Rejected | Breaks single-run LIFO finalizer assumptions, complicates Perceus RC liveness, and penalizes all handlers even when unused. |
| Plain `_Thread_local` worker pointer | Read worker state via compiler-managed TLS across `tky_ctx_switch`. | Rejected | LLVM hoists TLS addresses into callee-saved registers across context switches, causing crashes and data races under ThreadSanitizer when Fibers migrate. |
| Always-on `TKY_RT_STATS=1` in `--release` | Keep global allocation, RC, and COW counters active in production binaries. | Rejected | Adds avoidable atomic and counter traffic on allocation and COW reuse hot paths. |
| Segmented stacks or immediate full stackless MIR CPS | Growable stack segments or full continuation-frame compiler rewrite today. | Rejected | Segmented stacks add call-prologue cost; full MIR continuation-frame lowering is high-scope and deferred to `docs/ROADMAP.md`. |

<!-- prettier-ignore-end -->

## Consequences

- **Added:** `TKY-EFF-004` one-shot continuation enforcement, `std/quote` CPS non-determinism pattern, `PROT_NONE`-guarded `mmap` Fiber stacks, `TkyFiberCtx*` explicit scheduler context with `cancel_mask_depth`, `pthread_key_t` `noinline` barrier, and `-DTKY_RT_STATS=0`/`1` build and cache separation.
- **Existing impact:** Handlers that attempt multi-shot resumption fail with `TKY-EFF-004` and must rewrite backtracking via pure CPS or explicit search data structures. Runtime leak assertions (`live_allocations == 0`) remain active in dev and `tky test` builds.
- **Future constraints:** Code reading per-worker scheduler state must route through `tky_current_worker()` rather than `_Thread_local` variables. Build paths compiling C units or `libtky_rt.a` must pass the matching `-DTKY_RT_STATS` flag and include it in the cache key.
- **Costs and limitations:** Fixed `mmap` Fiber stacks reserve virtual address space per active Fiber (default `2 MiB`) and do not yet use stack pooling or `madvise` reclamation; million-Fiber ultra-low-memory scaling awaits stack pooling or MIR continuation-frame transformation in `docs/ROADMAP.md`.

## Related records

- [Memory Safety, Perceus RC/COW, @fiber_local Isolation, and Data Parallelism](2026-12-21-memory-safety-perceus-and-fiber-local.md)
- [Closed Anonymous Records, Expected-Type Expr Quoting, Staged Comptime, and Typed SQL](2026-12-21-closed-anonymous-records-expr-quoting-and-sql.md)
- [Wasm Two-Target Split, Native Backends, Zero-Mandatory-Dep Cross-Compilation, Content-Addressed Cache, and Unified CLI](2026-12-21-targets-backends-cross-compile-cache-and-cli.md)
- [Architecture Decision Index](../DECISIONS.md)
- [Deferred Engineering Roadmap](../ROADMAP.md)
- [Runtime Formal Verification Report](../../toolchain/specs/VERIFICATION_REPORT.md)

_This ADR was generated from the [write-adr skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/SKILL.md) and [ADR template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/assets/template.md.jinja)._
