---
confirmed: false
scope: general
---

# ADR: Memory Safety, Perceus RC/COW, @fiber_local Isolation, and Data Parallelism

- **Filed at:** 2026-12-21
- **Decision owner:** totto2727
- **Origin:** Tsukuyomi architecture design & dogfooding waves
- **Storage path:** docs/adr/2026-12-21-memory-safety-perceus-and-fiber-local.md

## Context

Tsukuyomi targets fast native binaries, deterministic WebAssembly execution, and safe multi-core concurrency on an M:N Fiber runtime. A tracing garbage collector adds stop-the-world pauses, unpredictable latency, and heavyweight runtime state inside compact WebAssembly modules. A Rust-style borrow checker adds steep annotation complexity that conflicts with concise functional programming and algebraic effects.

At the same time, allowing arbitrary `unsafe` blocks, raw pointers, or unsynchronized mutable containers inside `.tky` source undermines memory safety and enables data races across concurrent Fibers. The language needs deterministic memory reclamation, low-overhead local mutation, safe multi-core data parallelism, and strict FFI isolation without hardcoded compiler allowlists.

## Decision

Tsukuyomi keeps `.tky` source code free of `unsafe` blocks and raw pointers. All raw memory manipulation, OS handles, and kernel interactions live exclusively in `foreign rust` or `foreign c` bridges behind the zero-copy `IBSL v1` `Slab` ABI (`bridges/WRAPPER_CODEGEN_SPEC.md`).

Memory management uses Perceus reference counting with `rc == 1` in-place copy-on-write (COW) reuse for immutable-default `Array`, `Map`, and `Set` values. Object metadata (`TkyObjMeta.shared` in `crates/tky-runtime/csrc/tky_rt.h`) separates `TKY_SHARED_LOCAL` non-atomic RC, `TKY_SHARED_ATOMIC` shared atomic RC, and `TKY_SHARED_IMMORTAL` singletons. For hot local loops, fiber-local mutable containers (`MutableArray`, `MutableBuffer`, `MutableMap`, `MutableSet`) support O(1) `freeze` and `thaw` handoff (such as `@mutableArray.toArray`).

Fiber-boundary safety uses the negative marker attribute `@fiber_local` implemented in `compiler/types/fiber_safety.tky`. Builtin mutable containers and user-defined `@fiber_local` types propagate recursively through records, ADTs, closed anonymous records, tuples, containers, type arguments, and closures, with cycle detection via visited `DefId` tracking. Crossing any concurrent Fiber boundary (`@fiber.fork`, `forkDaemon`, `@fiber.zip`, `@fiber.race`, `@fiber.all`, parallel `@stream.mapPar`, and `@array.parallel*`) emits non-waivable type-level error `TKY-TYPE-007`. Inline suppression pragmas cannot waive it (`TKY-CHECK-006`). The checker contains zero hardcoded standard-library type names; opaque `std/` synchronization primitives that structurally wrap `Semaphore` remain shareable across Fibers automatically.

Safe multi-core data parallelism is exposed in `std/array` via `parallelFill`, `parallelMap`, and `parallelMapWithIndex`, along with `*Chunked` variants (default grain threshold `256`). Closure captures and return types pass `@fiber_local` checks, and dispatch semantics are formally verified by `std/array/array_parallel_dispatch.fsl`.

<!-- prettier-ignore-start -->

| Option | Summary | Result | Rationale |
| --- | --- | --- | --- |
| Perceus RC + `rc == 1` COW + `@fiber_local` + `IBSL v1` FFI isolation | Atomic/local RC, O(1) `freeze`/`thaw`, recursive `@fiber_local` type error (`TKY-TYPE-007`), no `unsafe` in `.tky`. | Chosen | Delivers deterministic zero-GC reclamation, fast local mutation, race-free multi-core array parallelism, and clean FFI boundaries with simple functional ergonomics. |
| Tracing garbage collector | Managed heap with mark-sweep or generational collection. | Rejected | Adds latency spikes, runtime footprint, and poor fit for compact Core Wasm and deterministic LIFO `Scope` finalizers. |
| Rust-style borrow checker + `unsafe` in `.tky` | Static lifetime tracking with escape-hatch raw pointer blocks. | Rejected | Raises language complexity for application code and weakens memory safety guarantees across `.tky` packages. |
| Suppressible lint or hardcoded stdlib allowlist/blocklist | Warn on mutable captures or match specific stdlib type names in the checker. | Rejected | Suppressible lints permit silent data races, and hardcoded type names break user-defined wrappers and opaque `std/` synchronization types. |
| Unsynchronized cross-Fiber mutable containers | Allow sharing `MutableArray` or `MutableMap` directly across Fibers. | Rejected | Introduces undefined behavior and data races that break Perceus invariants and thread-safe execution. |

<!-- prettier-ignore-end -->

## Consequences

- **Added:** Non-waivable `TKY-TYPE-007` Fiber-boundary checking, `@fiber_local` recursive attribute propagation, structural `Semaphore`-guarded shareability, `TkyObjMeta.shared` RC modes, O(1) `freeze`/`thaw` handoff, and formally verified `std/array` data-parallel APIs (`parallelFill`, `parallelMap`, `parallelMapWithIndex`).
- **Existing impact:** Code that captures mutable containers into concurrent Fibers must either `freeze` values before crossing, create mutable state locally inside each Fiber, or coordinate through thread-safe `Queue`, `PubSub`, or `Ref`. All raw-memory logic stays inside `crates/*` and `bridges/*`.
- **Future constraints:** Every new non-thread-safe container or FFI handle exposed to `.tky` must carry `@fiber_local`. Every new concurrent execution primitive must enforce the `@fiber_local` boundary check. Zero `unsafe` syntax may enter `.tky` source.
- **Costs and limitations:** Cyclic immutable references cannot be reclaimed automatically by pure reference counting without explicit arena/handle designs. Programs using shared values still incur atomic RC overhead until `@fiber_local` always-non-atomic RC or escape analysis lands (tracked in `docs/ROADMAP.md`). Data-parallel workloads that require lock-free shared mutation await `AtomicIntArray` and `ConcurrentMap`.

## Related records

- [One-Shot Continuations, Stackful M:N Fibers, and Release Diagnostic Counter Elimination](2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md)
- [Selective-Link rustls/HTTP2 Bridge, Syscall-First Standard Library, Neutral Naming, User-First Docs, and VM E2E Separation](2026-12-21-selective-rustls-syscall-std-and-user-first-docs.md)
- [Architecture Decision Index](../DECISIONS.md)
- [Deferred Engineering Roadmap](../ROADMAP.md)
- [Foreign Wrapper Codegen Spec and IBSL v1 ABI](../../toolchain/bridges/WRAPPER_CODEGEN_SPEC.md)
- [Runtime Formal Verification Report](../../toolchain/specs/VERIFICATION_REPORT.md)

_This ADR was generated from the [write-adr skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/SKILL.md) and [ADR template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/assets/template.md.jinja)._
