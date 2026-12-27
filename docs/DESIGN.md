# Tsukuyomi Design Specification

This document is the canonical, conclusion-based design specification for Tsukuyomi (`tky`). It defines the target architecture, language semantics, runtime model, toolchain structure, standard library boundaries, and verification policy.

Related documents:

- [Architecture Decision Index (`docs/DECISIONS.md`)](DECISIONS.md)
- [External References & Exact Commit Hashes (`docs/REFERENCES.md`)](REFERENCES.md)
- [Threat Model (`THREAT-MODEL.md`)](../THREAT-MODEL.md)
- [Bootstrap Guide (`toolchain/BOOTSTRAP.md`)](../toolchain/BOOTSTRAP.md)
- [Repository Agent Guidelines (`AGENTS.md`)](../AGENTS.md)

## Contents

1. [Core Language Philosophy & Memory Safety](#1-core-language-philosophy--memory-safety)
2. [Type System, Data Model & Numerics](#2-type-system-data-model--numerics)
3. [Effects, Contracts & Formal Specifications](#3-effects-contracts--formal-specifications)
4. [Execution Model, Concurrency & Hot Reload](#4-execution-model-concurrency--hot-reload)
5. [Compiler Architecture, Backend & Distribution](#5-compiler-architecture-backend--distribution)
6. [Standard Library, FFI, Wasm, UI & Cloud Boundaries](#6-standard-library-ffi-wasm-ui--cloud-boundaries)
7. [Testing, Security Audit & Benchmarking](#7-testing-security-audit--benchmarking)

## 1. Core Language Philosophy & Memory Safety

Tsukuyomi delivers deterministic memory safety without a tracing garbage collector, borrow annotations, or source-level escape hatches.

- **Zero `unsafe` in `.tky`:** Source files contain no `unsafe` blocks, raw pointers, or unchecked memory operations. Raw memory access, OS handles, and low-level host interactions live strictly inside low-level runtime modules or audited foreign bridges behind safe zero-copy `Slab` (`IBSL v1`) boundaries.
- **Perceus precise reference counting and COW:** Memory reclamation uses Perceus reference counting with three object sharing states: `TKY_SHARED_LOCAL` (fiber-local non-atomic), `TKY_SHARED_ATOMIC` (cross-fiber atomic), and `TKY_SHARED_IMMORTAL` (static singletons). Persistent immutable values reuse storage in place via copy-on-write (COW) whenever `rc == 1` and clone when `rc > 1`. Local mutable builders support `O(1)` `freeze` and `thaw` handoff with immutable values. Every execution path preserves zero reference-count leaks (`live_allocations == 0`).
- **Static `@fiber_local` isolation:** Non-shareable mutable state carries the negative marker attribute `@fiber_local`. The type checker propagates `@fiber_local` recursively through records, ADTs, closed anonymous records, tuples, containers, type arguments, and closures with cycle tracking. Crossing any concurrent fiber or parallel boundary (`@fiber.fork`, `forkDaemon`, `@fiber.zip`, `@fiber.race`, `@fiber.all`, `@stream.mapPar`, and `@array.parallel*`) raises the non-waivable type error `TKY-TYPE-007`. Inline suppression pragmas cannot waive it (`TKY-CHECK-006`). The checker contains zero hardcoded standard-library type allowlists.
- **Total error handling:** Partial operations return `Option`, `Result`, or typed effect errors (`! [E]`), or require a statically proved precondition (`at`). Explicit fallback helpers (`getOr`, `byteAtOr`, `parseIntOr`) supply caller defaults. Trapping low-level escape hatches stay under deprecated `unsafe*` names gated by `no-unsafe-api` (`TKY-LINT-009` / `TKY-CHECK-010`), which requires a non-empty local audit reason for any suppression.
- **Safe capacity hints:** On empty mutable collections (`MutableArray`, `MutableMap`, `MutableSet`, and buffers), `withCapacity` acts solely as a reservation hint. Negative hints and hints above `16,777,216` clamp to `0`, and every new collection starts empty.
- **Zero pre-1.0 compatibility shims:** Pre-1.0 development keeps no backward-compatibility shims, dead paths, or legacy wrappers. Breaking language, stdlib, or ABI changes land cleanly through the strict two-commit self-host bridge protocol in Section 5.

## 2. Type System, Data Model & Numerics

The type system favors predictable Hindley-Milner inference, localized diagnostics, deterministic memory layout, and exact numeric semantics.

- **Closed anonymous records:** Anonymous records use closed, exact-match structural types. Open row polymorphism and structural subtyping are excluded to keep type inference predictable, errors local, and layouts fixed.
- **Unified immutable `Array` sequence model:** Immutable `Array` (`[...]` literals) is the single sequence type. Empty arrays and static constant literals immortalize in `.rodata`, and fixed-width primitives pack into flat unboxed storage internally. Mutable operations belong to explicit builders: `MutableArray`, `Bytes`, `Slab`, `MutableBuffer`, `MutableMap`, and `MutableSet`.
- **Monomorphization and flat value layouts:** Generics and numeric polymorphism monomorphize at compile time, including across `.iface` boundaries, with zero runtime dictionary overhead. Struct and record values use flat Array-of-Structures (AoS) layouts, primitive arrays store narrow packed elements, and closures track effect and suspension polymorphism per closure.
- **Dual polymorphic numeric hierarchy:** Numeric literals and concrete scalars partition into two disjoint families with zero implicit cross-family or cross-width conversion:
  - **Integer family (`Int a`, defaulting to `I64` / `Int`):** `I8`, `I16`, `I32`, `I64`, `U8`, `U16`, `U32`, `U64`, and arbitrary-precision `BigInt`.
  - **Fractional and decimal family (`Frac a`, alias `Float a`, defaulting to `F64` / `Float`):** IEEE 754 `F32`, `F64`, and exact base-10 `BigDecimal` (where `0.1 + 0.2 == 0.3` is `true`).
  - The lexer and AST preserve exact raw numeric literal source strings without pre-rounding to binary `f64`, with compile-time fail-closed integer bounds and finite float overflow checks.
- **Fine-grained operator traits:** Operators resolve over open, fine-grained traits (`Add`, `Sub`, `Mul`, `Div`, `Rem`, `Neg`, `PartialEq`, `Eq`, `PartialOrd`, `Ord`, `Hash`) instead of a monolithic numeric super-trait. Unsigned integer types omit `Neg`, rejecting unary negation at compile time. Domain operations (`sqrt`, `sin`, `exp`, `magnitude`, `normalize`) remain plain module functions with honest return types.
- **Three-tier floating-point safety:**
  1. **Low-level `F32` / `F64`:** Follow IEEE 754 semantics (`NaN != NaN`, `±Infinity`, `-0.0`). Raw binary floats and composites containing them implement only `PartialEq` and `PartialOrd`, omitting `Eq`, `Ord`, and `Hash` so raw floats cannot serve as `Map` / `Set` keys or default `Ord` sort elements. Explicit total ordering uses `@float.totalOrderCmp`, `@float.sortTotalOrder`, `TotalOrderFloat`, or `FiniteFloat`. Canonical JSON serialization normalizes `-0.0` to `"0"` (RFC 8785) and non-finite values to `null`; RFC 8259 parsing preserves `"-0"` and `"-0.0"` for float targets and decodes them to `0` for integer targets. Built-in warnings `no-nan-comparison` (`TKY-LINT-007`) and `no-inexact-float-eq` (`TKY-LINT-008`) flag common IEEE 754 defects.
  2. **`std/math`:** Enforces `requireFinite` domain guards that raise `MathError` on invalid or non-finite intermediate and output values.
  3. **`BigDecimal`:** Provides exact base-10 arbitrary-precision arithmetic with no `NaN` or `Infinity` and full `Eq`, `Ord`, and `Hash` implementations.
- **Portable fixed-lane `Simd T N` and generic vectors:** `Simd T N` unifies SIMD over fixed-width scalar element types `T` in `{I8, I16, I32, I64, U8, U16, U32, U64, F32, F64}` and compile-time power-of-two lane counts `N` in `{1, 2, 4, 8, 16, 32, 64}`. The direct LLVM IR backend legalizes vectors wider than target width by auto-splitting into unboxed native SIMD or WebAssembly `v128` chunks, and `@simd.suggestLanes` queries natural target width. Lane accessors check bounds statically (`TKY-PROVE-001`), and boxing (`TKY_OBJ_SIMD`) occurs only when crossing dynamic boundaries. `std/math/vec` defines generic `Vec2 a`, `Vec3 a`, and `Vec4 a` over fine-grained operator traits, monomorphizing fixed-width scalars onto unboxed `Simd T N` (`Vec3 T` uses 4-lane `Simd T 4` with a zeroed fourth lane).
- **Pure refinement types and hybrid `std/schema`:**
  - Refinement types (`where` and `record ... where ...`) and `std/schema` cover pure value and structural validation only. Effectful checks (such as database lookups) stay outside refinements and schemas.
  - Construction (`Base -> TRefined`), including constant literals, goes exclusively through `.decode` or `Schema`. Reading (`TRefined -> Base`) allows implicit upcasting.
  - All external FFI and ABI entry boundaries (C ABI, Wasm exports, and foreign callbacks) accept and return plain base types and require explicit `.decode`.
  - Proof-guided MIR/PGO optimization fails closed on unverified, exported, and indirect call sites.
  - Serialization uses a hybrid of value-level combinators and `deriving (Schema(...))` restricted to five options: `alias` (first entry is the canonical encode and Schema name; subsequent entries are decode-only; omitting the original field name disallows it; collisions and simultaneous duplicate aliases fail), `tag`, `content`, `untagged`, and `unknownFields`. Macro field attributes (`#[...]`) and implicit `renameAll` case conversion are excluded.
  - `decodeAll` accumulates errors up to a bounded DoS cap. `deriving (Schema)` projects JSON Schema constraints (`minimum`, `maximum`, `minLength`, `maxLength`, `pattern`, `format`). Package-coherent `impl @schema.Schema for <Type>` resolves automatically (used by `std/uuid`, `std/datetime`, `std/url`, `std/ip`, and `std/semver`); adding a duplicate `deriving` fails type checking.
- **Pattern guards:** `match` and `catch` support `| <Pattern> when <Expr> -> <Body>`. The guard evaluates only after the pattern matches and propagates its effects to the enclosing expression. Guarded arms do not discharge exhaustiveness or remove errors from the effect row; an unmatched `catch` re-raises the original error. Standalone subjectless `when` expressions are excluded.
- **Expected-type `Expr t` quoting and staged `comptime`:** Metaprogramming uses expected-type pure `Expr t` auto-quoting and deterministic staged `comptime` evaluation. Host-code procedural macros (`proc_macro`) are excluded to preserve reproducibility, caching, and Wasm self-hosting.
- **API naming and fail-closed field resolution:** Public APIs omit redundant package prefixes (such as `@ui.uiText`) and Hungarian record field prefixes. MIR `lowerFieldAccess` resolves fields strictly from type-checked `exactTy` metadata and fails closed without same-name fallback.

## 3. Effects, Contracts & Formal Specifications

Effects, contracts, and formal specifications serve as static correctness guarantees without imposing mandatory runtime tax or bloating core syntax.

- **Zero-cost effect abstraction:** Surface error rows (`! [E]`) and capability clauses (`with { C }`) are static contracts, not optimization barriers. Only concrete side-effecting leaf instructions after lowering and inlining (`foreign` calls, direct syscalls, Wasm host imports, shared mutable synchronization, and explicit cryptographic barriers `volatile`, `zeroize`, `blackBox`) act as barriers.
  - Capability-free fallible functions (`caps == 0`, `errors > 0`) lower to a zero-allocation unboxed multi-value return convention without a capability environment. Dead-code elimination and autovectorization remain fail-closed wherever `MRaise` can occur.
  - Whole-program `--release` builds statically devirtualize and inline single-implementation `Layer` bindings. Dynamic capability dispatch remains only for runtime-branched `Layer` selection and incremental `dev` compilation.
- **Mutation and effect boundaries:** Externally observable mutation requires the `Mut` capability. Pure scoped scratch mutation discharges `Mut` through `@mut.withLocalMut` only when captures and results contain no outer mutable or `@fiber_local` state. Pure declarations cannot observe process state, scheduler state, entropy, or runtime counters. Injectable `Random` (satisfied by `SeededLayer` in tests) stays distinct from direct OS entropy (`PlatformRandom`). Effect Layers compose sequentially via `.pipe(Layer.provideMerge(...))`.
- **`requires` and `ensures` contracts:** Development builds (`tky build`, `tky run`, `tky test`, `tky coverage`, `tkyx`) emit runtime `requires` entry guards (`rt.contractPanic`) across Native and Wasm with zero solver latency and isolated cache keys. Release builds (`tky build --release`) enforce fail-closed static proof verification (`TKY-PROVE-001`): unproven internal calls fail the build, proved non-exported non-escaping internal functions elide both entry guards and proved bounds/division checks, and external boundary exports retain runtime entry guards. Contracts automatically unfold ordinary pure `Bool`-returning helper functions up to depth 4 with cycle detection and fail closed on recursion, effects, or depth overflow, without a separate `predicate` keyword.
- **`todo` release gate:** `todo` and `todo "reason"` are polymorphic pure placeholders that emit warning `TKY-TODO-001` during check and dev builds, trap at runtime with `<file>:<line>: <reason>` in dev execution, and fail `tky build --release` closed with error `TKY-TODO-001` across Native and Wasm targets.
- **Formal models, conformance tests, and architecture locks:**
  - State machines live in co-located `*.fsl` models instead of inline `flow` syntax. `tky fsl init` creates new `*.fsl` skeletons explicitly. `tky prove` and `tky fsl sync` update managed `TKY-SYNC` blocks only in packages with existing `*.fsl` files. Read-only `--no-sync` / `--check-sync` fails closed with `TKY-FSL-001` on drift and `TKY-FSL-002` on `fslc` failure. `tky check` and `tky build` never rewrite `*.fsl` or test files.
  - `fsl-testgen` drives hash-cached conformance oracles (`*_fsl_oracle_test.tky`) and write-once adapter bridges (`*_fsl_adapter_test.tky`), plus in-cache constraint test synthesis (boundary-first with default `--pbt-runs 32`, excluded from coverage denominators). `--no-sync` fails closed with `TKY-FSL-003` on drift.
  - AEL (`.ael/system.k`, `.ael/ael.lock`, `ael check --strict`) enforces architecture invariants and file/symbol bindings. `verifier_files` excludes volatile CLI driver paths.
  - Documentation, tests, and `*.fsl` specs co-locate at the smallest useful scope.

## 4. Execution Model, Concurrency & Hot Reload

Concurrency and development hot reload share uniform, portable execution boundaries across Native and WebAssembly targets.

- **Unified stackless `CoroFrame` fibers:** Both Native and Wasm32 run M:N fibers over stackless continuation frames (`CoroFrame`). Raw assembly context switches, `mmap` virtual stack pools, and guard-page stacks are excluded. Structured concurrency (`@fiber.zip`, `@fiber.all`) waits for all child fibers and propagates error cancellation. `@scope.acquireRelease` executes finalizers exactly once in uninterruptible LIFO order.
- **One-shot effect handlers:** Algebraic effect handlers accept only one-shot and tail-resumptive continuations (`TKY-EFF-004` rejects double resumption). Userland backtracking and non-determinism use pure `Expr t` continuations.
- **Strict `foreign ... pure` semantics:** `foreign ... pure` applies strictly to side-effect-free computation with zero I/O and zero blocking (equivalent to zero WASI imports).
- **Uniform FFI safety net and blocking pool:** All synchronous FFI calls share a lightweight `enterFfi` / `exitFfi` bracket with an atomic fast-skip path. A dynamic background monitor hands off blocked workers after a 2–10 ms stall threshold so synchronous calls cannot starve scheduler threads. Known blocking or heavy work dispatches explicitly to the dedicated OS blocking pool via the public `@fiber.blocking` library function shared identically by user code and `std/`. No dedicated syntax keywords or hardcoded `std/` special-case lists exist.
- **Single async runtime and scalable HTTP:** Each binary uses one unified async runtime (`tokio`). HTTP servers bind `SO_REUSEPORT` with thread-per-core `ntex` workers and no global accept queue. HTTP/2 clients (`reqwest` + `rustls`) initialize lazily via `OnceLock` and shard automatically up to 8 shards under high concurrency.
- **Host-boundary hot reload (development):** UI (`tky app dev`) and server workloads share one development hot-reload architecture. The host retains `tky_rt`, OS handles (windows, sockets, and connection pools), and `Schema`-validated pure state data containing no closures or live fibers. At frame, request, or `@scope` boundaries, the host folds active `@scope` resources cleanly and swaps Native `.dylib`/`.so` modules or Web `.wasm` instances (served over built-in HTTP and WebSocket). Production deployments update via rolling restarts or Wasm Component swaps.

## 5. Compiler Architecture, Backend & Distribution

The compiler keeps a small core over a single direct LLVM IR backend, with deterministic caching, self-hosted bootstrapping, and clean Nix package boundaries.

- **Single direct LLVM IR backend:** `codegen_llvm` and `codegen_llvm_rt` emit LLVM IR directly for Native, `wasm-jspi`, and `wasm-cm`. No intermediate C backend or standalone custom WebAssembly emitter is maintained. WebAssembly keeps only thin JSPI, WIT, and `wac` glue.
- **Mandatory `hermetic-llvm 23.1.8` toolchain:** Builds require `hermetic-llvm 23.1.8` (Stage-3 ThinLTO, FDO, `mimalloc`, zero sysroot, and static multicall binaries on Linux musl) with zero external `clang` or `cc` dependency. When paired with Rust or Zig, LLVM major versions satisfy `linker LLVM >= rustc LLVM`. Runtime and bridge libraries distribute as a single `.bc` archive with a first-run local `-O0` `.o` expansion cache. Optional post-link `wasm-opt` runs remain enabled only where empirically justified on LLVM output.
- **Minimal compiler core:** The compiler core provides only language core types and minimal primitive intrinsics. Higher-order functions, standard library behavior, and general optimizations live in pure `.tky` and standard LLVM passes, gated by empirical non-regression checks.
- **Source granularity and parallel builds:** `tky check` enforces `max-file-lines = 2,000` and `max-package-lines = 10,000` separately for production and test sources. Large units split deterministically by hash bucket into chunks scheduled with Longest Processing Time (LPT) ordering. Incremental builds and `tky test` share a user-level, path-independent, content-addressed `.o` and ThinLTO cache committed with atomic POSIX `rename` (bypassed independently with `--no-cache`). Normalized AST and `.iface` hashes provide early cutoff across package boundaries.
- **Two-stage WASI 0.2 bootstrap:** Bootstrapping runs JS-free from a `zstd`-compressed WASI 0.2 Command seed (`tky.wasm.zst`, compressed target `< 25 MiB`) executed directly by `wasmtime`. Builds decompress and verify the seed SHA-256 hash before running the two-stage pipeline (`seedWasm -> Stage A -> bin/tky` and `tky.wasm`), with an opt-in Stage B/C byte-identical fixed-point check. Breaking compiler, stdlib, or runtime ABI changes follow the strict two-commit self-host bridge protocol: commit 1 supports both forms and promotes the seed; commit 2 removes the old form and re-promotes the seed.
- **Build separation and Nix distribution boundary:**
  - **Build responsibility:** Nix orchestrates polyglot bridges, external tools, and caches; `tky` handles `.tky` compilation, binding generation, and hash-verified linking of prebuilt archives.
  - **Flake outputs:** `devShells` serve internal repository development exclusively. External consumers use explicit `packages` and `overlays` without an ambiguous `default`: `packages.tky`, `packages.tky-cf`, `packages.tky-web`, and `overlays.tky`.
  - **Core `packages.tky`:** Bundles strictly required tools (`tky`, `tkyx`, `hermetic-llvm`, `fsl`, `fsl-testgen`, `ael`, `wasmtime`, `wasm-tools`, `wac-cli`, and conditionally `wasm-opt`). It excludes `go`, `swift`, `kotlin`, `rustc`, `zig`, Python (`*.py`), helper `.mjs`, `vp`, `wrangler`, `rolldown`, `nodejs`, and `effect`.
  - **Optional bundles:** `packages.tky-cf` (`miniflare` and `workerd`, zero `vp` or `wrangler`) and `packages.tky-web` (`rolldown`, `effect`, and `nodejs`) stay independent from core.
  - **Repository scripts:** Non-test helper scripts use `.tkyx`; Python and helper `.mjs` scripts are excluded (except JS target artifacts and JS consumer E2E tests). Repository JS glue checks invoke `oxfmt` and `oxlint` directly.

## 6. Standard Library, FFI, Wasm, UI & Cloud Boundaries

Standard library design balances minimal self-hosted formats against audited native, Web, and WASI capabilities.

- **WASI 0.2 / 0.3 self-hosting boundary:** Cryptography, TLS/HTTP, DNS, SQL engines, and rich multi-format image or compression codecs are never re-implemented in `.tky`. Pure `.tky` defines capability and WIT contracts plus lightweight closed formats (JSON, YAML, TOML, XML, CSV, Markdown, Base64, Protobuf, and tar/zip container framing). Heavy or security-critical domains delegate by target: selective-link audited Rust bridges on Native, Web standard APIs or host bindings on `wasm-jspi`, and WASI or stateless Pure Rust Components on `wasm-cm` (`compress`: `flate2[zlib-rs]`, `brotli`, `shiguredo_zstd`; `image`: `resvg`, `image`, `fast_image_resize`) composed via `wac plug`. Runtime `std/` packages never invoke external OS binaries.
- **Declarative `tky.pkg` target routing:** Target-specific source selection, native archive linking, host glue, and Component composition live declaratively in `tky.pkg` (`supported_targets`, `targets`, and `target <name>` blocks). Preprocessor-style `#cfg` directives are excluded.
- **Low-level runtime and bridge discipline:** Zig (`0.17.1`, with `comptime` ABI assertions) serves as the default low-level runtime language. Rust provides thin audited ABI glue over vetted crates with zero test-only code inside production archives and a 100% bridge test coverage target.
- **Two-target WebAssembly split:** Bare `--target wasm` is rejected (`TKY-WASM-001`):
  - **`wasm-jspi`:** Synchronous functions return directly without wrapping in raw Promises; only async or effectful APIs surface typed `Effect<A, E, R>` through JSPI.
  - **`wasm-cm`:** General libraries generate WIT and `canon lift` from a single source. Host plugins share one canonical WIT contract (`toolchain/wit/check-plugin.wit`), transfer payloads via flat binary arena raw transfer, expose guest-side `O(1)` lazy cursors, and reuse sandboxed instances under fuel and import allow-lists with zero RC leak checks.
- **Two-layer headless MVU UI:** Pure `.tky` UI separates headless primitives from OS-native renderers:
  - `std/ui` provides reactivity, Flexbox/Grid layout (`taffy` bridge), virtual lists, inline SVG, immutable `CanvasOp` display lists, animations, gestures, device info, system dialogs, XSS-safe Markdown/HTML, and target-neutral `LayerOffscreen` (compile-time dispatch to a shared Pure Rust offscreen core).
  - `std/ui_base` provides unstyled headless components, complemented by modular `std/ui_plot`, `std/ui_editor`, and `std/ui_term`.
  - Portable layers use target-neutral names (`LayerOffscreen`, `RealCryptoLayer`, `LayerMemory`); runtime-specific names (`LayerWebCanvas`, `LayerMacosCanvas`, `layerJsHostOffscreen`) apply only when tied to runtime-specific APIs.
- **Syntax highlighting:** `std/highlight` exposes a Tree-sitter Effect capability routed via `tky.pkg`: a thin Rust bridge on Native, `web-tree-sitter` host delegation on `wasm-jspi`, and host delegation on `wasm-cm`.
- **Cloud and Edge deployment:** Cloud deployments target the official `cf` CLI and Build Output Specification v1 (`.cloudflare/output/v1/`, `.cloudflare/state`, `cf deploy --prebuilt`). Local development (`tky platform cf dev`) drives `miniflare` and `workerd` directly with zero `vp` or `wrangler` dependency.
- **Structured CLI namespaces:** Everyday commands sit at the top level (`new`, `init`, `build`, `run`, `check`, `fmt`, `test`, `bench`, `prove`, `clean`), and domain workflows group under `tky app`, `tky lang`, `tky doc`, `tky platform cf`, `tky sign`, `tky work`, `tky db`, and `tky fsl`.
- **Licensing:** `tsukuyomi-lang`, `tsukuyomi-wasm`, and `tsukuyomi-benchmarks` distribute under the `MIT` license (`Copyright (c) 2026 totto2727`) with root `LICENSE` and `THIRD_PARTY_NOTICES` bundled into Nix packages.

## 7. Testing, Security Audit & Benchmarking

Quality gates combine fast local verification, continuous differential security auditing, and automated fair benchmarking.

- **Three-tier testing:**
  1. **Unit tests (`tky test`):** Fast, VM-free, in-language tests co-located as `*_test.tky`, `*_wbtest.tky`, and `*_security_test.tky`.
  2. **Side-effect E2E (`tky test --e2e`):** Tests requiring live builds, processes, or network communication.
  3. **Isolated VM QA (`nix run .#test-e2e-vm`):** Defensive QA under `toolchain/qa/vm_qa` that skips cleanly with exit `0` on non-VM hosts unless explicitly required.
  - All tests consolidate in standard runners (`tky test`, `tky test --e2e`, `cargo test`) without standalone test scripts.
- **Continuous security auditing:** Auditing uses `cloudflare/security-audit-skill` (pinned in [docs/REFERENCES.md](REFERENCES.md)) via a full-repository Unit Review baseline, continuous Diff Review on changes, and stale-only incremental unit audits. Scope covers `.tky`, `.tkyx`, `.fsl`, `.tla`, `.k`, `.dsl`, `tky.mod`, `tky.pkg`, and `specs/`. Read-only auditing, vulnerability remediation, and independent re-verification stay separated by role. Because Tsukuyomi is a public repository, unfixed `baseline.json` files, raw audit packets, and raw findings remain strictly outside the repository, tracked symbolic links remain at zero, and only post-fix summaries live in `docs/audit/`.
- **Five-language benchmark matrix (`tsukuyomi-benchmarks`):**
  - **Comparison roles:** Fast compiled (**Go**, **MoonBit**), peer systems (**Blood**), reference (**Rust**), and scripting (**JS/V8**), alongside Tsukuyomi. App and UI benchmarks cover only **Tsukuyomi**, **NSH**, and **Blood**. Immature or non-applicable cells are marked `N/A` with an explicit reason.
  - **Targets and CLI scope:** Primary runs measure `--release` Native and standard WebAssembly targets (**Tsukuyomi `wasm-cm` on Wasmtime**, **MoonBit `wasm-gc`**, and **Blood Wasm**). Frequent core CLI benchmarks cover `fmt`, `check`, `test`, and `prove` (excluding thin external pass-through wrappers and scoping to synchronous work where relevant). Representative `--dev` build and runtime checks verify testing and hot-reload responsiveness.
  - **Execution and fairness protocol:** Benchmarks run on a single host in exclusive serial ABBA order, enforce exact output checksum matching and Perceus RC leak `0` (`live_allocations == 0`), and pass a four-axis bidirectional fairness reverse audit covering both faster and slower sides (resolving `P0 >= 5x` and `P1 >= 2x` disparities). A single automated command (`bench:run`) executes collection, auditing, and cleanup verification; previous-run comparisons generate separately via `bench:compare`.
