---
confirmed: false
scope: general
---

# ADR: Wasm Three-Target Split, Native Backends, Zero-Mandatory-Dep Cross-Compilation, Content-Addressed Cache, and Unified CLI

> [ADR 7](2026-12-24-native-c11.md) supersedes the native backend and profile decisions below.

- **Filed at:** 2026-12-21
- **Decision owner:** totto2727
- **Origin:** Tsukuyomi architecture design & dogfooding waves
- **Storage path:** docs/adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md

## Context

WebAssembly runtimes expose three incompatible execution and ABI models: synchronous core modules, asynchronous V8 JSPI modules, and Component Model worlds. Hiding those differences behind a bare `--target wasm` flag causes silent target mismatches and invalid wrapper generation.

On native targets, optimizing solely for peak runtime throughput with C11 slows down iterative dev/test loops, while adding mandatory external cross-compilers (such as requiring `zig` for every local host build) burdens installation. Similarly, workspace-local caches keyed by absolute paths or file mtimes fail to reuse artifacts across Git worktrees and risk corruption under concurrent builds. Finally, splitting formatting, lint hygiene, and type checking across separate CLI subcommands adds friction and invites inconsistent checks.

## Decision

WebAssembly compilation uses an explicit 3-way target split, and bare `--target wasm` is forbidden (`TKY-WASM-001`):

- `wasm-core`: Synchronous core Wasm (with temporary `--asyncify` pending WasmFX standardization; async calls fail with `TKY-WASM-007` unless rewritten or switched to `wasm-jspi`).
- `wasm-jspi`: V8 JSPI Fiber suspension with `--emit-js` bindings compatible with `effect@4.1.5`.
- `wasm-cm`: Component Model Canonical ABI with `--emit-wit` interface emission (`TKY-WASM-004`).

The self-hosted zero-LLVM compiler WebAssembly binary is canonically named `tky.wasm`.

Native builds default to the Cranelift backend (`crates/tky-cranelift-bridge`) for fast dev and test turnaround. Release builds (`--release`) emit C11 and invoke `clang -O3` (with `-mno-outline` on Darwin) for maximum runtime performance.

Native cross-compilation (`tky build --triple` and `--cc`) adds zero mandatory host dependencies. Toolchain resolution in `compiler/cli_driver/build_exec.tky` checks `--cc`, then `CC`. For host builds (`normTriple == hostTriple`), it falls back to `clang` (or `/usr/bin/clang`). Only for cross builds (`normTriple != hostTriple`), it auto-detects `zig cc -target <zig-triple>` (and `zig ar`) when present and fails with an explicit installation hint otherwise. Musl triples default to `-static` unless dynamic flags are specified, Linux triples append `-Wl,-z,noexecstack`, and cross-compiled `libtky_rt.a` archives are cached per triple.

Build caching uses a user-level, path-independent, content-addressed store shared across worktrees (`compiler/cache/cache.tky`). The root resolves from `TKY_CACHE_DIR`, `XDG_CACHE_HOME`, or `~/Library/Caches`, bounded by `TKY_CACHE_MAX_MB` (default `2048 MiB`) and managed via `tky clean`. Cache keys (`tky-cache-v2|<target>|...`) hash compiler and runtime content signatures, target triple, and `TKY_RT_STATS` with zero absolute paths, inodes, or mtimes. Writes commit via POSIX atomic `rename` (`tky_rt_atomic_rename`) for safe concurrent cross-worktree access.

Static verification consolidates into unified `tky check [--fix]`, covering formatting, lint hygiene, unused bindings, and type checking (`TKY-CHECK-001` through `TKY-CHECK-006`, with `TKY-CHECK-006` rejecting inline suppression pragmas). There is no separate `tky lint` subcommand. Single-file scripts and repo automation run through `tkyx` using `#!/usr/bin/env tkyx` and `---` frontmatter.

<!-- prettier-ignore-start -->

| Option | Summary | Result | Rationale |
| --- | --- | --- | --- |
| Explicit 3-way Wasm targets + Cranelift dev / C11 release + cross-only `zig cc` + path-independent atomic cache + `tky check [--fix]`/`tkyx` | Distinct Wasm ABIs, fast dev and fast release native paths, zero mandatory cross deps, cross-worktree content cache, and one static check CLI. | Chosen | Eliminates target ambiguity, keeps dev loops fast without sacrificing release speed, avoids extra host requirements, reuses worktree caches safely, and simplifies CI. |
| Single `--target wasm` alias | Infer or default between core, JSPI, and Component Model. | Rejected | Hides incompatible suspension and ABI rules behind silent defaults and confuses `--emit-js` / `--emit-wit` flags. |
| LLVM native backend or C11-only dev backend | Embed LLVM or invoke `clang` on every dev/test cycle. | Rejected | LLVM inflates compiler footprint and breaks zero-LLVM self-hosting; C11-only slows incremental dev builds. |
| Mandatory `zig` host dependency | Require `zig cc` even for native host compilation. | Rejected | Increases baseline install weight when `clang` or `CC` already satisfies host builds. |
| Workspace-local path/mtime cache and separate `tky lint` | Store per-checkout mtime caches and split lint from check/fmt. | Rejected | Prevents cross-worktree cache reuse, risks race corruption, and forces duplicate CLI invocations. |

<!-- prettier-ignore-end -->

## Consequences

- **Added:** Explicit `wasm-core` / `wasm-jspi` / `wasm-cm` diagnostics (`TKY-WASM-001`..`008`), `tky.wasm` naming, Cranelift dev default with C11 `--release`, `--triple`/`--cc` cross-compilation with cross-only `zig cc` detection, user-level content-addressed cache with POSIX atomic `rename` and `tky clean`, unified `tky check [--fix]`, and single-file `tkyx`.
- **Existing impact:** Scripts and users must pass an explicit Wasm target and run `tky check` instead of a standalone lint command. Worktrees sharing a host cache directory reuse compiled package artifacts immediately with zero `_build/` state copied between checkouts.
- **Future constraints:** Every new target flag, optimization flag, or `TKY_RT_STATS` mode that changes emitted code must be included in the `tky-cache-v2` cache key. Bare `--target wasm` and separate `tky lint` subcommands must not be reintroduced.
- **Costs and limitations:** Maintaining both Cranelift and C11 native backends requires parity testing across codegen changes. Cross-compilation without a custom `--cc`/`CC` requires installing `zig`. Ultra-large monorepo speedup items (Early Cutoff, pipelined checking, and load-adaptive thread arbitration) remain deferred in `docs/ROADMAP.md` pending 64-80-package DAG profiling.

## Related records

- [One-Shot Continuations, Stackful M:N Fibers, and Release Diagnostic Counter Elimination](2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md)
- [Closed Anonymous Records, Expected-Type Expr Quoting, Staged Comptime, and Typed SQL](2026-12-21-closed-anonymous-records-expr-quoting-and-sql.md)
- [Selective-Link rustls/HTTP2 Bridge, Syscall-First Standard Library, Neutral Naming, User-First Docs, and VM E2E Separation](2026-12-21-selective-rustls-syscall-std-and-user-first-docs.md)
- [Architecture Decision Index](../DECISIONS.md)
- [Deferred Engineering Roadmap](../ROADMAP.md)
- [Ecosystem Compatibility Matrix](../COMPATIBILITY.md)
- [External References & Exact Commit Hashes](../REFERENCES.md)

_This ADR was generated from the [write-adr skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/SKILL.md) and [ADR template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/assets/template.md.jinja)._
